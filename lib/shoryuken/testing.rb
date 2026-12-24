# frozen_string_literal: true

require 'securerandom'
require 'shoryuken'
require_relative 'testing/message'
require_relative 'testing/processor'

module Shoryuken
  # Helpers to test workers without SQS. Not loaded by `require 'shoryuken'`: require `shoryuken/testing` in the test
  # helper.
  #
  # {.process} runs a worker the way the server does: body parser, server middleware chain, `perform` and exception
  # handlers. {.enqueued} returns the messages a block sends, with their delay. While either runs, `Shoryuken::Client`
  # uses a stubbed SQS client that makes no request and needs no region or credentials, and
  # `Shoryuken.worker_executor` is {Worker::DefaultExecutor}, so sends follow the production rules for queues and delays.
  # Both are set back afterwards, also when the worker raises.
  #
  # A test process is not a Shoryuken server, so `Shoryuken.configure_server` blocks do not run in it. Add the server
  # middleware to test in a `Shoryuken.configure` block, which runs in every process, or in the worker's
  # `server_middleware`. A worker copies the global chain on first use and misses middleware added later.
  #
  # Not simulated: worker lookup by queue or by the `shoryuken_class` message attribute, redelivery, dead-letter queues
  # ({Message#last_receive?} is always false) and SQS clients the worker builds itself. Every queue has a visibility
  # timeout of 30 seconds, and a queue is FIFO when its name ends with `.fifo`.
  #
  # Both wait for the pending sends of each `ShoryukenConcurrentSendAdapter` set on a job class when the call ends, so do
  # not replace such an adapter during the call. Any other thread that sends messages must finish before the call returns:
  # a later send uses the configured SQS client.
  #
  # Parallel tests take turns: a call waits until the one of another test returns. Calls inside an {.enqueued} block, also
  # from a thread or fiber started in it, belong to that block. Do not wait in the block for a thread or fiber started
  # before it that calls the helpers.
  #
  # @example RSpec
  #   require 'shoryuken/testing'
  #
  #   RSpec.describe EmailWorker do
  #     it 'deletes the message' do
  #       message = Shoryuken::Testing.message({ 'to' => 'a@example.com' })
  #       Shoryuken::Testing.process(EmailWorker, message)
  #
  #       expect(message).to be_deleted
  #     end
  #
  #     it 'sends a reminder after 60 seconds' do
  #       jobs = Shoryuken::Testing.enqueued { EmailWorker.perform_in(60, 'reminder') }
  #
  #       expect(jobs).to contain_exactly(include(queue: 'emails', message_body: 'reminder', delay_seconds: 60))
  #     end
  #   end
  #
  # @example Minitest
  #   require 'shoryuken/testing'
  #
  #   class EmailWorkerTest < Minitest::Test
  #     def test_retries_after_the_second_interval
  #       message = Shoryuken::Testing.message('invalid', receive_count: 2)
  #       Shoryuken::Testing.process(EmailWorker, message)
  #
  #       refute_predicate message, :deleted?
  #       assert_equal 300, message.visibility_timeout
  #     end
  #   end
  module Testing
    extend Worker::DefaultQueue

    # Queue attributes the stubbed client returns, with the SQS default visibility timeout
    QUEUE_ATTRIBUTES = { Queue::VISIBILITY_TIMEOUT_ATTR => '30' }.freeze

    # Makes parallel tests take turns: the SQS client and the worker executor are global
    MUTEX = Mutex.new

    # Fiber storage key of the stubbed client. Threads and fibers inherit the storage, so a nested call finds the client
    # there, while a lock belongs to a single fiber
    STORAGE_KEY = :shoryuken_testing_client

    private_constant :QUEUE_ATTRIBUTES, :MUTEX, :STORAGE_KEY, :Processor

    class << self
      # Builds a message as a worker receives it from SQS. Build a new one for each {.process} call
      #
      # @param body [String, Hash] the message body, a Hash is converted to JSON as when it is sent
      # @param receive_count [Integer] how many times SQS has delivered the message, this delivery included
      # @param attributes [Hash{String => String}] more SQS system attributes, such as `MessageGroupId`
      # @param message_attributes [Hash{String => Hash}] custom message attributes, in the form `perform_async` takes
      # @return [Shoryuken::Testing::Message] the message
      # @example
      #   Shoryuken::Testing.message(
      #     { 'id' => 1 },
      #     receive_count: 3,
      #     message_attributes: { 'Priority' => { string_value: 'high', data_type: 'String' } }
      #   )
      def message(body, receive_count: 1, attributes: {}, message_attributes: {})
        Message.new(
          Aws::SQS::Types::Message.new(
            message_id: SecureRandom.uuid,
            receipt_handle: SecureRandom.uuid,
            body: body.is_a?(Hash) ? JSON.dump(body) : body,
            attributes: { 'ApproximateReceiveCount' => receive_count.to_s }.merge(attributes.transform_keys(&:to_s)),
            message_attributes: message_attributes.to_h do |name, value|
              [name.to_s, Aws::SQS::Types::MessageAttributeValue.new(**value)]
            end
          )
        )
      end

      # Runs a worker through its server middleware chain. A `batch: true` worker gets all messages in one `perform`
      # call, any other worker gets one call per message, in order, up to the first error
      #
      # @param worker_class [Class] the worker class to run
      # @param message [Shoryuken::Testing::Message] the message, from {.message}
      # @param more_messages [Array<Shoryuken::Testing::Message>] more messages of the same queue
      # @param queue [String, nil] the queue the messages come from, required for a worker with several queues
      # @return [void]
      # @raise [Errors::QueueNotSpecifiedError] if no queue is given and the worker has no queue or several queues
      # @raise [Exception] the error of the worker or a middleware when no middleware handles it, after
      #   `Shoryuken.exception_handlers` ran
      def process(worker_class, message, *more_messages, queue: nil)
        queue ||= default_queue(worker_class)
        messages = [message, *more_messages]

        with_stubbed_sqs do
          sqs_queue = Client.queues(queue)
          messages.each { |sqs_msg| sqs_msg.receive_from(sqs_queue) }

          if worker_class.get_shoryuken_options['batch']
            Processor.new(worker_class, queue, messages).process
          else
            messages.each { |sqs_msg| Processor.new(worker_class, queue, sqs_msg).process }
          end
        end

        nil
      end

      # Runs the block and returns the messages it sent, without running their workers. Includes messages that a worker
      # sends when the block calls {.process}
      #
      # @yield the code that sends messages
      # @return [Array<Hash>] the `send_message` parameters of each message, in order, after the client middleware ran:
      #   `:message_body` as a String, `:message_attributes`, `:delay_seconds` when a delay was given, and the `:queue`
      #   name instead of `:queue_url`
      # @example
      #   jobs = Shoryuken::Testing.enqueued { MyWorker.perform_in(300, { 'id' => 1 }) }
      #   jobs.first[:delay_seconds] # => 300
      def enqueued
        with_stubbed_sqs do |client|
          earlier_requests = client.api_requests.size
          yield
          wait_for_background_sends
          sent_messages(client.api_requests.drop(earlier_requests))
        end
      end

      private

      # Runs the block with the stubbed SQS client and the default worker executor. A nested call uses the client of
      # the outer one, so the outer {.enqueued} also sees the messages sent in it. Sends already pending finish first, with
      # the client they were made for
      #
      # @yieldparam client [Aws::SQS::Client] the stubbed client
      # @return [Object] the result of the block
      def with_stubbed_sqs
        wait_for_background_sends

        # A thread or fiber can outlive the call it was started in, and then holds a client no longer in use
        return yield(@client) if @client && Fiber[STORAGE_KEY].equal?(@client)

        MUTEX.synchronize do
          # Shoryuken.sqs_client would build a client here when none is set, which fails without a region
          previous_client = Shoryuken.shoryuken_options.instance_variable_get(:@sqs_client)
          previous_executor = Shoryuken.worker_executor

          begin
            @client = Fiber[STORAGE_KEY] = stubbed_client
            Client.sqs = @client
            Shoryuken.worker_executor = Worker::DefaultExecutor
            yield(@client)
          ensure
            begin
              wait_for_background_sends
            ensure
              @client = Fiber[STORAGE_KEY] = nil
              Client.sqs = previous_client
              Shoryuken.worker_executor = previous_executor
            end
          end
        end
      end

      # Waits for the Active Job messages that are being sent on other threads
      #
      # @return [void]
      def wait_for_background_sends
        ActiveJobRegistration.background_send_adapters.each(&:wait_for_pending_sends)
      end

      # Builds an SQS client that makes no request, where every queue exists and every send succeeds
      #
      # @return [Aws::SQS::Client] the client
      def stubbed_client
        Aws::SQS::Client.new(
          stub_responses: {
            get_queue_url: lambda do |context|
              { queue_url: "https://sqs.us-east-1.amazonaws.com/123456789012/#{context.params[:queue_name]}" }
            end,
            get_queue_attributes: lambda do |context|
              fifo = context.params[:queue_url].end_with?('.fifo')
              { attributes: fifo ? QUEUE_ATTRIBUTES.merge(Queue::FIFO_ATTR => 'true') : QUEUE_ATTRIBUTES }
            end,
            send_message_batch: lambda do |context|
              successful = context.params[:entries].map do |entry|
                { id: entry[:id], message_id: SecureRandom.uuid, md5_of_message_body: '' }
              end
              { successful: successful, failed: [] }
            end
          }
        )
      end

      # Extracts the sent messages from the requests of the stubbed client
      #
      # @param requests [Array<Hash>] the requests, as `Aws::SQS::Client#api_requests` returns them
      # @return [Array<Hash>] the parameters of each message, with the queue name
      def sent_messages(requests)
        requests.flat_map do |request|
          params = request[:params]

          messages = case request[:operation_name]
                     when :send_message then [params.except(:queue_url)]
                     when :send_message_batch then params[:entries].map { |entry| entry.except(:id) }
                     else []
                     end

          messages.map { |sent| { queue: params[:queue_url].split('/').last, **sent } }
        end
      end
    end
  end
end
