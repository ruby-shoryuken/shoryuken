# frozen_string_literal: true

module Shoryuken
  # Represents an SQS queue and provides methods for sending and receiving messages.
  # Handles both standard and FIFO queues, automatically adding required FIFO attributes.
  class Queue
    include Util

    # SQS attribute name for FIFO queue identification
    FIFO_ATTR               = 'FifoQueue'

    # Default message group ID used for FIFO queues
    MESSAGE_GROUP_ID        = 'ShoryukenMessage'

    # SQS attribute name for visibility timeout
    VISIBILITY_TIMEOUT_ATTR = 'VisibilityTimeout'

    # SQS attribute name for the dead-letter queue redrive policy
    REDRIVE_POLICY_ATTR     = 'RedrivePolicy'

    # Maximum delay in seconds SQS accepts for a message
    MAX_DELAY_SECONDS       = 900

    # Maximum total size in bytes SQS accepts for the messages of one batch
    # @see https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/quotas-messages.html
    MAX_BATCH_BYTES         = 1024 * 1024

    private_constant :MAX_DELAY_SECONDS

    class << self
      # Converts a delay to the whole seconds SQS accepts, rounded up so a message never becomes visible early
      #
      # @param seconds [Float] the delay in seconds
      # @return [Integer] the delay in whole seconds, 0 for a negative delay
      # @raise [Errors::InvalidDelayError] if the delay exceeds MAX_DELAY_SECONDS
      def delay_seconds(seconds)
        delay = seconds.ceil
        raise Errors::InvalidDelayError, 'The maximum allowed delay is 15 minutes' if delay > MAX_DELAY_SECONDS

        [delay, 0].max
      end

      # Calculates the size SQS counts for a message: its body and its attribute names, types and values
      #
      # @param entry [Hash] the message or batch entry, with the body as a String
      # @return [Integer] the size in bytes
      def message_size(entry)
        size = entry[:message_body].to_s.bytesize

        (entry[:message_attributes] || {}).each do |name, value|
          size += name.to_s.bytesize + value[:data_type].to_s.bytesize
          size += (value[:string_value] || value[:binary_value]).to_s.bytesize
        end

        size
      end
    end

    # @return [String] the queue name
    attr_accessor :name

    # @return [Aws::SQS::Client] the SQS client
    attr_accessor :client

    # @return [String] the queue URL
    attr_accessor :url

    # Initializes a new Queue instance
    #
    # @param client [Aws::SQS::Client] the SQS client
    # @param name_or_url_or_arn [String, Symbol] the queue name, URL, or ARN
    # @raise [Errors::QueueNotSpecifiedError] if the name is nil
    def initialize(client, name_or_url_or_arn)
      self.client = client
      set_name_and_url(name_or_url_or_arn)
    end

    # Returns the visibility timeout for the queue
    #
    # @return [Integer] the visibility timeout in seconds
    def visibility_timeout
      # Always lookup for the latest visibility when cache is disabled
      # setting it to nil, forces re-lookup
      @_visibility_timeout = nil unless Shoryuken.cache_visibility_timeout?
      @_visibility_timeout ||= queue_attributes.attributes[VISIBILITY_TIMEOUT_ATTR].to_i
    end

    # Deletes messages from the queue in batch
    #
    # @param options [Hash] options for delete_message_batch
    # @option options [Array<Hash>] :entries entries to delete with id and receipt_handle
    # @return [Boolean] true if any messages failed to delete
    def delete_messages(options)
      failed_messages = client.delete_message_batch(
        options.merge(queue_url: url)
      ).failed || []

      # Log every failure (not just the first) and return a plain boolean.
      # The previous `any? { logger.error ... }` short-circuited after the first
      # failure - so the rest went unlogged - and only returned truthy because
      # Logger#error happens to return true.
      failed_messages.each do |failure|
        logger.error do
          "Could not delete #{failure.id}, code: '#{failure.code}', message: '#{failure.message}', " \
            "sender_fault: #{failure.sender_fault}"
        end
      end

      failed_messages.any?
    end

    # Sends a single message to the queue
    #
    # The options Hash is not modified.
    #
    # @param options [Hash, String] message options or message body string
    # @option options [String] :message_body the message body
    # @option options [Integer] :delay_seconds delay before message becomes visible
    # @option options [Hash] :message_attributes custom message attributes
    # @option options [String] :message_group_id FIFO queue message group ID
    # @option options [String] :message_deduplication_id FIFO queue deduplication ID
    # @return [Aws::SQS::Types::SendMessageResult] the send result
    def send_message(options)
      options = sanitize_message(options).merge(queue_url: url)

      Shoryuken.client_middleware.invoke(options) do
        client.send_message(options)
      end
    end

    # Returns the parameters {#send_message} will send for these options: the JSON-encoded body and the FIFO
    # attributes it generates, without modifying the options Hash
    #
    # The ActiveJob adapter uses this to leave the sent parameters on the job, its shipped
    # sqs_send_message_parameters contract, now that {#send_message} no longer writes them into the caller's Hash.
    #
    # @param options [Hash, String] message options or body string
    # @option options [String, Hash] :message_body the message body
    # @return [Hash] the parameters {#send_message} sends
    def send_message_parameters(options)
      sanitize_message(options)
    end

    # Sends multiple messages to the queue in batch
    #
    # The client middleware runs for each entry on its own, before the batch request. An entry whose middleware does not
    # yield is left out of the batch. The options Hash and its entries are not modified.
    #
    # @param options [Hash, Array] batch options or array of message bodies/hashes
    # @option options [Array<Hash>] :entries message entries to send
    # @return [Aws::SQS::Types::SendMessageBatchResult] the batch send result
    def send_messages(options)
      options = sanitize_messages(options)

      response = if Shoryuken.client_middleware.entries.empty?
                   client.send_message_batch(options.merge(queue_url: url))
                 else
                   send_messages_with_client_middleware(options)
                 end

      log_failed_sends(response)

      response
    end

    # Receives messages from the queue
    #
    # @param options [Hash] options for receive_message
    # @option options [Integer] :max_number_of_messages maximum messages to receive
    # @option options [Integer] :visibility_timeout visibility timeout for received messages
    # @option options [Integer] :wait_time_seconds long polling wait time
    # @option options [Array<String>] :attribute_names SQS attributes to retrieve
    # @option options [Array<String>] :message_attribute_names message attributes to retrieve
    # @return [Array<Shoryuken::Message>] the received messages
    def receive_messages(options)
      messages = client.receive_message(options.merge(queue_url: url)).messages || []
      messages.map { |m| Message.new(client, self, m) }
    end

    # Checks if the queue is a FIFO queue
    #
    # @return [Boolean] true if the queue is a FIFO queue
    def fifo?
      # Make sure the memoization work with boolean to avoid multiple calls to SQS
      # see https://github.com/ruby-shoryuken/shoryuken/pull/529
      return @_fifo if defined?(@_fifo)

      @_fifo = queue_attributes.attributes[FIFO_ATTR] == 'true'
      @_fifo
    end

    # Returns the number of receives after which SQS moves a message to the dead-letter queue
    #
    # The redrive policy is read once per queue instance and cached.
    #
    # @return [Integer, nil] the redrive policy maxReceiveCount, or nil when the queue has no redrive policy
    def max_receive_count
      return @_max_receive_count if defined?(@_max_receive_count)

      policy = queue_attributes.attributes[REDRIVE_POLICY_ATTR]

      @_max_receive_count = policy && JSON.parse(policy)['maxReceiveCount']&.to_i
    end

    private

    # Runs the client middleware for each entry, then sends the entries whose middleware yielded. Entries the middleware
    # grew over the SQS batch size limit are sent in more requests; when a later request raises, its entries are reported
    # as failed.
    #
    # @param options [Hash] the sanitized batch options
    # @option options [Array<Hash>] :entries the sanitized message entries
    # @return [Aws::SQS::Types::SendMessageBatchResult] the batch send result, empty when no middleware yielded
    def send_messages_with_client_middleware(options)
      entries = options[:entries].filter_map { |entry| invoke_client_middleware(entry) }

      responses = []

      batches_within_size(entries).each do |batch|
        responses << client.send_message_batch(options.merge(queue_url: url, entries: batch))
      rescue StandardError => e
        # Earlier requests were sent: report this one as failed instead of losing their results
        raise if responses.empty?

        responses << failed_send_result(batch, e)
      end

      return responses.first if responses.size == 1

      Aws::SQS::Types::SendMessageBatchResult.new(
        successful: responses.flat_map(&:successful),
        failed: responses.flat_map(&:failed)
      )
    end

    # Builds a batch result that reports every entry of a request as failed with the error the request raised
    #
    # @param batch [Array<Hash>] the entries of the request
    # @param error [StandardError] the error the request raised
    # @return [Aws::SQS::Types::SendMessageBatchResult] the result with all entries failed
    def failed_send_result(batch, error)
      failed = batch.map do |entry|
        Aws::SQS::Types::BatchResultErrorEntry.new(
          id: entry[:id],
          code: error.class.name,
          message: error.message,
          sender_fault: false
        )
      end

      Aws::SQS::Types::SendMessageBatchResult.new(successful: [], failed: failed)
    end

    # Runs the client middleware for one batch entry, on its own, with the entry and queue_url
    #
    # @param entry [Hash] the sanitized batch entry
    # @return [Hash, nil] the entry as the middleware left it, without queue_url, or nil when the middleware did not yield
    def invoke_client_middleware(entry)
      params = entry.merge(queue_url: url)
      sent = nil

      Shoryuken.client_middleware.invoke(params) do
        sent = params.except(:queue_url)
      end

      sent
    end

    # Splits batch entries into consecutive batches of at most MAX_BATCH_BYTES each
    #
    # @param entries [Array<Hash>] the batch entries
    # @return [Array<Array<Hash>>] the batches, none when there are no entries
    def batches_within_size(entries)
      batches = []
      batch_bytes = 0

      entries.each do |entry|
        bytes = self.class.message_size(entry)

        if batches.empty? || batch_bytes + bytes > MAX_BATCH_BYTES
          batches << []
          batch_bytes = 0
        end

        batches.last << entry
        batch_bytes += bytes
      end

      batches
    end

    # Logs any per-entry failures from a batch send. SQS reports these in response.failed (throttling, oversize/malformed
    # entries, or a same-batch duplicate message_deduplication_id) rather than raising, so without this they are silently
    # swallowed - notably by ShoryukenAdapter#enqueue_all, which reads only response.successful. Mirrors delete_messages.
    #
    # @param response [Aws::SQS::Types::SendMessageBatchResult] the batch result
    # @return [void]
    def log_failed_sends(response)
      return unless response.respond_to?(:failed)

      Array(response.failed).each do |failure|
        logger.error do
          "Could not send #{failure.id}, code: '#{failure.code}', message: '#{failure.message}', " \
            "sender_fault: #{failure.sender_fault}"
        end
      end
    end

    # Initializes the FIFO attribute by calling fifo?
    #
    # @return [Boolean] whether the queue is FIFO
    def initialize_fifo_attribute
      # calling fifo? will also initialize it
      fifo?
    end

    # Sets the queue name and URL from a queue name
    #
    # @param name [String] the queue name
    # @return [void]
    def set_by_name(name) # rubocop:disable Naming/AccessorMethodName
      self.name = name
      self.url  = client.get_queue_url(queue_name: name).queue_url
    end

    # Sets the queue name and URL from a queue URL
    #
    # @param url [String] the queue URL
    # @return [void]
    def set_by_url(url) # rubocop:disable Naming/AccessorMethodName
      self.name = url.split('/').last
      self.url  = url
    end

    # Converts an ARN to a queue URL
    #
    # @param arn_str [String] the ARN string
    # @return [String] the queue URL
    def arn_to_url(arn_str)
      *, region, account_id, resource = arn_str.split(':')

      required = [region, account_id, resource].map(&:to_s)
      valid = required.none?(&:empty?)

      unless valid
        raise Errors::InvalidArnError, "Invalid ARN: #{arn_str}. A valid ARN must include: region, account_id and resource."
      end

      endpoint = Aws::SQS::EndpointProvider.new.resolve_endpoint(Aws::SQS::EndpointParameters.new(region: region))

      "#{endpoint.url}/#{account_id}/#{resource}"
    end

    # Sets the queue name and URL from a name, URL, or ARN
    #
    # @param name_or_url_or_arn [String, Symbol] the queue identifier
    # @return [void]
    # @raise [Errors::QueueNotSpecifiedError] if the name is nil
    def set_name_and_url(name_or_url_or_arn) # rubocop:disable Naming/AccessorMethodName
      raise Errors::QueueNotSpecifiedError, 'No queue name given: pass a queue name, URL or ARN' if name_or_url_or_arn.nil?

      name_or_url_or_arn = name_or_url_or_arn.to_s if name_or_url_or_arn.is_a?(Symbol)

      if name_or_url_or_arn.include?('://')
        set_by_url(name_or_url_or_arn)

        # anticipate the fifo? checker for validating the queue URL
        initialize_fifo_attribute
        return
      end

      if name_or_url_or_arn.start_with?('arn:')
        url = arn_to_url(name_or_url_or_arn)
        set_by_url(url)

        # anticipate the fifo? checker for validating the queue URL
        initialize_fifo_attribute
        return
      end

      set_by_name(name_or_url_or_arn)
    rescue Aws::Errors::NoSuchEndpointError, Aws::SQS::Errors::NonExistentQueue, Aws::SQS::Errors::QueueDoesNotExist
      raise Errors::QueueNotFoundError, "The specified queue #{name_or_url_or_arn} does not exist."
    end

    # Returns the queue attributes from SQS
    #
    # @return [Aws::SQS::Types::GetQueueAttributesResult] the queue attributes
    def queue_attributes
      # Note: Retrieving all queue attributes as requesting `FifoQueue` on non-FIFO queue raises error.
      # See issue: https://github.com/aws/aws-sdk-ruby/issues/1350
      client.get_queue_attributes(queue_url: url, attribute_names: ['All'])
    end

    # Sanitizes a batch of messages, converting to proper format
    #
    # Works on copies when it writes: neither the options Hash nor its entries are modified.
    #
    # @param options [Hash, Array] batch options or array of messages
    # @option options [Array<Hash>] :entries message entries
    # @return [Hash] the sanitized options with entries key
    def sanitize_messages(options)
      if options.is_a?(Array)
        entries = options.map.with_index do |m, index|
          sanitize_message!({ id: index.to_s }.merge(m.is_a?(Hash) ? m : { message_body: m }))
        end

        { entries: entries }
      else
        options.merge(entries: options[:entries].map { |entry| sanitize_message(entry) })
      end
    end

    # Adds FIFO attributes to message options if needed
    #
    # @param options [Hash] the message options
    # @option options [String] :message_body the message body
    # @return [Hash] the options with FIFO attributes added
    def add_fifo_attributes!(options)
      return unless fifo?

      options[:message_group_id] ||= MESSAGE_GROUP_ID

      # Auto-generate a content-based dedup id unless disabled. With it on, two
      # sends of an identical body within SQS's 5-minute window are deduplicated
      # (the second is silently dropped); disable it to send such messages
      # distinctly (requires an explicit message_deduplication_id or the queue's
      # ContentBasedDeduplication attribute).
      if Shoryuken.fifo_message_deduplication?
        options[:message_deduplication_id] ||= Digest::SHA256.hexdigest(options[:message_body].to_s)
      end

      options
    end

    # Sanitizes a single message, converting body to JSON if needed
    #
    # Works on a copy when it writes: callers may reuse the Hash across sends, and writing the FIFO attributes or
    # the JSON-encoded body into theirs would make a later send reuse the first message's dedup id, so SQS drops
    # it as a duplicate. When nothing is written the caller's Hash is returned unchanged.
    #
    # @param options [Hash, String] message options or body string
    # @option options [String, Hash] :message_body the message body
    # @return [Hash] the sanitized message options
    def sanitize_message(options)
      return sanitize_message!({ message_body: options }) if options.is_a?(String)

      # A Hash body is always rewritten and a FIFO queue may add attributes; a standard queue with a String body
      # writes nothing, so that path can send the caller's own Hash.
      options = options.dup if options[:message_body].is_a?(Hash) || fifo?

      sanitize_message!(options)
    end

    # Sanitizes a message options Hash in place; only for Hashes the caller cannot see (built or copied here)
    #
    # @param options [Hash] the message options
    # @option options [String, Hash] :message_body the message body
    # @return [Hash] the same Hash, sanitized
    def sanitize_message!(options)
      body = options[:message_body]
      options[:message_body] = JSON.dump(body) if body.is_a?(Hash)

      add_fifo_attributes!(options)

      options
    end
  end
end
