# frozen_string_literal: true

# This spec tests a job that runs another job through `ActiveJob::Base.execute` inside its perform, with persisted
# CurrentAttributes: the nested execute must not restore the attributes again, so the nested job sees what the outer
# job's perform set.

setup_sqs
setup_active_job

require 'active_support/current_attributes'
require 'shoryuken/active_job/current_attributes'

queue_name = DT.queue
create_test_queue(queue_name)

class NestedExecuteCurrent < ActiveSupport::CurrentAttributes
  attribute :user
end

Shoryuken::ActiveJob::CurrentAttributes.persist(NestedExecuteCurrent)

class NestedInnerJob < ActiveJob::Base
  def perform
    DT[:executions] << NestedExecuteCurrent.user
  end
end

class NestedOuterJob < ActiveJob::Base
  def perform
    DT[:executions] << NestedExecuteCurrent.user
    NestedExecuteCurrent.user = 'changed'
    ActiveJob::Base.execute(NestedInnerJob.new.serialize)
  end
end

NestedOuterJob.queue_as(queue_name)

Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.register_worker(queue_name, Shoryuken::ActiveJob::JobWrapper)

NestedExecuteCurrent.user = 'enq'
NestedOuterJob.perform_later
NestedExecuteCurrent.reset

poll_queues_until(timeout: 30) { DT[:executions].size >= 2 }

assert_equal(%w[enq changed], DT[:executions])
