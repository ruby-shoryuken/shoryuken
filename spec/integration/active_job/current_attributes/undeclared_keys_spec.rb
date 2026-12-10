# frozen_string_literal: true

# This spec tests a CurrentAttributes hash that also names class-level writers
# which are not declared attributes (defaults, __callbacks, _reset_callbacks).
# Only declared attributes are applied: the class stays intact and the next
# job on the same thread runs without the previous job's values.

setup_sqs
setup_active_job

require 'active_support/current_attributes'
require 'shoryuken/active_job/current_attributes'

queue_name = "#{DT.uuid}.fifo"
create_fifo_queue(queue_name)

class UndeclaredKeysCurrent < ActiveSupport::CurrentAttributes
  attribute :tenant
end

Shoryuken::ActiveJob::CurrentAttributes.persist(UndeclaredKeysCurrent)

class UndeclaredKeysJob < ActiveJob::Base
  def perform(label)
    DT[:executions] << [label, UndeclaredKeysCurrent.tenant]
  end
end

UndeclaredKeysJob.queue_as(queue_name)

# Concurrency 1 and one FIFO group, so the jobs run in order on the same worker thread.
Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.register_worker(queue_name, Shoryuken::ActiveJob::JobWrapper)

queue = Shoryuken::Client.queues(queue_name)

%w[defaults __callbacks _reset_callbacks].each do |name|
  body = UndeclaredKeysJob.new(name).serialize.merge('cattr' => { name => 'x', 'tenant' => 't1' })
  queue.send_message(message_body: body)
  UndeclaredKeysJob.perform_later("after #{name}")
end

poll_queues_until(timeout: 30) { DT[:executions].size >= 6 }

assert_equal(
  [
    %w[defaults t1], ['after defaults', nil],
    %w[__callbacks t1], ['after __callbacks', nil],
    %w[_reset_callbacks t1], ['after _reset_callbacks', nil]
  ],
  DT[:executions]
)

assert_equal([:tenant], UndeclaredKeysCurrent.defaults.keys)

UndeclaredKeysCurrent.tenant = 't2'
UndeclaredKeysCurrent.reset
assert_equal(nil, UndeclaredKeysCurrent.tenant)

delete_test_queue(queue_name)
