# frozen_string_literal: true

module Shoryuken
  # Fetches messages from SQS queues.
  # Handles message retrieval with automatic retry on connectivity errors.
  class Fetcher
    include Util

    # Maximum number of messages that can be fetched in a single SQS request
    FETCH_LIMIT = 10

    # Initializes a new Fetcher for a processing group
    #
    # @param group [String] the processing group name
    def initialize(group)
      @group = group
    end

    # Fetches messages from a queue with automatic retry
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @param limit [Integer] the maximum number of messages to fetch
    # @return [Array<Aws::SQS::Types::Message>] the fetched messages
    def fetch(queue, limit)
      fetch_with_auto_retry(3) do
        started_at = Time.now

        Shoryuken.monitor.publish('fetcher.started', queue: queue.name, limit: limit)

        sqs_msgs = Array(receive_messages(queue, limit))

        Shoryuken.monitor.publish(
          'fetcher.completed',
          queue: queue.name,
          message_count: sqs_msgs.size,
          duration_ms: elapsed(started_at)
        )

        sqs_msgs
      end
    end

    # Returns how many messages one receive from a queue can return
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @param limit [Integer] the maximum number of messages wanted
    # @return [Integer] the maximum number of messages one receive can return
    def receive_limit(queue, limit)
      options = receive_options(queue).merge(queue.options)

      max_number_of_messages(Shoryuken::Client.queues(queue.name), limit, options)
    end

    private

    # Fetches with automatic retry on errors
    #
    # @param max_attempts [Integer] maximum number of retry attempts
    # @yield the fetch operation to retry
    # @return [Object] the result of the block
    def fetch_with_auto_retry(max_attempts)
      attempts = 0

      begin
        yield
      rescue => e
        # Retry transient fetch failures. The rescue is intentionally broad: the
        # AWS SDK already retries throttling/5xx/networking errors internally, so
        # whatever surfaces here is uncommon - give it a few bounded attempts
        # before giving up (which stops the manager so a supervisor can react).
        raise if attempts >= max_attempts

        attempts += 1

        Shoryuken.monitor.publish(
          'fetcher.retry',
          attempt: attempts,
          max_attempts: max_attempts,
          error_message: e.message,
          error_class: e.class.name
        )

        sleep(backoff_interval(attempts))

        retry
      end
    end

    # Backoff interval, in seconds, before the next fetch retry. Grows linearly with the attempt number and is
    # naturally bounded because attempts never exceeds max_attempts.
    #
    # @param attempts [Integer] the current (1-based) attempt number
    # @return [Integer] seconds to sleep before retrying
    def backoff_interval(attempts)
      attempts
    end

    # Receives messages from an SQS queue
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @param limit [Integer] the maximum number of messages to receive
    # @return [Array<Aws::SQS::Types::Message>, nil] the received messages
    def receive_messages(queue, limit)
      options = receive_options(queue)

      shoryuken_queue = Shoryuken::Client.queues(queue.name)

      options[:message_attribute_names] = %w[All]
      options[:attribute_names]         = %w[All]

      # Merge per-queue options BEFORE computing the cap so the FIFO
      # one-at-a-time guard (and FETCH_LIMIT) always win. Computing the cap last
      # means a queue option of max_number_of_messages can only lower the count,
      # never raise a non-batch FIFO queue above 1 - which would let SQS return
      # several messages from the same group and break ordering.
      options.merge!(queue.options)

      options[:max_number_of_messages] = max_number_of_messages(shoryuken_queue, limit, options)

      shoryuken_queue.receive_messages(options)
    end

    # Determines the maximum number of messages to fetch
    #
    # @param shoryuken_queue [Shoryuken::Queue] the queue instance
    # @param limit [Integer] the requested limit
    # @param options [Hash] receive options that may contain max_number_of_messages
    # @option options [Integer] :max_number_of_messages optional override for max messages
    # @return [Integer] the maximum number of messages to fetch
    def max_number_of_messages(shoryuken_queue, limit, options)
      # For FIFO queues we want to make sure we process one message per group at a time
      # if we set max_number_of_messages greater than 1,
      # SQS may return more than one message for the same message group
      # since Shoryuken uses threads, it will try to process more than one message at once
      # > The message group ID is the tag that specifies that a message belongs to a specific message group.
      # > Messages that belong to the same message group are always processed one by one,
      # > in a strict order relative to the message group
      # > (however, messages that belong to different message groups might be processed out of order).
      # > https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/using-messagegroupid-property.html
      limit = 1 if shoryuken_queue.fifo? && !batched_queue?(shoryuken_queue)

      [limit, FETCH_LIMIT, options[:max_number_of_messages]].compact.min
    end

    # Returns the receive options for a queue
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @return [Hash] the receive options hash
    def receive_options(queue)
      Shoryuken.receive_message_opts_for(queue.name, @group)
    end

    # Checks if a queue uses batch message processing
    #
    # @param queue [Shoryuken::Queue] the queue to check
    # @return [Boolean] true if the queue is configured for batch processing
    def batched_queue?(queue)
      Shoryuken.worker_registry.batch_receive_messages?(queue.name)
    end
  end
end
