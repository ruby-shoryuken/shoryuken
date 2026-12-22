# frozen_string_literal: true

RSpec.describe Shoryuken::Middleware::Server::Timing do
  let(:queue) { 'default' }
  let(:sqs_queue) { double Shoryuken::Queue, visibility_timeout: 60 }

  let(:sqs_msg) do
    double(
      Shoryuken::Message,
      queue_url: queue,
      body: 'test',
      message_id: 'fc754df7-9cc2-4c41-96ca-5996a44b771e'
    )
  end

  before do
    allow(Shoryuken::Client).to receive(:queues).with(queue).and_return(sqs_queue)
  end

  it 'logs timing' do
    expect(Shoryuken.logger).to receive(:info) do |&block|
      expect(block.call).to match(/started at/)
    end
    expect(Shoryuken.logger).to receive(:info) do |&block|
      expect(block.call).to match(/completed in/)
    end

    subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) {}
  end

  context 'when exceeded the `visibility_timeout`' do
    it 'logs exceeded' do
      allow(subject).to receive(:elapsed).and_return(120_000)

      expect(Shoryuken.logger).to receive(:info) do |&block|
        expect(block.call).to match(/started at/)
      end
      expect(Shoryuken.logger).to receive(:info) do |&block|
        expect(block.call).to match(/completed in/)
      end
      expect(Shoryuken.logger).to receive(:warn) do |&block|
        expect(block.call).to match('exceeded the visibility timeout by 60000 ms')
      end

      subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) {}
    end
  end

  context 'with a receive-time visibility_timeout shorter than the queue attribute' do
    it 'warns against the receive-time visibility_timeout' do
      Shoryuken.sqs_client_receive_message_opts[queue] = { visibility_timeout: 4 }
      allow(subject).to receive(:elapsed).and_return(12_000)

      expect(Shoryuken.logger).to receive(:warn) do |&block|
        expect(block.call).to match('exceeded the visibility timeout by 8000 ms')
      end

      subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) {}
    end
  end

  context 'when the worker has auto_visibility_timeout' do
    let(:auto_extend_worker_class) do
      Class.new do
        include Shoryuken::Worker

        shoryuken_options auto_visibility_timeout: true

        def perform(_sqs_msg, _body); end
      end
    end

    it 'does not warn and does not read the queue visibility timeout' do
      allow(subject).to receive(:elapsed).and_return(120_000)

      expect(Shoryuken::Client).not_to receive(:queues)
      expect(Shoryuken.logger).not_to receive(:warn)

      subject.call(auto_extend_worker_class.new, queue, sqs_msg, sqs_msg.body) {}
    end
  end

  context 'when a batch worker has auto_visibility_timeout' do
    let(:batch_worker_class) do
      Class.new do
        include Shoryuken::Worker

        shoryuken_options queue: 'batch', batch: true, auto_visibility_timeout: true

        def perform(_sqs_msgs, _bodies); end
      end
    end

    it 'warns, because batches are not auto extended' do
      allow(subject).to receive(:elapsed).and_return(120_000)

      expect(Shoryuken.logger).to receive(:warn) do |&block|
        expect(block.call).to match('exceeded the visibility timeout by 60000 ms')
      end

      subject.call(batch_worker_class.new, queue, [sqs_msg], nil) {}
    end
  end

  context 'when exception' do
    it 'logs failed in' do
      expect(Shoryuken.logger).to receive(:info) do |&block|
        expect(block.call).to match(/started at/)
      end
      expect(Shoryuken.logger).to receive(:info) do |&block|
        expect(block.call).to match(/failed in/)
      end

      expect {
        subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) { raise 'Error' }
      }.to raise_error(RuntimeError, 'Error')
    end
  end

  context 'when reading the visibility timeout fails' do
    before do
      # a job long enough that the exceeded warning would be reached with a read timeout
      allow(subject).to receive(:elapsed).and_return(120_000)
    end

    it 'completes the job and warns about the lookup' do
      allow(sqs_queue).to receive(:visibility_timeout)
        .and_raise(Aws::SQS::Errors::ServiceError.new(nil, 'throttled'))

      infos = []
      warnings = []
      allow(Shoryuken.logger).to receive(:info) { |&block| infos << block.call }
      allow(Shoryuken.logger).to receive(:warn) { |&block| warnings << block.call }

      subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) {}

      expect(infos).to include(a_string_matching(/completed in/))
      expect(infos).not_to include(a_string_matching(/failed in/))
      expect(warnings).to eq(
        ['Could not read the visibility timeout of default: throttled (Aws::SQS::Errors::ServiceError)']
      )
    end

    it 'completes the job for a network error' do
      allow(sqs_queue).to receive(:visibility_timeout)
        .and_raise(Seahorse::Client::NetworkingError.new(StandardError.new('connection reset')))

      infos = []
      allow(Shoryuken.logger).to receive(:info) { |&block| infos << block.call }

      subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) {}

      expect(infos).to include(a_string_matching(/completed in/))
      expect(infos).not_to include(a_string_matching(/failed in/))
    end

    it 'fails the job for another error' do
      allow(sqs_queue).to receive(:visibility_timeout).and_raise(RuntimeError, 'boom')

      expect {
        subject.call(TestWorker.new, queue, sqs_msg, sqs_msg.body) {}
      }.to raise_error(RuntimeError, 'boom')
    end
  end
end
