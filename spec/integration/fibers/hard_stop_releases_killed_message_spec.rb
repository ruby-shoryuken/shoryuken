# frozen_string_literal: true

# This spec tests that Launcher#stop! in fiber mode kills a worker still busy past `timeout` and releases its message,
# so SQS delivers it again at once, as in thread mode. The kill cancels the worker's task with `Async::Cancel`: no
# exception handler is called for it.
#
# It used to call the exception handlers with `Async::Cancel` and leave the message in flight for the whole visibility
# timeout.

require 'timeout'

setup_sqs

class BusyFiberWorker
  include Shoryuken::Worker

  shoryuken_options auto_delete: true

  def perform(_sqs_msg, _body)
    DT[:started] << Fiber.current
    sleep 60
  end
end

Shoryuken.options[:timeout] = 2
Shoryuken.executor = :fiber
Shoryuken.exception_handlers = [->(error, _queue, _sqs_msg) { DT[:handled] << error.class }]

queue_name = DT.queue
create_test_queue(queue_name, attributes: { 'VisibilityTimeout' => '60' })
Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')

BusyFiberWorker.get_shoryuken_options['queue'] = queue_name
Shoryuken.register_worker(queue_name, BusyFiberWorker)

queue_url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue_name).queue_url

# Run by hand: the spec needs stop! while the job still runs, which poll_queues_until does not do
launcher = Shoryuken::Launcher.new
launcher.start

Shoryuken::Client.sqs.send_message(queue_url: queue_url, message_body: 'in flight')

Timeout.timeout(15) { sleep 0.2 until DT[:started].size >= 1 }

started_at = Time.now
Timeout.timeout(20) { launcher.stop! }
elapsed = Time.now - started_at

assert(elapsed < 7, "stop! must return within the timeout, took #{elapsed.round(1)}s")
assert_equal([], DT[:handled], 'the kill must not reach the exception handlers')
assert_equal(1, queue_size(queue_name), 'the killed worker\'s message must not be deleted')

messages = Shoryuken::Client.sqs.receive_message(queue_url: queue_url, wait_time_seconds: 5).messages
assert_equal(['in flight'], messages.map(&:body), 'the killed worker\'s message must be visible again at once')
