# frozen_string_literal: true

# This spec tests that a visibility extension whose ChangeMessageVisibility call
# is still in progress when the job ends is completed before the message is
# deleted or retried.
#
# It used to be cut off: the middleware killed the extension timer when the job
# ended, so an extension that had not reached SQS yet was never sent, and the
# delete or the retry backoff went out without it.

setup_sqs

DT.clear

DONE_QUEUE = DT.queues[0]
RETRY_QUEUE = DT.queues[1]

[DONE_QUEUE, RETRY_QUEUE].each do |queue|
  create_test_queue(queue, attributes: { 'VisibilityTimeout' => '6' })
end

Shoryuken.add_group('default', 2)
[DONE_QUEUE, RETRY_QUEUE].each { |queue| Shoryuken.add_queue(queue, 1, 'default') }

# The queue's VisibilityTimeout is 6 s, so the timer fires its first extension
# 1 s into the job. Each queue gets one message, so one latch per queue matches
# one extension with the job that waits for it.
EXTENSION_STARTED = { DONE_QUEUE => Queue.new, RETRY_QUEUE => Queue.new }.freeze

def record(queue_name, event)
  DT[:events] << [queue_name, event]
end

def events_for(queue_name)
  DT[:events].select { |queue, _| queue == queue_name }.map(&:last)
end

def extension_started(queue_name)
  EXTENSION_STARTED.fetch(queue_name)
end

# Holds the extension call until the worker has left perform and waits in
# TimerTask#kill, so the extension is in progress exactly at the job end.
def wait_for_job_end(queue_name)
  deadline = Time.now + 10
  loop do
    worker = DT[:worker_threads].reverse.find { |queue, _| queue == queue_name }
    performed = DT[:events].any? { |queue, event| queue == queue_name && event == :performed }
    break if worker && performed && worker.last.stop?

    raise "the job on #{queue_name} never reached its end" if Time.now > deadline

    sleep 0.01
  end
end

module VisibilitySpy
  def change_visibility(options)
    if options[:visibility_timeout] == 12
      record(queue_name, :backoff)
      return super
    end

    extension_started(queue_name) << true
    wait_for_job_end(queue_name)
    super
    record(queue_name, :extended)
  end
end

Shoryuken::Message.prepend(VisibilitySpy)

module DeleteSpy
  def delete_messages(options)
    options[:entries].each { record(name, :deleted) }
    super
  end
end

Shoryuken::Queue.prepend(DeleteSpy)

class ExtensionAtJobEndWorker
  include Shoryuken::Worker

  shoryuken_options queue: DONE_QUEUE, auto_visibility_timeout: true, auto_delete: true

  def perform(_sqs_msg, _body)
    DT[:worker_threads] << [DONE_QUEUE, Thread.current]
    extension_started(DONE_QUEUE).pop(timeout: 10)
    record(DONE_QUEUE, :performed)
  end
end

class ExtensionAtJobEndRetryWorker
  include Shoryuken::Worker

  shoryuken_options queue: RETRY_QUEUE, auto_visibility_timeout: true, auto_delete: true, retry_intervals: [12]

  def perform(_sqs_msg, _body)
    DT[:worker_threads] << [RETRY_QUEUE, Thread.current]
    extension_started(RETRY_QUEUE).pop(timeout: 10)
    record(RETRY_QUEUE, :performed)
    raise 'boom'
  end
end

[DONE_QUEUE, RETRY_QUEUE].each do |queue|
  Shoryuken::Client.queues(queue).send_message(message_body: 'job')
end

poll_queues_until(timeout: 30) do
  DT[:events].any? { |_queue, event| event == :deleted } &&
    DT[:events].any? { |_queue, event| event == :backoff }
end

assert_equal(
  %i[performed extended deleted],
  events_for(DONE_QUEUE),
  "the extension in progress must be sent before the delete, got #{events_for(DONE_QUEUE)}"
)
assert_equal(
  %i[performed extended backoff],
  events_for(RETRY_QUEUE),
  "the extension in progress must be sent before the backoff, got #{events_for(RETRY_QUEUE)}"
)
assert_equal(0, queue_size(DONE_QUEUE), 'the finished message must be deleted')

[DONE_QUEUE, RETRY_QUEUE].each { |queue| delete_test_queue(queue) }
