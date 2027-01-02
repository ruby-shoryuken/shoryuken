# frozen_string_literal: true

module Shoryuken
  # Namespace for all Shoryuken-specific errors. These provide more meaningful error types than generic Ruby exceptions,
  # making it easier to rescue and handle specific failure cases.
  module Errors
    # Base class for all Shoryuken errors
    BaseError = Class.new(StandardError)

    # Raised when there is a configuration validation failure
    InvalidConfigurationError = Class.new(BaseError)

    # Raised when a specified SQS queue does not exist or cannot be accessed
    class QueueNotFoundError < BaseError
      # Set by {Shoryuken::EnvironmentLoader#validate_queues} on the error it raises for a configured queue, so
      # that the CLI can tell a wrong queue setting from a lookup in user code
      # @return [Boolean, nil] whether the error reports a wrong queue setting
      attr_accessor :wrong_setting
    end

    # Raised when worker registration fails due to conflicts (e.g., registering multiple workers for a batch queue)
    InvalidWorkerRegistrationError = Class.new(BaseError)

    # Raised when an invalid polling strategy is specified
    InvalidPollingStrategyError = Class.new(InvalidConfigurationError)

    # Raised when an invalid lifecycle event name is used
    InvalidEventError = Class.new(BaseError)

    # Raised when a delay exceeds the maximum allowed by SQS (15 minutes)
    InvalidDelayError = Class.new(BaseError)

    # Raised when a delay is used with a FIFO queue
    FifoDelayNotSupportedError = Class.new(BaseError)

    # Raised when a send needs the queue option because the worker has no queue or several queues
    QueueNotSpecifiedError = Class.new(BaseError)

    # Raised when an ARN format is invalid
    InvalidArnError = Class.new(BaseError)

    # Raised by an executor that does not accept a posted block (e.g. once it is shut down)
    RejectedExecutionError = Class.new(BaseError)
  end
end
