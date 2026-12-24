# frozen_string_literal: true

module Shoryuken
  module Testing
    # Processes messages with a given worker class, instead of the one registered for the queue
    #
    # @api private
    class Processor < Shoryuken::Processor
      # Initializes a new Processor
      #
      # @param worker_class [Class] the worker class to run
      # @param queue [String] the queue name
      # @param sqs_msg [Shoryuken::Testing::Message, Array<Shoryuken::Testing::Message>] the message or batch
      def initialize(worker_class, queue, sqs_msg)
        super(queue, sqs_msg.is_a?(Array) ? patch_batch!(sqs_msg) : sqs_msg)
        @worker_class = worker_class
      end

      private

      # Builds the worker instance on first use, so an error from its constructor reaches the exception handlers
      #
      # @return [Object] the worker instance
      def worker
        @_worker ||= @worker_class.new
      end
    end
  end
end
