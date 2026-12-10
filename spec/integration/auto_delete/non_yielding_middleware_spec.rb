# frozen_string_literal: true

# This spec tests a global server middleware that does not yield, so neither
# the later middleware nor the worker run.
#
# Added with `chain.add`, it runs inside AutoDelete, which still deletes the
# message of an auto_delete worker. Added with `chain.prepend`, it runs outside
# AutoDelete, so the message is kept and comes back after the visibility
# timeout.

setup_sqs

Shoryuken.add_group('default', 1)

ADDED_QUEUE = DT.queues[0]
PREPENDED_QUEUE = DT.queues[1]

[ADDED_QUEUE, PREPENDED_QUEUE].each do |queue|
  create_test_queue(queue, attributes: { 'VisibilityTimeout' => '2' })
  Shoryuken.add_queue(queue, 1, 'default')
end

class AddedQueueWorker
  include Shoryuken::Worker

  shoryuken_options queue: ADDED_QUEUE, auto_delete: true

  def perform(_sqs_msg, body)
    DT[:performed] << body
  end
end

class PrependedQueueWorker
  include Shoryuken::Worker

  shoryuken_options queue: PREPENDED_QUEUE, auto_delete: true

  def perform(_sqs_msg, body)
    DT[:performed] << body
  end
end

class SkippingMiddleware
  def initialize(skipped_queue)
    @skipped_queue = skipped_queue
  end

  def call(_worker, queue, sqs_msg, _body)
    return yield unless queue == @skipped_queue

    DT[queue] << sqs_msg.attributes['ApproximateReceiveCount'].to_i
  end
end

AddedSkippingMiddleware = Class.new(SkippingMiddleware)
PrependedSkippingMiddleware = Class.new(SkippingMiddleware)

def monotonic_now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

Shoryuken.server_middleware do |chain|
  chain.add AddedSkippingMiddleware, ADDED_QUEUE
  chain.prepend PrependedSkippingMiddleware, PREPENDED_QUEUE
end

[ADDED_QUEUE, PREPENDED_QUEUE].each do |queue|
  Shoryuken::Client.queues(queue).send_message(message_body: queue)
end

# Keep polling past the visibility timeout so a skipped message that was not
# deleted would be received again.
redelivery_deadline = monotonic_now + 5

poll_queues_until(timeout: 20) do
  DT[ADDED_QUEUE].any? &&
    DT[PREPENDED_QUEUE].size >= 2 &&
    monotonic_now > redelivery_deadline
end

assert_equal([], DT[:performed], 'the worker must not run when a middleware does not yield')

# --- chain.add ---
assert_equal([1], DT[ADDED_QUEUE], 'AutoDelete must delete the message the middleware skipped')
assert_equal(0, queue_size(ADDED_QUEUE))

# --- chain.prepend ---
assert_equal([1, 2], DT[PREPENDED_QUEUE].first(2), 'a middleware outside AutoDelete must leave the message to come back')
assert_equal(1, queue_size(PREPENDED_QUEUE))

[ADDED_QUEUE, PREPENDED_QUEUE].each { |queue| delete_test_queue(queue) }
