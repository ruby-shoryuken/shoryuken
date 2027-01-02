# frozen_string_literal: true

# This spec tests that a worker under the inline executor receives a message that answers the public interface of
# Shoryuken::Message: the SQS operations do nothing and the readers without an inline value return nil.
#
# It used to raise NoMethodError for `change_visibility`, `visibility_timeout=` and `queue_url`, `attributes` was
# `nil`, and `message_attributes` values were plain Hashes without `string_value`.

sqs_client = Aws::SQS::Client.new(stub_responses: true)
Shoryuken.sqs_client = sqs_client
Shoryuken.worker_executor = Shoryuken::Worker::InlineExecutor

class InlineInterfaceWorker
  include Shoryuken::Worker

  shoryuken_options queue: DT.queue, auto_delete: true

  def perform(sqs_msg, _body)
    attribute = sqs_msg.message_attributes['event_type']
    sqs_msg.visibility_timeout = 0

    DT[:reads] << {
      attributes_group_id: sqs_msg.attributes['MessageGroupId'],
      change_visibility: sqs_msg.change_visibility(visibility_timeout: 0),
      queue_url: sqs_msg.queue_url,
      client: sqs_msg.client,
      data: sqs_msg.data,
      delete: sqs_msg.delete,
      last_receive: sqs_msg.last_receive?,
      attribute_class: attribute.class,
      string_value: attribute.string_value,
      data_type: attribute.data_type,
      shoryuken_class: sqs_msg.message_attributes['shoryuken_class'].string_value
    }
  end
end

InlineInterfaceWorker.perform_async(
  'x',
  message_attributes: { 'event_type' => { string_value: 'created', data_type: 'String' } }
)

assert_equal(
  {
    attributes_group_id: nil,
    change_visibility: nil,
    queue_url: nil,
    client: nil,
    data: nil,
    delete: nil,
    last_receive: false,
    attribute_class: Aws::SQS::Types::MessageAttributeValue,
    string_value: 'created',
    data_type: 'String',
    shoryuken_class: 'InlineInterfaceWorker'
  },
  DT[:reads].first
)
assert_equal([], sqs_client.api_requests)
