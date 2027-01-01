# frozen_string_literal: true

module Shoryuken
  # A high-performance alternative to OpenStruct for representing SQS messages.
  #
  # InlineMessage is a Struct-based implementation that answers the same public interface as Shoryuken::Message, so a
  # worker written for SQS messages runs unchanged under the inline executor. Operations that need SQS do nothing and
  # readers without an inline value return nil. It contains all the essential attributes needed to represent an Amazon
  # SQS message within the Shoryuken framework.
  InlineMessage = Struct.new(
    :body,
    :attributes,
    :md5_of_body,
    :md5_of_message_attributes,
    :message_attributes,
    :message_id,
    :receipt_handle,
    :delete,
    :queue_name,
    keyword_init: true
  ) do
    # Queue URL of the queue the message came from.
    #
    # @return [String, nil] nil unless set: inline execution has no SQS queue
    attr_accessor :queue_url

    # SQS client used for message operations.
    #
    # @return [Aws::SQS::Client, nil] nil unless set: inline execution builds none
    attr_accessor :client

    # Raw SQS message data as received from SQS.
    #
    # @return [Aws::SQS::Types::Message, nil] nil unless set: inline execution receives no SQS message
    attr_accessor :data

    # Inline execution runs a message once and has no dead-letter queue.
    #
    # @return [Boolean] always false
    def last_receive?
      false
    end

    # Does nothing: an inline message was never received from SQS, so there is no visibility to change.
    #
    # @param _options [Hash] ignored, accepted for interface parity with Shoryuken::Message#change_visibility
    # @return [nil] always
    def change_visibility(_options); end

    # Does nothing: an inline message was never received from SQS, so there is no visibility to change.
    #
    # @param _timeout [Integer] ignored, accepted for interface parity with Shoryuken::Message#visibility_timeout=
    # @return [nil] always
    def visibility_timeout=(_timeout); end
  end
end
