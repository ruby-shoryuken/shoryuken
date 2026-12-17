# frozen_string_literal: true

RSpec.describe Shoryuken::Fetcher do
  let(:queue)        { instance_double('Shoryuken::Queue', fifo?: false) }
  let(:queue_name)   { 'default' }
  let(:queue_config) { Shoryuken::Polling::QueueConfiguration.new(queue_name, {}) }
  let(:group)        { 'default' }

  let(:sqs_msg) do
    double(
      Shoryuken::Message,
      queue_url: queue_name,
      body: 'test',
      message_id: 'fc754df79cc24c4196ca5996a44b771e'
    )
  end

  subject { described_class.new(group) }

  describe '#fetch' do
    let(:limit) { 1 }

    specify do
      expect(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)

      Shoryuken.sqs_client_receive_message_opts[group] = { wait_time_seconds: 10 }

      expect(queue).to receive(:receive_messages).with(
        {
          wait_time_seconds: 10,
          max_number_of_messages: limit,
          message_attribute_names: ['All'],
          attribute_names: ['All']
        }
      ).and_return([])

      subject.fetch(queue_config, limit)
    end

    it 'publishes fetcher events' do
      # See https://github.com/ruby-shoryuken/shoryuken/issues/435
      # Fetcher should publish events instead of direct logging
      events = []
      Shoryuken.monitor.subscribe('fetcher.started') { |e| events << e }
      Shoryuken.monitor.subscribe('fetcher.completed') { |e| events << e }

      expect(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
      expect(queue).to receive(:receive_messages).and_return([double('SQS Msg')])

      subject.fetch(queue_config, limit)

      expect(events.size).to eq(2)
      expect(events.map(&:name)).to eq(%w[fetcher.started fetcher.completed])
      expect(events.first[:queue]).to eq(queue_name)
      expect(events.last[:message_count]).to eq(1)
    end

    context 'when receive options per queue' do
      let(:limit) { 5 }

      specify do
        expect(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)

        Shoryuken.sqs_client_receive_message_opts[queue_name] = { max_number_of_messages: 1 }

        expect(queue).to receive(:receive_messages).with(
          {
            max_number_of_messages: 1,
            message_attribute_names: ['All'],
            attribute_names: ['All']
          }
        ).and_return([])

        subject.fetch(queue_config, limit)
      end
    end

    context 'when max_number_of_messages opt is great than limit' do
      it 'uses limit' do
        expect(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)

        Shoryuken.sqs_client_receive_message_opts[queue_name] = { max_number_of_messages: 20 }

        expect(queue).to receive(:receive_messages).with(
          {
            max_number_of_messages: limit,
            message_attribute_names: ['All'],
            attribute_names: ['All']
          }
        ).and_return([])

        subject.fetch(queue_config, limit)
      end
    end

    context 'when limit is greater than FETCH_LIMIT' do
      let(:limit) { 20 }

      specify do
        allow(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
        expect(queue).to receive(:receive_messages).with(
          {
            max_number_of_messages: described_class::FETCH_LIMIT, attribute_names: ['All'], message_attribute_names: ['All']
          }
        ).and_return([])

        subject.fetch(queue_config, limit)
      end
    end

    context 'when FIFO' do
      let(:limit) { 10 }
      let(:queue) { instance_double('Shoryuken::Queue', fifo?: true, name: queue_name) }

      it 'polls one message at a time' do
        # see https://github.com/ruby-shoryuken/shoryuken/pull/530

        allow(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
        expect(queue).to receive(:receive_messages).with(
          {
            max_number_of_messages: 1, attribute_names: ['All'], message_attribute_names: ['All']
          }
        ).and_return([])

        subject.fetch(queue_config, limit)
      end

      it 'caps at one message even when the queue config requests more' do
        # A custom polling strategy can put max_number_of_messages in the
        # QueueConfiguration options; the FIFO one-at-a-time guard must still win
        # so SQS can't return several messages from the same group.
        config = Shoryuken::Polling::QueueConfiguration.new(queue_name, max_number_of_messages: 10)

        allow(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
        expect(queue).to receive(:receive_messages)
          .with(hash_including(max_number_of_messages: 1)).and_return([])

        subject.fetch(config, limit)
      end

      context 'with batch=true' do
        it 'polls the provided limit' do
          # see https://github.com/ruby-shoryuken/shoryuken/pull/530

          allow(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
          allow(Shoryuken.worker_registry).to receive(:batch_receive_messages?).with(queue.name).and_return(true)

          expect(queue).to receive(:receive_messages).with(
            {
              max_number_of_messages: limit, attribute_names: ['All'], message_attribute_names: ['All']
            }
          ).and_return([])

          subject.fetch(queue_config, limit)
        end
      end
    end

    context 'when receive_messages fails transiently' do
      before do
        allow(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
        # Don't actually sleep between retries
        allow(subject).to receive(:sleep)
      end

      it 'retries and then succeeds' do
        calls = 0
        allow(queue).to receive(:receive_messages) do
          calls += 1
          raise 'transient' if calls < 3

          []
        end

        expect { subject.fetch(queue_config, 1) }.not_to raise_error
        expect(calls).to eq(3)
      end

      it 're-raises after exhausting the retries' do
        allow(queue).to receive(:receive_messages).and_raise('persistent')

        expect { subject.fetch(queue_config, 1) }.to raise_error('persistent')
      end

      it 'backs off incrementally between attempts (1s, 2s, 3s)' do
        allow(queue).to receive(:receive_messages).and_raise('persistent')

        expect(subject).to receive(:sleep).with(1).ordered
        expect(subject).to receive(:sleep).with(2).ordered
        expect(subject).to receive(:sleep).with(3).ordered

        expect { subject.fetch(queue_config, 1) }.to raise_error('persistent')
      end
    end
  end

  describe '#receive_limit' do
    before do
      allow(Shoryuken::Client).to receive(:queues).with(queue_name).and_return(queue)
    end

    it 'returns the limit' do
      expect(subject.receive_limit(queue_config, 4)).to eq(4)
    end

    it 'caps at FETCH_LIMIT' do
      expect(subject.receive_limit(queue_config, 11)).to eq(described_class::FETCH_LIMIT)
    end

    it 'caps at the max_number_of_messages receive option' do
      Shoryuken.sqs_client_receive_message_opts[queue_name] = { max_number_of_messages: 2 }

      expect(subject.receive_limit(queue_config, 4)).to eq(2)
    end

    it 'caps at the max_number_of_messages queue option' do
      config = Shoryuken::Polling::QueueConfiguration.new(queue_name, max_number_of_messages: 3)

      expect(subject.receive_limit(config, 4)).to eq(3)
    end

    context 'when FIFO' do
      let(:queue) { instance_double('Shoryuken::Queue', fifo?: true, name: queue_name) }

      it 'returns one' do
        expect(subject.receive_limit(queue_config, 4)).to eq(1)
      end
    end
  end
end
