# frozen_string_literal: true

RSpec.describe Shoryuken::Queue do
  let(:credentials) { Aws::Credentials.new('access_key_id', 'secret_access_key') }
  let(:sqs) { Aws::SQS::Client.new(stub_responses: true, credentials: credentials) }
  let(:queue_name) { 'shoryuken' }
  let(:queue_url) { "https://sqs.eu-west-1.amazonaws.com:6059/0123456789/#{queue_name}" }

  subject { described_class.new(sqs, queue_name) }

  before do
    # Required as Aws::SQS::Client.get_queue_url returns 'String' when responses are stubbed,
    # which is not accepted by Aws::SQS::Client.get_queue_attributes for :queue_name parameter.
    allow(subject).to receive(:url).and_return(queue_url)
  end

  describe '#new' do
    context 'when queue URL supplied' do
      it 'instantiates by URL and validate the URL' do
        expect_any_instance_of(described_class).to receive(:fifo?).and_return(false)

        subject = described_class.new(sqs, queue_url)

        expect(subject.name).to eq(queue_name)
      end
    end

    context 'when a non SQS queue URL' do
      let(:queue_url) { "http://localhost:4576/queue/#{queue_name}" }

      it 'instantiates by URL and validate the URL' do
        # See https://github.com/ruby-shoryuken/shoryuken/pull/551
        expect_any_instance_of(described_class).to receive(:fifo?).and_return(false)

        subject = described_class.new(sqs, queue_url)

        expect(subject.name).to eq(queue_name)
      end
    end

    context 'when queue ARN supplied' do
      let(:queue_arn) { 'arn:aws:sqs:ap-southeast-2:000000000000:queue-name' }

      it 'initializes by URL and validate the URL' do
        subject = described_class.new(sqs, queue_arn)

        expect(subject.name).to eq('queue-name')
        expect(subject.url).to eq('https://sqs.ap-southeast-2.amazonaws.com/000000000000/queue-name')
      end
    end

    context 'when queue ARN of the China partition supplied' do
      let(:queue_arn) { 'arn:aws-cn:sqs:cn-north-1:000000000000:queue-name' }

      it 'initializes by the China partition URL' do
        subject = described_class.new(sqs, queue_arn)

        expect(subject.name).to eq('queue-name')
        expect(subject.url).to eq('https://sqs.cn-north-1.amazonaws.com.cn/000000000000/queue-name')
      end
    end

    context 'when invalid queue ARN supplied' do
      let(:queue_arn) { 'arn:aws:sqs::000000000000:queue-name' }

      it 'raises an error' do
        expect do
          described_class.new(sqs, queue_arn)
        end.to raise_error(
          'Invalid ARN: arn:aws:sqs::000000000000:queue-name. A valid ARN must include: region, account_id and resource.'
        )
      end
    end

    context 'when queue name supplied' do
      subject { described_class.new(sqs, queue_name) }

      specify do
        expect(subject.name).to eq(queue_name)
      end
    end

    context 'when queue name supplied as a Symbol' do
      subject { described_class.new(sqs, queue_name.to_sym) }

      specify do
        expect(subject.name).to eq(queue_name)
      end
    end

    context 'when nil supplied' do
      it 'raises QueueNotSpecifiedError' do
        expect { described_class.new(sqs, nil) }.to raise_error(
          Shoryuken::Errors::QueueNotSpecifiedError,
          'No queue name given: pass a queue name, URL or ARN'
        )
      end
    end

    %w[NonExistentQueue QueueDoesNotExist].each do |code|
      context "when SQS reports the queue missing as #{code}" do
        it 'raises QueueNotFoundError naming the queue' do
          sqs.stub_responses(:get_queue_url, code)

          expect { described_class.new(sqs, 'missing') }.to raise_error(
            Shoryuken::Errors::QueueNotFoundError,
            'The specified queue missing does not exist.'
          )
        end
      end
    end
  end

  describe '#delete_messages' do
    let(:entries) do
      [
        { id: '1', receipt_handle:  '1' },
        { id: '2', receipt_handle:  '2' }
      ]
    end

    it 'deletes' do
      expect(sqs).to receive(:delete_message_batch).with(
        { entries: entries, queue_url: queue_url }
      ).and_return(double(failed: []))

      subject.delete_messages(entries: entries)
    end

    context 'when it fails' do
      it 'logs the reason' do
        failure = double(id: 'id', code: 'code', message: '...', sender_fault: false)
        logger = double 'Logger'

        expect(sqs).to(
          receive(:delete_message_batch).with(
            { entries: entries, queue_url: queue_url }
          ).and_return(double(failed: [failure]))
        )
        expect(subject).to receive(:logger).and_return(logger)
        expect(logger).to receive(:error)

        subject.delete_messages(entries: entries)
      end

      it 'returns true' do
        failure = double(id: 'id', code: 'code', message: '...', sender_fault: false)
        allow(sqs).to receive(:delete_message_batch).and_return(double(failed: [failure]))
        allow(subject).to receive(:logger).and_return(double('Logger', error: nil))

        expect(subject.delete_messages(entries: entries)).to be true
      end
    end

    context 'when several deletes fail' do
      let(:failures) do
        [
          double(id: '1', code: 'c1', message: 'm1', sender_fault: false),
          double(id: '2', code: 'c2', message: 'm2', sender_fault: true)
        ]
      end

      it 'logs every failure, not just the first' do
        logger = double('Logger')
        allow(sqs).to receive(:delete_message_batch).and_return(double(failed: failures))
        allow(subject).to receive(:logger).and_return(logger)

        # Real Logger#error returns true; that truthy return made the old `any?`
        # short-circuit after the first failure, so the rest went unlogged.
        expect(logger).to receive(:error).twice.and_return(true)

        subject.delete_messages(entries: entries)
      end
    end

    context 'when all deletes succeed' do
      it 'returns false' do
        allow(sqs).to receive(:delete_message_batch).and_return(double(failed: []))

        expect(subject.delete_messages(entries: entries)).to be false
      end
    end
  end

  describe '#send_message' do
    before { allow(subject).to receive(:fifo?).and_return(false) }

    it 'accepts SQS request parameters' do
      # https://docs.aws.amazon.com/sdkforruby/api/Aws/SQS/Client.html#send_message-instance_method
      expect(sqs).to receive(:send_message).with(hash_including(message_body: 'msg1'))

      subject.send_message(message_body: 'msg1')
    end

    it 'accepts a string' do
      expect(sqs).to receive(:send_message).with(hash_including(message_body: 'msg1'))

      subject.send_message('msg1')
    end

    it 'does not change the caller Hash' do
      options = { message_body: 'msg1' }
      allow(sqs).to receive(:send_message)

      subject.send_message(options)

      expect(options).to eq(message_body: 'msg1')
    end

    it 'does not change the caller Hash when the body is a Hash' do
      options = { message_body: { 'a' => 1 } }
      allow(sqs).to receive(:send_message)

      subject.send_message(options)

      expect(options).to eq(message_body: { 'a' => 1 })
    end

    it 'accepts a frozen Hash' do
      expect(sqs).to receive(:send_message).with(hash_including(message_body: '{"a":1}'))

      subject.send_message({ message_body: { 'a' => 1 } }.freeze)
    end

    context 'when a client middleware' do
      let(:client_middleware) do
        Class.new do
          def call(options)
            options[:message_body] = 'changed'

            yield
          end
        end
      end

      before do
        allow(Shoryuken).to receive(:server?).and_return(false)
        Shoryuken.configure_client do |config|
          config.client_middleware do |chain|
            chain.add client_middleware
          end
        end
      end

      after do
        Shoryuken.configure_client do |config|
          config.client_middleware do |chain|
            chain.remove client_middleware
          end
        end
      end

      it 'invokes the client middleware' do
        expect(sqs).to receive(:send_message).with(hash_including(message_body: 'changed'))

        subject.send_message(message_body: 'original')
      end
    end

    context 'when FIFO' do
      before { allow(subject).to receive(:fifo?).and_return(true) }

      it 'auto-generates message_group_id and message_deduplication_id by default' do
        expect(sqs).to receive(:send_message) do |arg|
          expect(arg[:message_group_id]).to eq described_class::MESSAGE_GROUP_ID
          expect(arg[:message_deduplication_id]).to be
        end

        subject.send_message(message_body: 'msg1')
      end

      it 'adds the FIFO attributes to a String body' do
        expect(sqs).to receive(:send_message) do |arg|
          expect(arg[:message_group_id]).to eq described_class::MESSAGE_GROUP_ID
          expect(arg[:message_deduplication_id]).to be
        end

        subject.send_message('msg1')
      end

      it 'does not change the caller Hash' do
        options = { message_body: 'msg1' }
        allow(sqs).to receive(:send_message)

        subject.send_message(options)

        expect(options).to eq(message_body: 'msg1')
      end

      it 'generates a new dedup id when the same Hash is reused with a new body' do
        options = { message_body: 'msg1' }
        dedup_ids = []
        allow(sqs).to receive(:send_message) { |params| dedup_ids << params[:message_deduplication_id] }

        subject.send_message(options)
        options[:message_body] = 'msg2'
        subject.send_message(options)

        expect(dedup_ids.uniq.size).to eq(2)
      end

      it 'accepts a frozen Hash' do
        expect(sqs).to receive(:send_message).with(hash_including(message_group_id: described_class::MESSAGE_GROUP_ID))

        subject.send_message({ message_body: 'msg1' }.freeze)
      end

      context 'and Shoryuken.fifo_message_deduplication is disabled' do
        before { Shoryuken.fifo_message_deduplication = false }

        it 'does not auto-generate a message_deduplication_id' do
          expect(sqs).to receive(:send_message) do |arg|
            expect(arg[:message_group_id]).to eq described_class::MESSAGE_GROUP_ID
            expect(arg).not_to have_key(:message_deduplication_id)
          end

          subject.send_message(message_body: 'msg1')
        end
      end
    end
  end

  describe '#send_messages' do
    before { allow(subject).to receive(:fifo?).and_return(false) }

    it 'accepts SQS request parameters' do
      # https://docs.aws.amazon.com/sdkforruby/api/Aws/SQS/Client.html#send_message_batch-instance_method
      expect(sqs).to(
        receive(:send_message_batch).with(
          hash_including(
            entries: [{ id: '0', message_body: 'msg1' }, { id: '1', message_body: 'msg2' }]
          )
        )
      )

      subject.send_messages(entries: [{ id: '0', message_body: 'msg1' }, { id: '1', message_body: 'msg2' }])
    end

    it 'accepts an array of messages' do
      options = { entries: [
        { id: '0', message_body: 'msg1', delay_seconds: 1, message_attributes: { attr: 'attr1' } },
        { id: '1', message_body: 'msg2', delay_seconds: 1, message_attributes: { attr: 'attr2' } }
      ] }
      expect(sqs).to receive(:send_message_batch).with(hash_including(options))

      subject.send_messages(
        [
          { message_body: 'msg1', delay_seconds: 1, message_attributes: { attr: 'attr1' } },
          { message_body: 'msg2', delay_seconds: 1, message_attributes: { attr: 'attr2' } }
        ]
      )
    end

    it 'does not change the caller entries' do
      options = { entries: [{ id: '0', message_body: 'msg1' }] }
      allow(sqs).to receive(:send_message_batch)

      subject.send_messages(options)

      expect(options).to eq(entries: [{ id: '0', message_body: 'msg1' }])
    end

    it 'does not change the caller entries when a body is a Hash' do
      options = { entries: [{ id: '0', message_body: { 'a' => 1 } }] }
      allow(sqs).to receive(:send_message_batch)

      subject.send_messages(options)

      expect(options).to eq(entries: [{ id: '0', message_body: { 'a' => 1 } }])
    end

    it 'JSON-encodes a Hash body in a batch entry' do
      expect(sqs).to receive(:send_message_batch).with(
        hash_including(entries: [{ id: '0', message_body: '{"a":1}' }])
      )

      subject.send_messages(entries: [{ id: '0', message_body: { 'a' => 1 } }])
    end

    context 'when a client middleware' do
      let(:calls) { [] }
      let(:client_middleware) do
        calls = self.calls

        Class.new do
          define_method(:call) do |options, &block|
            calls << [:before, options[:message_body], options[:queue_url]]
            next if options[:message_body] == 'skip'

            options[:message_attributes] ||= {}
            options[:message_attributes]['traceparent'] = { string_value: options[:id], data_type: 'String' }
            block.call
            calls << [:after, options[:message_body]]
          end
        end
      end

      before do
        allow(Shoryuken).to receive(:server?).and_return(false)
        Shoryuken.configure_client do |config|
          config.client_middleware do |chain|
            chain.add client_middleware
          end
        end
      end

      after do
        Shoryuken.configure_client do |config|
          config.client_middleware do |chain|
            chain.remove client_middleware
          end
        end
      end

      it 'runs it for each entry and sends the changed entries without queue_url' do
        expect(sqs).to receive(:send_message_batch) do |arg|
          calls << :send

          expect(arg[:queue_url]).to eq(queue_url)
          expect(arg[:entries]).to eq(
            [
              {
                id: '0',
                message_body: 'msg1',
                message_attributes: { 'traceparent' => { string_value: '0', data_type: 'String' } }
              },
              {
                id: '1',
                message_body: 'msg2',
                message_attributes: { 'traceparent' => { string_value: '1', data_type: 'String' } }
              }
            ]
          )

          Aws::SQS::Types::SendMessageBatchResult.new(successful: [], failed: [])
        end

        subject.send_messages(%w[msg1 msg2])

        expect(calls).to eq(
          [
            [:before, 'msg1', queue_url],
            [:after, 'msg1'],
            [:before, 'msg2', queue_url],
            [:after, 'msg2'],
            :send
          ]
        )
      end

      it 'leaves out an entry whose middleware does not yield' do
        expect(sqs).to receive(:send_message_batch) do |arg|
          expect(arg[:entries].map { |entry| entry[:id] }).to eq(%w[0 2])

          Aws::SQS::Types::SendMessageBatchResult.new(successful: [], failed: [])
        end

        subject.send_messages(%w[msg1 skip msg3])
      end

      context 'and a middleware yields twice' do
        let(:retrying_middleware) do
          Class.new do
            def call(_options)
              yield
              yield
            end
          end
        end

        before do
          Shoryuken.configure_client do |config|
            config.client_middleware do |chain|
              chain.add retrying_middleware
            end
          end
        end

        after do
          Shoryuken.configure_client do |config|
            config.client_middleware do |chain|
              chain.remove retrying_middleware
            end
          end
        end

        it 'sends each entry once' do
          expect(sqs).to receive(:send_message_batch) do |arg|
            expect(arg[:entries].map { |entry| entry[:id] }).to eq(%w[0 1])

            Aws::SQS::Types::SendMessageBatchResult.new(successful: [], failed: [])
          end

          subject.send_messages(%w[msg1 msg2])
        end
      end

      context 'and the middleware grows the entries over 1 MiB' do
        let(:bodies) { Array.new(4) { |i| i.to_s * 262_130 } }
        let(:requests) { [] }

        it 'sends them in more requests and merges the results' do
          allow(sqs).to receive(:send_message_batch) do |arg|
            ids = arg[:entries].map { |entry| entry[:id] }
            requests << ids

            Aws::SQS::Types::SendMessageBatchResult.new(
              successful: ids[0...-1].map { |id| Aws::SQS::Types::SendMessageBatchResultEntry.new(id: id) },
              failed: [Aws::SQS::Types::BatchResultErrorEntry.new(id: ids.last, code: 'code', sender_fault: false)]
            )
          end

          response = subject.send_messages(bodies)

          expect(requests).to eq([%w[0 1 2], %w[3]])
          expect(response.successful.map(&:id)).to eq(%w[0 1])
          expect(response.failed.map(&:id)).to eq(%w[2 3])
        end

        it 'counts binary attribute values' do
          entries = Array.new(4) do |i|
            {
              id: i.to_s,
              message_body: i.to_s * 262_000,
              message_attributes: { 'bin' => { binary_value: 'b' * 120, data_type: 'Binary' } }
            }
          end

          allow(sqs).to receive(:send_message_batch) do |arg|
            requests << arg[:entries].map { |entry| entry[:id] }

            Aws::SQS::Types::SendMessageBatchResult.new(successful: [], failed: [])
          end

          subject.send_messages(entries: entries)

          expect(requests).to eq([%w[0 1 2], %w[3]])
        end

        it 'reports the entries of a later request that raises as failed and sends the requests after it' do
          allow(sqs).to receive(:send_message_batch) do |arg|
            ids = arg[:entries].map { |entry| entry[:id] }
            requests << ids
            raise Aws::SQS::Errors::RequestThrottled.new(nil, 'throttled') if ids == %w[1]

            Aws::SQS::Types::SendMessageBatchResult.new(
              successful: ids.map { |id| Aws::SQS::Types::SendMessageBatchResultEntry.new(id: id) },
              failed: []
            )
          end

          response = subject.send_messages(Array.new(3) { |i| i.to_s * 600_000 })

          expect(requests).to eq([%w[0], %w[1], %w[2]])
          expect(response.successful.map(&:id)).to eq(%w[0 2])
          expect(response.failed.map(&:id)).to eq(%w[1])
          expect(response.failed.first.code).to eq('Aws::SQS::Errors::RequestThrottled')
          expect(response.failed.first.message).to eq('throttled')
        end

        it 'raises when the first request raises' do
          allow(sqs).to receive(:send_message_batch).and_raise(Aws::SQS::Errors::RequestThrottled.new(nil, 'throttled'))

          expect { subject.send_messages(bodies) }.to raise_error(Aws::SQS::Errors::RequestThrottled)
        end
      end

      it 'sends no request and returns an empty result when no middleware yields' do
        expect(sqs).not_to receive(:send_message_batch)

        response = subject.send_messages(%w[skip skip])

        expect(response.successful).to eq([])
        expect(response.failed).to eq([])
      end
    end

    context 'when FIFO' do
      before do
        allow(subject).to receive(:fifo?).and_return(true)
      end

      it 'does not change the caller entries' do
        options = { entries: [{ id: '0', message_body: 'msg1' }] }
        allow(sqs).to receive(:send_message_batch)

        subject.send_messages(options)

        expect(options).to eq(entries: [{ id: '0', message_body: 'msg1' }])
      end

      it 'adds the FIFO attributes to Hash-form entries' do
        expect(sqs).to receive(:send_message_batch) do |arg|
          first_entry = arg[:entries].first

          expect(first_entry[:message_group_id]).to eq described_class::MESSAGE_GROUP_ID
          expect(first_entry[:message_deduplication_id]).to eq Digest::SHA256.hexdigest('msg1')
        end

        subject.send_messages(entries: [{ id: '0', message_body: 'msg1' }])
      end

      context 'and message_group_id and message_deduplication_id are absent' do
        it 'sets default values' do
          expect(sqs).to receive(:send_message_batch) do |arg|
            first_entry = arg[:entries].first

            expect(first_entry[:message_group_id]).to eq described_class::MESSAGE_GROUP_ID
            expect(first_entry[:message_deduplication_id]).to be
          end

          subject.send_messages([{ message_body: 'msg1', message_attributes: { attr: 'attr1' } }])
        end

        it 'derives the id from the full body, so bodies differing only in an embedded id are not deduplicated' do
          # Guards the ActiveJob opt-out path: when the adapter omits its own id
          # (active_job dedup disabled), this fallback still hashes the full body
          # - which for ActiveJob includes the per-enqueue job_id - so distinct
          # enqueues get distinct ids and are NOT silently collapsed by SQS.
          expect(sqs).to receive(:send_message_batch) do |arg|
            ids = arg[:entries].map { |e| e[:message_deduplication_id] }

            expect(ids).to all(be)
            expect(ids.uniq.length).to eq(2)
          end

          subject.send_messages(
            [
              { message_body: JSON.dump('job_id' => 'a', 'arguments' => ['same']) },
              { message_body: JSON.dump('job_id' => 'b', 'arguments' => ['same']) }
            ]
          )
        end
      end

      context 'and message_group_id and message_deduplication_id are present' do
        it 'preserves existing values' do
          expect(sqs).to receive(:send_message_batch) do |arg|
            first_entry = arg[:entries].first

            expect(first_entry[:message_group_id]).to eq 'my group'
            expect(first_entry[:message_deduplication_id]).to eq 'my id'
          end

          subject.send_messages(
            [
              { message_body: 'msg1',
                message_attributes: { attr: 'attr1' },
                message_group_id: 'my group',
                message_deduplication_id: 'my id' }
            ]
          )
        end
      end

      context 'and Shoryuken.fifo_message_deduplication is disabled' do
        before { Shoryuken.fifo_message_deduplication = false }

        it 'does not auto-generate a message_deduplication_id' do
          expect(sqs).to receive(:send_message_batch) do |arg|
            first_entry = arg[:entries].first

            expect(first_entry[:message_group_id]).to eq described_class::MESSAGE_GROUP_ID
            expect(first_entry).not_to have_key(:message_deduplication_id)
          end

          subject.send_messages([{ message_body: 'msg1', message_attributes: { attr: 'attr1' } }])
        end

        it 'still honors an explicit message_deduplication_id' do
          expect(sqs).to receive(:send_message_batch) do |arg|
            first_entry = arg[:entries].first

            expect(first_entry[:message_deduplication_id]).to eq 'my id'
          end

          subject.send_messages(
            [{ message_body: 'msg1', message_attributes: { attr: 'attr1' }, message_deduplication_id: 'my id' }]
          )
        end
      end
    end

    it 'accepts an array of string' do
      expect(sqs).to(
        receive(:send_message_batch).with(
          hash_including(entries: [{ id: '0', message_body: 'msg1' }, { id: '1', message_body: 'msg2' }])
        )
      )

      subject.send_messages(%w[msg1 msg2])
    end

    context 'when some sends fail' do
      it 'logs each failure (so bulk/enqueue_all drops are not silent)' do
        failure = double(id: '1', code: 'code', message: '...', sender_fault: false)
        logger = double('Logger')
        allow(sqs).to receive(:send_message_batch).and_return(double(failed: [failure]))
        allow(subject).to receive(:logger).and_return(logger)

        expect(logger).to receive(:error)

        subject.send_messages(entries: [{ id: '0', message_body: 'msg1' }])
      end
    end
  end

  describe '#fifo?' do
    let(:attribute_response) { double 'Aws::SQS::Types::GetQueueAttributesResponse' }
    before do
      allow(attribute_response).to(
        receive(:attributes).and_return('FifoQueue' => fifo.to_s, 'ContentBasedDeduplication' => 'true')
      )
      allow(subject).to receive(:url).and_return(queue_url)
      allow(sqs).to(
        receive(:get_queue_attributes).with(queue_url: queue_url, attribute_names: ['All']).and_return(attribute_response)
      )
    end

    context 'when queue is FIFO' do
      let(:fifo) { true }

      specify { expect(subject.fifo?).to be }

      it 'memoizes response' do
        expect(sqs).to(
          receive(:get_queue_attributes).with(queue_url: queue_url, attribute_names: ['All']).and_return(attribute_response)
        ).exactly(1).times

        subject.fifo?
        subject.fifo?
      end
    end

    context 'when queue is not FIFO' do
      let(:fifo) { false }

      specify { expect(subject.fifo?).to_not be }

      it 'memoizes response' do
        expect(sqs).to(
          receive(:get_queue_attributes).with(queue_url: queue_url, attribute_names: ['All']).and_return(attribute_response)
        ).exactly(1).times

        subject.fifo?
        subject.fifo?
      end
    end
  end

  describe '#max_receive_count' do
    let(:attribute_response) { double 'Aws::SQS::Types::GetQueueAttributesResponse' }

    before do
      allow(attribute_response).to receive(:attributes).and_return(attributes)
      allow(sqs).to(
        receive(:get_queue_attributes).with(queue_url: queue_url, attribute_names: ['All']).and_return(attribute_response)
      )
    end

    context 'when the queue has a redrive policy' do
      let(:attributes) do
        {
          'RedrivePolicy' => {
            deadLetterTargetArn: 'arn:aws:sqs:eu-west-1:0123456789:dlq',
            maxReceiveCount: '5'
          }.to_json
        }
      end

      specify { expect(subject.max_receive_count).to eq(5) }

      it 'memoizes response' do
        expect(sqs).to(
          receive(:get_queue_attributes).with(queue_url: queue_url, attribute_names: ['All']).and_return(attribute_response)
        ).exactly(1).times

        subject.max_receive_count
        subject.max_receive_count
      end
    end

    context 'when the queue has no redrive policy' do
      let(:attributes) { { 'VisibilityTimeout' => '30' } }

      specify { expect(subject.max_receive_count).to be_nil }

      it 'memoizes response' do
        expect(sqs).to(
          receive(:get_queue_attributes).with(queue_url: queue_url, attribute_names: ['All']).and_return(attribute_response)
        ).exactly(1).times

        subject.max_receive_count
        subject.max_receive_count
      end
    end
  end

  describe '#visibility_timeout' do
    let(:attribute_response) { double 'Aws::SQS::Types::GetQueueAttributesResponse' }

    before do
      allow(attribute_response).to(
        receive(:attributes).and_return('VisibilityTimeout' => 30)
      )
      allow(subject).to receive(:url).and_return(queue_url)
    end

    context 'when cache is disabled' do
      specify do
        Shoryuken.cache_visibility_timeout = false

        expect(sqs).to(
          receive(:get_queue_attributes).with(
            queue_url: queue_url,
            attribute_names: ['All']
          ).and_return(attribute_response).exactly(3).times
        )
        expect(subject.visibility_timeout).to eq(30)
        expect(subject.visibility_timeout).to eq(30)
        expect(subject.visibility_timeout).to eq(30)
      end
    end

    context 'when cache is enabled' do
      it 'memoizes response' do
        Shoryuken.cache_visibility_timeout = true

        expect(sqs).to(
          receive(:get_queue_attributes).with(
            { queue_url: queue_url, attribute_names: ['All'] }
          ).and_return(attribute_response).once
        )
        expect(subject.visibility_timeout).to eq(30)
        expect(subject.visibility_timeout).to eq(30)
        expect(subject.visibility_timeout).to eq(30)
      end
    end
  end

  describe '.delay_seconds' do
    it 'rounds a fraction of a second up' do
      expect(described_class.delay_seconds(0.3)).to eq(1)
      expect(described_class.delay_seconds(899.2)).to eq(900)
    end

    it 'returns a whole number of seconds unchanged' do
      expect(described_class.delay_seconds(900.0)).to eq(900)
    end

    it 'returns 0 for a negative delay' do
      expect(described_class.delay_seconds(-5.7)).to eq(0)
    end

    it 'raises InvalidDelayError for a delay over 900 seconds' do
      expect { described_class.delay_seconds(900.4) }.to raise_error(
        Shoryuken::Errors::InvalidDelayError, 'The maximum allowed delay is 15 minutes'
      )
    end
  end
end
