# frozen_string_literal: true

# This spec tests a CurrentAttributes class whose reset raises after a job.
# The attributes are set to their defaults anyway, so the next job on the
# same thread does not run with the values of that job.

setup_sqs
setup_active_job

require 'active_support/current_attributes'
require 'shoryuken/active_job/current_attributes'

queue_name = "#{DT.uuid}.fifo"
create_fifo_queue(queue_name)

class ResetFailureCurrent < ActiveSupport::CurrentAttributes
  attribute :user_id
  attribute :locale, default: 'en'
  attribute :tags, default: -> { [] }

  before_reset { raise 'reset failed' if user_id == 'alice' }
end

Shoryuken::ActiveJob::CurrentAttributes.persist(ResetFailureCurrent)

class ResetFailureJob < ActiveJob::Base
  def perform(label)
    DT[:executions] << [label, ResetFailureCurrent.user_id, ResetFailureCurrent.locale, ResetFailureCurrent.tags.dup]
    ResetFailureCurrent.locale = 'pl'
    ResetFailureCurrent.tags << label
  end
end

ResetFailureJob.queue_as(queue_name)

# Concurrency 1 and one FIFO group, so the jobs run in order on the same worker thread.
Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.register_worker(queue_name, Shoryuken::ActiveJob::JobWrapper)

ResetFailureCurrent.set(user_id: 'alice') { ResetFailureJob.perform_later('first') }
# Sent without a cattr key: perform_later would carry the defaults, and restoring them would hide the reset
Shoryuken::Client.queues(queue_name).send_message(message_body: ResetFailureJob.new('second').serialize)

poll_queues_until(timeout: 30) { DT[:executions].size >= 2 }

assert_equal([['first', 'alice', 'en', []], ['second', nil, 'en', []]], DT[:executions])

delete_test_queue(queue_name)
