# frozen_string_literal: true

# This spec tests that Queue#send_message and #send_messages leave the caller's Hash and entries unchanged.
#
# It used to write the generated FIFO attributes and the JSON-encoded body into the caller's Hash. A Hash reused
# with a new body kept the first message's message_deduplication_id, so SQS silently dropped the second message.

setup_sqs

queue_name = "#{DT.uuid}.fifo"
create_fifo_queue(queue_name, attributes: { 'ContentBasedDeduplication' => 'false' })
Shoryuken.add_group('default', 4)
Shoryuken.add_queue(queue_name, 1, 'default')

worker_class = Class.new do
  include Shoryuken::Worker

  shoryuken_options queue: queue_name, auto_delete: true

  def perform(_sqs_msg, body)
    DT[:bodies] << body
  end
end
Shoryuken.register_worker(queue_name, worker_class)

queue = Shoryuken::Client.queues(queue_name)

options = { message_body: 'first' }
queue.send_message(options)
assert_equal({ message_body: 'first' }, options, 'send_message must not change the caller Hash')

options[:message_body] = 'second'
queue.send_message(options)
assert_equal({ message_body: 'second' }, options, 'a reused Hash must not keep the first message_deduplication_id')

entries = [{ id: '1', message_body: 'third' }, { id: '2', message_body: 'fourth' }]
queue.send_messages(entries: entries)
assert_equal(
  [{ id: '1', message_body: 'third' }, { id: '2', message_body: 'fourth' }],
  entries,
  'send_messages must not change the caller entries'
)

queue.send_message({ message_body: 'fifth' }.freeze)

poll_queues_until(timeout: 20) { DT[:bodies].size >= 5 }

assert_equal(%w[first second third fourth fifth], DT[:bodies])
