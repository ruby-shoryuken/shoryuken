# frozen_string_literal: true

require 'shared_examples_for_active_job'
require 'active_job/queue_adapters/shoryuken_adapter'
require 'active_job/queue_adapters/shoryuken_concurrent_send_adapter'

RSpec.describe ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter do
  include_examples 'active_job_adapters'

  let(:options) { {} }
  let(:error_handler) { -> {} }
  let(:success_handler) { -> {} }

  before do
    allow_any_instance_of(Shoryuken::Helpers::ThreadPool).to receive(:post) do |_pool, &block|
      block.call
      true
    end
  end

  subject { described_class.new(success_handler, error_handler) }

  it 'is an AbstractAdapter without Rails' do
    expect(defined?(Rails)).to be_nil
    expect(described_class < ActiveJob::QueueAdapters::AbstractAdapter).to be(true)
  end

  context 'when success' do
    it 'calls success_handler' do
      response = true
      allow(queue).to receive(:send_message).and_return(response)
      expect(success_handler).to receive(:call).with(response, job, options)

      subject.enqueue(job, options)
    end
  end

  context 'when failure' do
    it 'calls error_handler' do
      response = Aws::SQS::Errors::InternalError.new('error', 'error')

      allow(queue).to receive(:send_message).and_raise(response)
      expect(error_handler).to receive(:call).with(response, job, options).and_call_original

      subject.enqueue(job, options)
    end
  end

  describe '#enqueue_at' do
    it 'calls error_handler when the queue lookup fails for a timestamp in the past' do
      error = Aws::SQS::Errors::QueueDoesNotExist.new(nil, 'The specified queue does not exist.')
      allow(Shoryuken::Client).to receive(:queues).with(job.queue_name).and_raise(error)
      expect(error_handler).to receive(:call).with(error, job, { delay_seconds: 0 })

      expect { subject.enqueue_at(job, Time.current.to_f - 30) }.not_to raise_error
    end
  end

  describe '#wait_for_pending_sends' do
    # Run sends on real threads (instead of in the caller, as stubbed above)
    # so sends are genuinely in-flight and the drain has something to wait for.
    let(:success_handler) { ->(_response, _job, _options) {} }
    let(:error_handler) { ->(_error, _job, _options) {} }

    before do
      allow_any_instance_of(Shoryuken::Helpers::ThreadPool).to receive(:post).and_call_original
      allow(Shoryuken).to receive(:register_worker)
    end

    it 'returns true when there are no pending sends' do
      expect(subject.wait_for_pending_sends(1)).to be true
    end

    it 'blocks until an in-flight send completes' do
      completed = Shoryuken::Helpers::AtomicBoolean.new(false)
      allow(queue).to receive(:send_message) do
        sleep 0.3
        completed.make_true
        true
      end

      subject.enqueue(job, options)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(subject.wait_for_pending_sends(5)).to be true
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(completed.true?).to be true
      expect(elapsed).to be >= 0.2
    end

    it 'does not start a send before it is tracked, so a drain cannot miss it' do
      started = Shoryuken::Helpers::AtomicBoolean.new(false)
      allow(queue).to receive(:send_message) do
        started.make_true
        true
      end

      tracked_before_post = nil
      allow_any_instance_of(Shoryuken::Helpers::ThreadPool).to receive(:post).and_wrap_original do |original, &block|
        tracked_before_post = !subject.wait_for_pending_sends(0)
        original.call(&block)
      end

      subject.enqueue(job, options)

      expect(tracked_before_post).to be true
      expect(subject.wait_for_pending_sends(5)).to be true
      expect(started.true?).to be true
    end

    it 'returns false when sends do not finish within the timeout' do
      allow(queue).to receive(:send_message) do
        sleep 2
        true
      end

      subject.enqueue(job, options)

      expect(subject.wait_for_pending_sends(0.2)).to be false
    end

    it 'stops tracking sends once they resolve (no unbounded growth)' do
      allow(queue).to receive(:send_message).and_return(true)

      3.times { subject.enqueue(job, options) }
      expect(subject.wait_for_pending_sends(5)).to be true

      # Removal happens on the resolving thread, so poll the mutex-guarded set.
      mutex = described_class.const_get(:PENDING_SENDS_MUTEX)
      pending_count = -> { mutex.synchronize { subject.send(:pending_sends).futures.size } }
      50.times do
        break if pending_count.call.zero?

        sleep 0.02
      end

      expect(pending_count.call).to eq(0)
    end

    it 'does not wait in a forked child for sends that were in flight in the parent' do
      skip 'fork is not supported on this platform' unless Process.respond_to?(:fork)

      allow(queue).to receive(:send_message) do
        sleep 1
        true
      end

      subject.enqueue(job, options)

      reader, writer = IO.pipe
      pid = fork do
        reader.close
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        drained = subject.wait_for_pending_sends(5)
        writer.write("#{drained} #{Process.clock_gettime(Process::CLOCK_MONOTONIC) - started}")
        writer.close
        exit!(0)
      end
      writer.close
      drained, elapsed = reader.read.split
      Process.wait(pid)

      expect(drained).to eq('true')
      expect(elapsed.to_f).to be < 1
      expect(subject.wait_for_pending_sends(5)).to be true
    end

    it 'sends from a forked child after the parent pool has an idle thread' do
      skip 'fork is not supported on this platform' unless Process.respond_to?(:fork)

      allow(queue).to receive(:send_message).and_return(true)

      subject.enqueue(job, options)
      expect(subject.wait_for_pending_sends(5)).to be true
      # Lets the parent's pool thread become idle, so a pool shared with the child would hand it the send
      sleep 0.1

      reader, writer = IO.pipe
      pid = fork do
        reader.close
        writer.write(subject.enqueue(job, options).wait(5).to_s)
        writer.close
        exit!(0)
      end
      writer.close
      resolved = reader.read
      Process.wait(pid)

      expect(resolved).to eq('true')
    end

    it 'resolves the send and calls the error handler when the send raises any Exception' do
      error = NotImplementedError.new('send failed')
      allow(queue).to receive(:send_message).and_raise(error)
      allow(error_handler).to receive(:call)

      future = subject.enqueue(job, options)

      expect(future.wait(5)).to be true
      expect(error_handler).to have_received(:call).with(error, job, options)
    end

    it 'stops tracking a send whose post fails' do
      allow_any_instance_of(Shoryuken::Helpers::ThreadPool).to receive(:post).and_raise(ThreadError, "can't create Thread")

      expect { subject.enqueue(job, options) }.to raise_error(ThreadError)
      expect(subject.wait_for_pending_sends(0)).to be true
    end

    it 'tracks sends for a subclass whose initialize does not call super' do
      subclass = Class.new(described_class) do
        def initialize; end # rubocop:disable Lint/MissingSuper
      end
      adapter = subclass.new
      allow(queue).to receive(:send_message).and_return(true)

      expect { adapter.enqueue(job, options) }.not_to raise_error
      expect(adapter.wait_for_pending_sends(5)).to be true
    end
  end
end
