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

    # Maps legacy lifecycle events to new instrumentation event names
    LEGACY_EVENT_MAP = {
      startup: 'app.started',
      quiet: 'app.quiet',
      shutdown: 'app.stopping',
      stopped: 'app.stopped'
    }.freeze

    # Fires a lifecycle event to all registered handlers.
    # Also publishes to the instrumentation monitor for subscribers.
    #
    # @param event [Symbol] the event name to fire
    # @param reverse [Boolean] whether to call handlers in reverse order
    # @param event_options [Hash] options to pass to event handlers
    # @return [void]
    def fire_event(event, reverse = false, event_options = {}) # rubocop:disable Style/OptionalBooleanParameter
      logger.debug { "Firing '#{event}' lifecycle event" }

      # Publish to the new instrumentation system
      new_event_name = LEGACY_EVENT_MAP[event] || "legacy.#{event}"
      Shoryuken.monitor.publish(new_event_name, event_options.merge(legacy_event: event))

      # Maintain backward compatibility with existing callback system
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
      if worker_class.name == 'Shoryuken::ActiveJob::JobWrapper' && !sqs_msg.is_a?(Array) && body.is_a?(Hash)
        "ActiveJob/#{body['job_class']}"
      else
        worker_class.to_s
      end
    end

    private

    # Returns the visibility timeout that applies to a message of the queue: the receive-time visibility_timeout
    # when it is set, else the queue's VisibilityTimeout attribute, or nil when SQS does not return it.
    #
    # @param queue [String] the queue name
    # @return [Integer, nil] the visibility timeout in seconds
    def message_visibility_timeout(queue)
      opts = Shoryuken.sqs_client_receive_message_opts
      # resolving the queue's group only pays off when some receive option can carry a visibility_timeout
      group = Shoryuken.queue_group(queue) if opts.any? { |_name, o| o && o[:visibility_timeout] }
      options = Shoryuken.receive_message_opts_raw(queue, group)
      (options && options[:visibility_timeout]) || Shoryuken::Client.queues(queue).visibility_timeout
    rescue Aws::SQS::Errors::ServiceError, Seahorse::Client::NetworkingError => e
      # the value only feeds a warning and the visibility auto extension, so a failed SQS request must not fail the job
      logger.warn { "Could not read the visibility timeout of #{queue}: #{e.message} (#{e.class})" }
      nil
    end
  end
end
