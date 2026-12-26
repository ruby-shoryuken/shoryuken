# frozen_string_literal: true

require 'active_job'
require 'active_job/extensions'
require 'active_job/queue_adapters/shoryuken_concurrent_send_adapter'
require 'shoryuken/testing'

class BackgroundSendJob < ActiveJob::Base
  self.queue_adapter = ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.new
  queue_as :background

  def perform; end
end

RSpec.describe Shoryuken::Testing do
  let(:calls) { [] }
  let(:message) { described_class.message('body') }
  let(:sqs_client) do
    Aws::SQS::Client.new(
      stub_responses: { get_queue_url: { queue_url: 'https://sqs.us-east-1.amazonaws.com/123456789012/emails' } }
    )
  end

  # A new class per example: a worker keeps the middleware chain of its first use
  def define_worker(name = 'TestedWorker', **options, &perform)
    perform ||= proc { |_sqs_msg, _body| }

    stub_const(
      name,
      Class.new do
        include Shoryuken::Worker

        shoryuken_options({ queue: 'emails' }.merge(options))

        define_method(:perform, &perform)
      end
    )
  end

  def middleware(name, halt: false)
    recorder = calls

    stub_const(
      name,
      Class.new do
        define_method(:call) do |_worker, queue, _sqs_msg, body, &block|
          recorder << [name, queue, body]
          block.call unless halt
        end
      end
    )
  end

  # Holds each background send until the caller had the time to go on without it
  def slow_down_sends
    stub_const(
      'SlowMiddleware',
      Class.new do
        def call(_options)
          sleep 0.05
          yield
        end
      end
    )
    Shoryuken.configure { |config| config.client_middleware { |chain| chain.add(SlowMiddleware) } }
  end

  def configured_sends
    sqs_client.api_requests.count { |request| request[:operation_name] == :send_message }
  end

  before { Shoryuken.sqs_client = sqs_client }

  after do
    Shoryuken.configure do |config|
      config.server_middleware.remove(GlobalMiddleware) if defined?(GlobalMiddleware)
      config.client_middleware.clear
    end
  end

  describe '.message' do
    it 'keeps a String body' do
      expect(message.body).to eq('body')
    end

    it 'converts a Hash body to JSON' do
      expect(described_class.message({ 'id' => 1 }).body).to eq('{"id":1}')
    end

    it 'sets the receive count next to the given attributes' do
      message = described_class.message('body', receive_count: 3, attributes: { MessageGroupId: 'g' })

      expect(message.attributes).to eq('ApproximateReceiveCount' => '3', 'MessageGroupId' => 'g')
    end

    it 'is a first delivery by default' do
      expect(message.attributes).to eq('ApproximateReceiveCount' => '1')
    end

    it 'gives message attributes the form of a received message' do
      message = described_class.message(
        'body',
        message_attributes: { Priority: { string_value: 'high', data_type: 'String' } }
      )

      expect(message.message_attributes['Priority'].string_value).to eq('high')
      expect(message.message_attributes['Priority'][:data_type]).to eq('String')
    end

    it 'gives each message its own ids' do
      other = described_class.message('body')

      expect(message.message_id).not_to eq(other.message_id)
      expect(message.receipt_handle).not_to eq(other.receipt_handle)
    end

    it 'is not deleted and has no changed visibility before it is processed' do
      expect(message).not_to be_deleted
      expect(message.visibility_timeout).to be_nil
      expect(message).not_to be_last_receive
    end
  end

  describe '.process' do
    it 'runs the global and the worker middleware around perform with the parsed body' do
      recorder = calls
      global = middleware('GlobalMiddleware')
      own = middleware('OwnMiddleware')
      Shoryuken.configure { |config| config.server_middleware { |chain| chain.add(global) } }
      worker = define_worker(body_parser: :json) { |sqs_msg, body| recorder << [:perform, sqs_msg.queue_name, body] }
      worker.server_middleware { |chain| chain.add(own) }

      described_class.process(worker, described_class.message({ 'id' => 1 }))

      expect(calls).to eq(
        [
          ['GlobalMiddleware', 'emails', { 'id' => 1 }],
          ['OwnMiddleware', 'emails', { 'id' => 1 }],
          [:perform, 'emails', { 'id' => 1 }]
        ]
      )
    end

    it 'does not run middleware added with configure_server, as the test process is not a server' do
      global = middleware('GlobalMiddleware')
      Shoryuken.configure_server { |config| config.server_middleware { |chain| chain.add(global) } }

      described_class.process(define_worker, message)

      expect(calls).to be_empty
    end

    it 'does not perform when a middleware does not yield' do
      recorder = calls
      halting = middleware('HaltingMiddleware', halt: true)
      worker = define_worker(auto_delete: true) { |_sqs_msg, _body| recorder << :perform }
      worker.server_middleware { |chain| chain.add(halting) }

      described_class.process(worker, message)

      expect(calls).to eq([%w[HaltingMiddleware emails body]])
    end

    it 'runs the given worker when another one is registered for the queue' do
      recorder = calls
      worker = define_worker { |_sqs_msg, _body| recorder << :given }
      define_worker('OtherWorker') { |_sqs_msg, _body| recorder << :other }

      described_class.process(worker, message)

      expect(calls).to eq([:given])
    end

    it 'deletes the message of an auto_delete worker only' do
      kept = described_class.message('body')

      described_class.process(define_worker(auto_delete: true), message)
      described_class.process(define_worker, kept)

      expect(message).to be_deleted
      expect(kept).not_to be_deleted
    end

    it 'records what the worker does to the message itself' do
      worker = define_worker do |sqs_msg, _body|
        sqs_msg.visibility_timeout = 5
        sqs_msg.change_visibility(visibility_timeout: 10)
        sqs_msg.delete
      end

      described_class.process(worker, message)

      expect(message).to be_deleted
      expect(message.visibility_timeout).to eq(10)
    end

    it 'records a visibility change the worker makes for one message of a batch' do
      messages = [described_class.message('first'), described_class.message('second')]
      worker = define_worker(batch: true) do |sqs_msgs, _bodies|
        Shoryuken::Client.sqs.change_message_visibility_batch(
          queue_url: sqs_msgs.last.queue_url,
          entries: [{ id: '0', receipt_handle: sqs_msgs.last.receipt_handle, visibility_timeout: 15 }]
        )
      end

      described_class.process(worker, *messages)

      expect(messages.map(&:visibility_timeout)).to eq([nil, 15])
    end

    it 'sets the visibility timeout from the retry interval of the receive count' do
      worker = define_worker(retry_intervals: [60, 300]) { |_sqs_msg, _body| raise 'failed' }
      message = described_class.message('body', receive_count: 2)

      described_class.process(worker, message)

      expect(message).not_to be_deleted
      expect(message.visibility_timeout).to eq(300)
    end

    it 'deletes the message on a non-retryable exception' do
      worker = define_worker(non_retryable_exceptions: [ArgumentError]) { |_sqs_msg, _body| raise ArgumentError }

      described_class.process(worker, message)

      expect(message).to be_deleted
    end

    it 'raises an unhandled error after the exception handlers ran and keeps the message' do
      handled = []
      Shoryuken.exception_handlers = [->(error, queue, sqs_msg) { handled << [error.message, queue, sqs_msg] }]
      worker = define_worker(auto_delete: true) { |_sqs_msg, _body| raise 'failed' }

      expect { described_class.process(worker, message) }.to raise_error(RuntimeError, 'failed')

      expect(handled).to eq([['failed', 'emails', message]])
      expect(message).not_to be_deleted
    end

    it 'gives the middleware the worker instance that performs' do
      recorder = calls
      stub_const(
        'InstanceMiddleware',
        Class.new do
          define_method(:call) do |worker, _queue, _sqs_msg, _body, &block|
            recorder << worker
            block.call
          end
        end
      )
      worker = define_worker { |_sqs_msg, _body| recorder << self }
      worker.server_middleware { |chain| chain.add(InstanceMiddleware) }

      described_class.process(worker, message)

      expect(calls.size).to eq(2)
      expect(calls.first).to be(calls.last)
    end

    it 'passes an error from the worker constructor to the exception handlers' do
      handled = []
      Shoryuken.exception_handlers = [->(error, _queue, _sqs_msg) { handled << error.message }]
      worker = define_worker
      allow(worker).to receive(:new).and_raise('no worker')

      expect { described_class.process(worker, message) }.to raise_error('no worker')
      expect(handled).to eq(['no worker'])
    end

    it 'gives a batch worker all messages in one call' do
      recorder = calls
      messages = [described_class.message({ 'id' => 1 }), described_class.message({ 'id' => 2 })]
      worker = define_worker(batch: true, auto_delete: true, body_parser: :json) do |sqs_msgs, bodies|
        recorder << [sqs_msgs, bodies]
      end

      described_class.process(worker, *messages)

      expect(calls).to eq([[messages, [{ 'id' => 1 }, { 'id' => 2 }]]])
      expect(messages.count(&:deleted?)).to eq(2)
    end

    it 'gives a batch worker an array for a single message' do
      recorder = calls
      worker = define_worker(batch: true) { |sqs_msgs, bodies| recorder << [sqs_msgs, bodies] }

      described_class.process(worker, message)

      expect(calls).to eq([[[message], ['body']]])
    end

    it 'gives any other worker one call per message, up to the first error' do
      recorder = calls
      messages = %w[first second third].map { |body| described_class.message(body) }
      worker = define_worker(auto_delete: true) do |_sqs_msg, body|
        recorder << body
        raise 'failed' if body == 'second'
      end

      expect { described_class.process(worker, *messages) }.to raise_error('failed')

      expect(calls).to eq(%w[first second])
      expect(messages.map(&:deleted?)).to eq([true, false, false])
    end

    it 'needs the queue of a worker with several queues' do
      recorder = calls
      worker = define_worker(queue: %w[high low]) { |sqs_msg, _body| recorder << sqs_msg.queue_name }

      expect { described_class.process(worker, message) }.to raise_error(Shoryuken::Errors::QueueNotSpecifiedError)
      described_class.process(worker, message, queue: 'low')

      expect(calls).to eq(['low'])
    end

    it 'takes a queue URL and a queue ARN' do
      recorder = calls
      url = 'https://sqs.eu-west-1.amazonaws.com/123456789012/by-url'
      worker = define_worker { |sqs_msg, _body| recorder << [sqs_msg.queue_name, sqs_msg.queue_url] }

      described_class.process(worker, message, queue: url)
      described_class.process(worker, message, queue: 'arn:aws:sqs:eu-west-1:123456789012:by-arn')

      expect(calls).to eq([['by-url', url], ['by-arn', 'https://sqs.eu-west-1.amazonaws.com/123456789012/by-arn']])
    end

    it 'gives queues a visibility timeout, FIFO by name and no redrive policy' do
      recorder = calls
      worker = define_worker do |sqs_msg, _body|
        queue = Shoryuken::Client.queues(sqs_msg.queue_name)
        recorder << [queue.visibility_timeout, queue.fifo?, sqs_msg.last_receive?]
      end

      described_class.process(worker, message)
      described_class.process(worker, message, queue: 'emails.fifo')

      expect(calls).to eq([[30, false, false], [30, true, false]])
    end

    it 'makes no request with the configured client and sets it and the executor back' do
      Shoryuken.worker_executor = Shoryuken::Worker::InlineExecutor

      described_class.process(define_worker(auto_delete: true), message)

      expect(sqs_client.api_requests).to be_empty
      expect(Shoryuken.sqs_client).to be(sqs_client)
      expect(Shoryuken.worker_executor).to be(Shoryuken::Worker::InlineExecutor)
    end

    it 'does not use a queue cached with another client' do
      sqs_client.stub_responses(:get_queue_attributes, attributes: { 'RedrivePolicy' => '{"maxReceiveCount":3}' })
      message = described_class.message('body', receive_count: 3)
      worker = define_worker(auto_delete: true)
      Shoryuken::Client.queues('emails')
      earlier_requests = sqs_client.api_requests.size

      described_class.process(worker, message)

      expect(message).to be_deleted
      expect(message).not_to be_last_receive
      expect(sqs_client.api_requests.size).to eq(earlier_requests)

      worker.perform_async('after')

      expect(configured_sends).to eq(1)
    end

    it 'waits for the background sends of the worker, also when it raises' do
      slow_down_sends
      worker = define_worker do |_sqs_msg, _body|
        BackgroundSendJob.perform_later
        raise 'failed'
      end

      expect { described_class.process(worker, message) }.to raise_error('failed')
      BackgroundSendJob.queue_adapter.wait_for_pending_sends(5)

      expect(configured_sends).to eq(0)
    end

    it 'sets the client back when waiting for the background sends fails' do
      allow(Shoryuken::ActiveJobRegistration)
        .to receive(:background_send_adapters).and_invoke(-> { [] }, -> { raise 'wait' })

      expect { described_class.process(define_worker, message) }.to raise_error('wait')

      expect(Shoryuken.sqs_client).to be(sqs_client)
    end

    it 'sets the client and the executor back when the worker raises' do
      Shoryuken.worker_executor = Shoryuken::Worker::InlineExecutor
      worker = define_worker { |_sqs_msg, _body| raise 'failed' }

      expect { described_class.process(worker, message) }.to raise_error('failed')

      expect(Shoryuken.sqs_client).to be(sqs_client)
      expect(Shoryuken.worker_executor).to be(Shoryuken::Worker::InlineExecutor)
    end

    it 'does not build the default client, which needs a region' do
      Shoryuken.sqs_client = nil
      allow(Aws::SQS::Client).to receive(:new).and_call_original

      described_class.process(define_worker, message)

      expect(Aws::SQS::Client).to have_received(:new).once
    end
  end

  describe '.enqueued' do
    it 'returns the sent messages in order without running the workers' do
      recorder = calls
      worker = define_worker { |_sqs_msg, _body| recorder << :perform }

      jobs = described_class.enqueued do
        worker.perform_async({ 'id' => 1 })
        worker.perform_in(300, 'later', queue: 'reminders')
      end

      shoryuken_class = { string_value: 'TestedWorker', data_type: 'String' }
      expect(jobs).to eq(
        [
          { queue: 'emails', message_body: '{"id":1}', message_attributes: { 'shoryuken_class' => shoryuken_class } },
          {
            queue: 'reminders', message_body: 'later', delay_seconds: 300,
            message_attributes: { 'shoryuken_class' => shoryuken_class }
          }
        ]
      )
      expect(calls).to be_empty
    end

    it 'records the delay when the configured executor ignores it' do
      Shoryuken.worker_executor = Shoryuken::Worker::InlineExecutor
      worker = define_worker

      jobs = described_class.enqueued { worker.perform_in(60, 'later') }

      expect(jobs).to contain_exactly(include(delay_seconds: 60))
      expect(Shoryuken.worker_executor).to be(Shoryuken::Worker::InlineExecutor)
    end

    it 'follows the production rules for delays' do
      worker = define_worker

      jobs = described_class.enqueued do
        worker.perform_at(Time.now + 120, 'at')
        worker.perform_at(Time.now - 120, 'past')
      end

      expect(jobs).to match([include(delay_seconds: 120), include(delay_seconds: 0)])
      expect { described_class.enqueued { worker.perform_in(901, 'body') } }
        .to raise_error(Shoryuken::Errors::InvalidDelayError)
      expect { described_class.enqueued { worker.perform_in(60, 'body', queue: 'emails.fifo') } }
        .to raise_error(Shoryuken::Errors::FifoDelayNotSupportedError)
      expect(Shoryuken.sqs_client).to be(sqs_client)
    end

    it 'includes batch sends and reports them as successful' do
      response = nil

      jobs = described_class.enqueued do
        response = Shoryuken::Client.queues('emails').send_messages(%w[first second])
        Shoryuken::Client.queues('emails').visibility_timeout
      end

      expect(jobs).to eq([{ queue: 'emails', message_body: 'first' }, { queue: 'emails', message_body: 'second' }])
      expect(response.successful.map(&:id)).to eq(%w[0 1])
      expect(response.failed).to be_empty
    end

    it 'returns the messages as the client middleware left them' do
      stub_const(
        'TaggingMiddleware',
        Class.new do
          def call(options)
            options[:message_body] += ' tagged'
            yield
          end
        end
      )
      Shoryuken.configure_client { |config| config.client_middleware { |chain| chain.add(TaggingMiddleware) } }

      jobs = described_class.enqueued { define_worker.perform_async('body') }

      expect(jobs).to contain_exactly(include(message_body: 'body tagged'))
    end

    it 'includes the messages a processed worker sends, a nested call only its own' do
      worker = define_worker(auto_delete: true) { |_sqs_msg, _body| self.class.perform_in(60, 'from the worker') }
      inner = nil

      outer = described_class.enqueued do
        worker.perform_async('before')
        inner = described_class.enqueued { described_class.process(worker, message) }
        worker.perform_async('after')
      end

      expect(inner).to contain_exactly(include(message_body: 'from the worker', delay_seconds: 60))
      expect(outer.map { |job| job[:message_body] }).to eq(['before', 'from the worker', 'after'])
      expect(message).to be_deleted
      expect(Shoryuken.sqs_client).to be(sqs_client)
    end

    it 'includes background sends of the block, not those started before it' do
      slow_down_sends
      BackgroundSendJob.perform_later

      jobs = described_class.enqueued { BackgroundSendJob.set(wait: 60).perform_later }

      expect(jobs).to contain_exactly(include(queue: 'background', delay_seconds: 60))
      expect(configured_sends).to eq(1)
    end

    it 'includes the messages of nested calls from another fiber or thread' do
      worker = define_worker { |_sqs_msg, body| self.class.perform_async("sent by #{body}") }
      run = ->(name) { described_class.process(worker, described_class.message(name)) }

      jobs = described_class.enqueued do
        Fiber.new { run.call('fiber') }.resume
        Enumerator.new { |yielder| yielder << run.call('enumerator') }.next
        thread = Thread.new { run.call('thread') }
        thread.join(5) || thread.kill
      end

      expect(jobs.map { |job| job[:message_body] }).to eq(['sent by fiber', 'sent by enumerator', 'sent by thread'])
    end

    it 'does not count a thread started in an earlier call as part of the current one' do
      worker = define_worker
      release = Thread::Queue.new
      thread = nil
      described_class.enqueued do
        thread = Thread.new do
          release.pop(timeout: 5)
          described_class.enqueued { worker.perform_async('late') }
        end
      end

      jobs = described_class.enqueued do
        release << true
        # Time to send, if the thread did not wait for this call
        thread.join(0.3)
        worker.perform_async('current')
      end

      expect(jobs).to contain_exactly(include(message_body: 'current'))
      expect(thread.value).to contain_exactly(include(message_body: 'late'))
      expect(sqs_client.api_requests).to be_empty
    end

    it 'keeps the messages of parallel tests apart' do
      worker = define_worker
      entered = Thread::Queue.new
      release = Thread::Queue.new

      first = Thread.new do
        described_class.enqueued do
          entered << true
          release.pop(timeout: 5)
          worker.perform_async('first')
          calls << :first
        end
      end
      entered.pop(timeout: 5)
      second = Thread.new do
        described_class.enqueued do
          worker.perform_async('second')
          calls << :second
        end
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      Thread.pass until second.stop? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      release << true

      expect(first.value).to contain_exactly(include(message_body: 'first'))
      expect(second.value).to contain_exactly(include(message_body: 'second'))
      expect(calls).to eq(%i[first second])
      expect(Shoryuken.sqs_client).to be(sqs_client)
    end
  end
end
