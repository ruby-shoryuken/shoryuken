# frozen_string_literal: true

# This spec tests a CurrentAttributes class whose reset raises after a job.
# The values of that job are cleared anyway, so the next job on the same
# thread does not run with them.

setup_sqs
setup_active_job

require 'active_support/current_attributes'
require 'shoryuken/active_job/current_attributes'

queue_name = "#{DT.uuid}.fifo"
create_fifo_queue(queue_name)

class ResetFailureCurrent < ActiveSupport::CurrentAttributes
  attribute :user_id

  before_reset { raise 'reset failed' if user_id == 'alice' }
end

Shoryuken::ActiveJob::CurrentAttributes.persist(ResetFailureCurrent)

class ResetFailureJob < ActiveJob::Base
  def perform(label)
    DT[:executions] << [label, ResetFailureCurrent.user_id]
  end
end

ResetFailureJob.queue_as(queue_name)

# Concurrency 1 and one FIFO group, so the jobs run in order on the same worker thread.
Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.register_worker(queue_name, Shoryuken::ActiveJob::JobWrapper)

ResetFailureCurrent.set(user_id: 'alice') { ResetFailureJob.perform_later('first') }
# set restores user_id as nil, which would still be sent: reset so the second message has no key
ResetFailureCurrent.reset
ResetFailureJob.perform_later('second')

poll_queues_until(timeout: 30) { DT[:executions].size >= 2 }

assert_equal([%w[first alice], ['second', nil]], DT[:executions])

delete_test_queue(queue_name)
