# frozen_string_literal: true

# This spec tests an ActiveJob message on a queue whose global server
# middleware, added with `chain.add`, does not yield. The job never runs, and
# AutoDelete still deletes the message because the JobWrapper has auto_delete
# on, so it never comes back.

setup_sqs
setup_active_job

queue_name = DT.queue
create_test_queue(queue_name, attributes: { 'VisibilityTimeout' => '2' })

class SkippedJob < ActiveJob::Base
  def perform(label)
    DT[:performed] << label
  end
end

SkippedJob.queue_as(queue_name)

Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.register_worker(queue_name, Shoryuken::ActiveJob::JobWrapper)

class JobSkippingMiddleware
  def call(_worker, _queue, sqs_msg, _body)
    DT[:skipped] << sqs_msg.attributes['ApproximateReceiveCount'].to_i
  end
end

Shoryuken.server_middleware do |chain|
  chain.add JobSkippingMiddleware
end

def monotonic_now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

SkippedJob.perform_later('skipped')

# Keep polling past the visibility timeout so a skipped message that was not
# deleted would be received again.
redelivery_deadline = monotonic_now + 5

poll_queues_until(timeout: 20) { DT[:skipped].any? && monotonic_now > redelivery_deadline }

assert_equal([], DT[:performed], 'the job must not run when a middleware does not yield')
assert_equal([1], DT[:skipped], 'AutoDelete must delete the message the middleware skipped')
assert_equal(0, queue_size(queue_name))

delete_test_queue(queue_name)
