# frozen_string_literal: true

# This spec tests that an exception handler that raises does not stop the
# others: the next handlers still get the job error, the handler failure is
# logged, and the message is not deleted, so it comes back.
#
# It used to skip the remaining handlers and replace the job error with the
# handler's own error.

setup_sqs

queue_name = DT.queue
create_test_queue(queue_name, attributes: { 'VisibilityTimeout' => '1' })
Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')

log = StringIO.new
Shoryuken.logger = Logger.new(log)

Shoryuken.exception_handlers = [
  ->(_error, _queue, _sqs_msg) { raise ArgumentError, 'notifier down' },
  ->(error, queue, _sqs_msg) { DT[:handled] << [error.class, error.message, queue] }
]

Class.new do
  include Shoryuken::Worker

  shoryuken_options queue: queue_name, auto_delete: true

  def perform(sqs_msg, _body)
    receive_count = sqs_msg.attributes['ApproximateReceiveCount'].to_i
    DT[:attempts] << receive_count
    raise "job failed on attempt #{receive_count}" if receive_count < 2
  end
end

Shoryuken::Client.queues(queue_name).send_message(message_body: 'fails once')

poll_queues_until(timeout: 15) { DT[:attempts].size >= 2 }

assert_equal([[RuntimeError, 'job failed on attempt 1', queue_name]], DT[:handled])
assert_includes(log.string, 'failed: ArgumentError: notifier down')
assert_equal([1, 2], DT[:attempts])
