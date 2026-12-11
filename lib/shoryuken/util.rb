# frozen_string_literal: true

module Shoryuken
  # Utility methods shared across Shoryuken classes.
  # Provides logging, event firing, and helper methods.
  module Util
    # Returns the Shoryuken logger
    #
    # @return [Logger] the configured logger
    def logger
      Shoryuken.logger
    end

    # Fires a lifecycle event to all registered handlers
    #
    # @param event [Symbol] the event name to fire
    # @param reverse [Boolean] whether to call handlers in reverse order
    # @param event_options [Hash] options to pass to event handlers
    # @return [void]
    def fire_event(event, reverse = false, event_options = {}) # rubocop:disable Style/OptionalBooleanParameter
      logger.debug { "Firing '#{event}' lifecycle event" }
      arr = Shoryuken.options[:lifecycle_events][event]
      # reverse (not reverse!) so the stored handler array keeps its original
      # order: events fired more than once with reverse: true (e.g. :shutdown
      # via stop! while stop is still running) must not alternate their handler order.
      arr = arr.reverse if reverse
      arr.each do |block|
        block.call(event_options)
      rescue => e
        logger.warn(event: event)
        logger.warn "#{e.class.name}: #{e.message}"
      end
    end

    # Calculates elapsed time in milliseconds
    #
    # @param started_at [Time] the start time
    # @return [Float] elapsed time in milliseconds
    def elapsed(started_at)
      # elapsed in ms
      (Time.now - started_at) * 1000
    end

    # Converts a queue array to a hash of queue names and weights
    #
    # @param queues [Array<String>] array of queue names with possible duplicates
    # @return [Array<Array>] array of [queue_name, weight] pairs
    def unparse_queues(queues)
      queues.each_with_object({}) do |name, queue_and_weights|
        queue_and_weights[name] = queue_and_weights[name].to_i + 1
      end.to_a
    end

    # Returns a display name for the worker processing a message
    #
    # @param worker_class [Class] the worker class
    # @param sqs_msg [Aws::SQS::Types::Message, Array] the message or batch
    # @param body [Object, nil] the parsed message body
    # @return [String] the worker display name
    def worker_name(worker_class, sqs_msg, body = nil)
      if Shoryuken.active_job? \
          && !sqs_msg.is_a?(Array) \
          && sqs_msg.message_attributes \
          && sqs_msg.message_attributes['shoryuken_class'] \
          && sqs_msg.message_attributes['shoryuken_class'][:string_value] \
          == 'Shoryuken::ActiveJob::JobWrapper' \
          && body

        "ActiveJob/#{body['job_class']}"
      else
        worker_class.to_s
      end
    end

    private

    # Returns the visibility timeout that applies to a message of the queue: the receive-time visibility_timeout
    # when it is set, else the queue's VisibilityTimeout attribute. Reads the receive options directly: this runs
    # once per message, so it must not copy the options or scan the groups when nothing can apply.
    #
    # @param queue [String] the queue name
    # @return [Integer] the visibility timeout in seconds
    def message_visibility_timeout(queue)
      opts = Shoryuken.sqs_client_receive_message_opts
      options = opts[queue]
      # Scanning the groups per message only pays off when some receive option can carry a visibility_timeout
      if options.nil? && !opts.empty? && opts.any? { |_name, o| o && o[:visibility_timeout] }
        options = opts[queue_group(queue)]
      end

      (options && options[:visibility_timeout]) || Shoryuken::Client.queues(queue).visibility_timeout
    end

    # Finds the group a queue belongs to, whose receive options apply when the queue has none of its own
    #
    # @param queue [String] the queue name
    # @return [String, nil] the name of the group the queue belongs to
    def queue_group(queue)
      Shoryuken.groups.find { |_group, options| options[:queues].include?(queue) }&.first
    end
  end
end
