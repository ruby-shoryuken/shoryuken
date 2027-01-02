# frozen_string_literal: true

RSpec.describe Shoryuken::Polling::StrictPriority do
  let(:queue1) { 'shoryuken' }
  let(:queue2) { 'uppercut' }
  let(:queue3) { 'other' }
  let(:queues) { [] }
  subject { Shoryuken::Polling::StrictPriority.new(queues) }

  describe '#next_queue' do
    it 'cycles when declared desc' do
      # [shoryuken, 2]
      # [uppercut,  1]
      queues << queue1
      queues << queue1
      queues << queue2

      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
    end

    it 'cycles when declared asc' do
      # [uppercut,  1]
      # [shoryuken, 2]
      queues << queue2
      queues << queue1
      queues << queue1

      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
    end

    it 'returns nil if there are no active queues' do
      expect(subject.next_queue).to eq(nil)
    end

    it 'unpauses queues whose pause is expired' do
      # [shoryuken, 3]
      # [uppercut,  2]
      # [other,     1]
      queues << queue1
      queues << queue1
      queues << queue1
      queues << queue2
      queues << queue2
      queues << queue3

      allow(subject).to receive(:delay).and_return(10)

      now = 1_000.0
      stub_monotonic_clock { now }

      # pause the second queue, see it loop between 1 and 3
      subject.messages_found(queue2, 0)
      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue3)
      expect(subject.next_queue).to eq(queue1)

      now += 5
      # pause the first queue, see it repeat 3
      subject.messages_found(queue1, 0)
      expect(subject.next_queue).to eq(queue3)
      expect(subject.next_queue).to eq(queue3)

      # pause the third queue, see it have nothing
      subject.messages_found(queue3, 0)
      expect(subject.next_queue).to eq(nil)

      # unpause queue 2
      now += 6
      expect(subject.next_queue).to eq(queue2)

      # unpause queues 1 and 3
      now += 6
      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
      expect(subject.next_queue).to eq(queue3)
    end

    it 'unpauses within the delay after the wall clock steps back' do
      queues << queue1

      allow(subject).to receive(:delay).and_return(10)

      now = 1_000.0
      wall = Time.at(1_000_000)
      stub_monotonic_clock { now }
      allow(Time).to receive(:now) { wall }

      subject.messages_found(queue1, 0) # queue1 paused for 10 s

      wall -= 3_600 # the wall clock steps back one hour
      now += 5
      expect(subject.next_queue).to eq(nil)

      now += 6 # 11 s after the pause started
      expect(subject.next_queue).to eq(queue1)
    end
  end

  describe '#delay' do
    it 'sets delay based on group' do
      delay_polling = Shoryuken::Polling::StrictPriority.new(queues, 25)
      expect(delay_polling.delay).to eq(25.0)
      expect(subject.delay).to eq(1.0)
    end
  end

  describe '#messages_found' do
    it 'pauses a queue if there are no messages found' do
      # [shoryuken, 2]
      # [uppercut,  1]
      queues << queue1
      queues << queue1
      queues << queue2

      expect(subject.active_queues).to eq([[queue1, 2], [queue2, 1]])
      expect(subject).to receive(:pause).with(queue1).and_call_original
      subject.messages_found(queue1, 0)
      expect(subject.active_queues).to eq([[queue2, 1]])
    end

    it 'continues to queue the highest priority queue if messages are found' do
      # [shoryuken, 3]
      # [uppercut,  2]
      # [other,     1]
      queues << queue1
      queues << queue1
      queues << queue1
      queues << queue2
      queues << queue2
      queues << queue3

      expect(subject.next_queue).to eq(queue1)
      subject.messages_found(queue1, 1)
      expect(subject.next_queue).to eq(queue1)
      subject.messages_found(queue1, 1)
      expect(subject.next_queue).to eq(queue1)
    end

    it 'resets the priorities if messages are found part way' do
      # [shoryuken, 3]
      # [uppercut,  2]
      # [other,     1]
      queues << queue1
      queues << queue1
      queues << queue1
      queues << queue2
      queues << queue2
      queues << queue3

      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
      subject.messages_found(queue2, 1)
      expect(subject.next_queue).to eq(queue1)
      expect(subject.next_queue).to eq(queue2)
      expect(subject.next_queue).to eq(queue3)
    end
  end

  describe '#message_processed' do
    it 'removes paused queue, adds to active queues' do
      strategy = Shoryuken::Polling::StrictPriority.new([queue1, queue2])
      strategy.messages_found(queue1, 0)
      expect(strategy.active_queues).to eq([[queue2, 1]])
      strategy.message_processed(queue1)
      expect(strategy.active_queues).to eq([[queue1, 2], [queue2, 1]])
    end

    it 'ends a pause early when the monotonic clock starts before zero' do
      queues << queue1

      allow(subject).to receive(:delay).and_return(10)

      now = -3_600.0
      stub_monotonic_clock { now }

      subject.messages_found(queue1, 0) # pauses queue1
      subject.message_processed(queue1) # marks queue1 to be unpaused

      expect(subject.next_queue).to eq(queue1)
    end
  end

  describe 'thread safety' do
    it 'serializes concurrent next_queue, messages_found and message_processed' do
      strategy = Shoryuken::Polling::StrictPriority.new([queue1, queue2], 10)

      errors = []
      errors_mutex = Mutex.new

      threads = Array.new(6) do
        Thread.new do
          50.times do |i|
            strategy.next_queue
            strategy.messages_found(queue1, i.even? ? 0 : 1)
            strategy.message_processed(queue1)
            strategy.active_queues
          end
        rescue => e
          errors_mutex.synchronize { errors << e }
        end
      end
      threads.each(&:join)

      expect(errors).to be_empty
    end
  end
end
