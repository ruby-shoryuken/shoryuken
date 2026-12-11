# frozen_string_literal: true

# This spec tests that the Timing middleware warns when a job runs longer than the visibility_timeout set at
# receive time (sqs_client_receive_message_opts), even when the queue's VisibilityTimeout attribute is longer.
#
# The queue's VisibilityTimeout is 30s, messages are received with a visibility_timeout of 4s, and the worker
# runs for 6s without auto_visibility_timeout. The warning must be measured against the 4s receive-time timeout.
#
# It used to compare only with the queue attribute, so a 6s job finished under 30s and no warning was logged,
# while the message became visible again after 4s and ran a second time.

setup_sqs

DT.clear

queue_name = DT.queue
create_test_queue(queue_name, attributes: { 'VisibilityTimeout' => '30' })
Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.sqs_client_receive_message_opts[queue_name] = { visibility_timeout: 4 }

log = StringIO.new
Shoryuken.logger = Logger.new(log)

receive_vt_worker = Class.new do
  include Shoryuken::Worker

  shoryuken_options auto_delete: true

  def perform(_sqs_msg, _body)
    sleep 6
    DT[:done] << true
  end
end

receive_vt_worker.get_shoryuken_options['queue'] = queue_name
Shoryuken.register_worker(queue_name, receive_vt_worker)

Shoryuken::Client.queues(queue_name).send_message(message_body: 'long running job')

poll_queues_until(timeout: 30) { DT[:done].size >= 1 }

warnings = log.string.scan(/exceeded the visibility timeout by (\d+(?:\.\d+)?) ms/)
assert(warnings.size >= 1, "the 6s job must warn against the 4s receive-time timeout, got: #{log.string}")
# Against the 30s queue attribute a 6s job never warns; against the 4s receive timeout it exceeds by ~2s
exceeded = warnings.map { |ms| ms.first.to_f }
assert(
  exceeded.all? { |ms| ms > 1_000 && ms < 5_000 },
  "every warning must be measured against the 4s receive timeout, got #{exceeded} ms"
)

delete_test_queue(queue_name)
