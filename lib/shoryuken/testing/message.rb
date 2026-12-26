# frozen_string_literal: true

module Shoryuken
  module Testing
    # A message for {Testing.process}, built with {Testing.message}. Works as the {Shoryuken::Message} a worker gets from
    # SQS, and tells what the worker and the middleware did to it.
    class Message < Shoryuken::Message
      # Creates a message that no queue has delivered yet
      #
      # @param data [Aws::SQS::Types::Message] the SQS message data
      # @api private
      def initialize(data)
        self.data = data
      end

      # Sets the queue the message comes from
      #
      # @param queue [Shoryuken::Queue] the queue that delivers the message
      # @return [void]
      # @api private
      def receive_from(queue)
        self.client     = queue.client
        self.queue_url  = queue.url
        self.queue_name = queue.name
      end

      # Tells whether the message was deleted: by `auto_delete`, for a non-retryable exception or by the worker
      #
      # @return [Boolean] true if a delete request was made for the message
      def deleted?
        requests(:delete_message, :delete_message_batch).any?
      end

      # Returns the last visibility timeout set for the message, for example by `retry_intervals`
      #
      # @return [Integer, nil] the visibility timeout in seconds, or nil when nothing changed it
      def visibility_timeout
        requests(:change_message_visibility, :change_message_visibility_batch).last&.fetch(:visibility_timeout)
      end

      # The stubbed queues have no redrive policy, so a message never reaches its last receive
      #
      # @return [Boolean] always false
      def last_receive?
        false
      end

      private

      # Returns the parameters of the SQS requests made for this message
      #
      # @param operations [Array<Symbol>] the names of the SQS operations
      # @return [Array<Hash>] the request parameters, or the batch entries, in order
      def requests(*operations)
        return [] unless client

        client
          .api_requests
          .select { |request| operations.include?(request[:operation_name]) }
          .flat_map { |request| request[:params][:entries] || [request[:params]] }
          .select { |params| params[:receipt_handle] == receipt_handle }
      end
    end
  end
end
