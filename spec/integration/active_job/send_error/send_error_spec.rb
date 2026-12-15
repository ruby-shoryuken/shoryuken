# frozen_string_literal: true

# This spec tests `perform_later` with the :shoryuken adapter when the send fails because the job's queue does not
# exist, and the enqueue is not deferred. `perform_later` raises the send error itself, not
# ActiveJob::EnqueueError, so the job stays not successfully enqueued and has no `enqueue_error`.

setup_sqs
setup_active_job

MISSING_QUEUE = DT.queues[1]

class SendErrorJob < ActiveJob::Base
  queue_as MISSING_QUEUE

  around_enqueue do |job, block|
    DT[:jobs] << job
    block.call
  end

  def perform; end
end

error = raised_error(StandardError) { SendErrorJob.perform_later }

assert(
  [Shoryuken::Errors::QueueNotFoundError, Aws::SQS::Errors::QueueDoesNotExist].include?(error.class),
  "perform_later must raise the send error, got #{error.inspect}"
)
assert_includes(error.message, MISSING_QUEUE)

assert_equal(1, DT[:jobs].size)
job = DT[:jobs].first
assert_equal(false, job.successfully_enqueued?)
assert_equal(nil, job.enqueue_error)
