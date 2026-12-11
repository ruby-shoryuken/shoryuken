# frozen_string_literal: true

module Shoryuken
  module Middleware
    module Server
      # Middleware that logs timing information for message processing. Records start time, completion time, and warns if
      # processing exceeds the visibility timeout that applies to the message.
      class Timing
        include Util

        # Processes a message while logging timing information
        #
        # @param worker [Object] the worker instance
        # @param queue [String] the queue name
        # @param sqs_msg [Shoryuken::Message, Array<Shoryuken::Message>] the message or batch being processed
        # @param _body [Object] the parsed message body (unused)
        # @yield continues to the next middleware in the chain
        # @return [void]
        def call(worker, queue, sqs_msg, _body)
          started_at = Time.now

          logger.info { "started at #{started_at}" }

          yield

          total_time = elapsed(started_at)

          # AutoExtendVisibility keeps a non-batch message of an auto_visibility_timeout worker hidden for the
          # whole job, so its visibility timeout is never exceeded and the comparison does not apply to it
          unless worker.class.auto_visibility_timeout? && !sqs_msg.is_a?(Array)
            if (total_time / 1000.0) > (timeout = message_visibility_timeout(queue))
              logger.warn { "exceeded the visibility timeout by #{total_time - (timeout * 1000)} ms" }
            end
          end

          logger.info { "completed in: #{total_time} ms" }
        rescue
          logger.info { "failed in: #{elapsed(started_at)} ms" }
          raise
        end
      end
    end
  end
end
