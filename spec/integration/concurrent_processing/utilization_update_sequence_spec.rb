# frozen_string_literal: true

# This spec tests that a listener which keeps only the newest :utilization_update event of a group by its
# sequence_number ends at the true busy count when two workers of the group finish together and their events
# are delivered in the wrong order.
#
# It used to deliver the events in any order with no way to tell the newer from the older, so a listener could
# keep a stale busy count: the group showed one busy worker while it was idle.

require 'timeout'

setup_sqs

DT.clear

queue = DT.queue
create_test_queue(queue)

Shoryuken.add_group('default', 2)
Shoryuken.add_queue(queue, 1, 'default')

# Released when both workers are busy, and when the idle completion event has been delivered
BOTH_ASSIGNED = Queue.new
IDLE_DELIVERED = Queue.new

class SequencedWorker
  include Shoryuken::Worker

  shoryuken_options auto_delete: true

  def perform(_sqs_msg, body)
    if body == 'late'
      # Finish after the other worker's event was built, so that event carries the stale busy count of 1
      sleep 0.3
    else
      Timeout.timeout(10) { BOTH_ASSIGNED.pop }
      Thread.current[:late_event] = true
    end
    DT[:processed] << body
  end
end

Shoryuken.register_worker(queue, SequencedWorker)

# Hold the first worker's completion event until the idle one has been delivered, so the two completion
# events of the group land in the wrong order
module LateCompletionFirer
  def fire_utilization_update_event(*args)
    if Thread.current[:late_event]
      Thread.current[:late_event] = nil
      Timeout.timeout(10) { IDLE_DELIVERED.pop }
    end

    super(*args)
  end
end

Shoryuken::Manager.prepend(LateCompletionFirer)

Shoryuken.on(:utilization_update) do |payload|
  DT[:events] << payload.dup
  if payload[:busy_processors] == 2
    DT[:both] << true
    BOTH_ASSIGNED << true
  end
  IDLE_DELIVERED << true if payload[:busy_processors].zero? && DT[:both].any?
end

Shoryuken::Client.queues(queue).send_message(message_body: 'early')
Shoryuken::Client.queues(queue).send_message(message_body: 'late')

sleep 1

poll_queues_until { DT[:processed].size >= 2 && DT[:events].size >= 5 }

assert_equal(%w[early late], DT[:processed].sort, 'both messages must be processed')

events = DT[:events]

assert_equal(
  [0, 1, 2, 0, 1],
  events.map { |event| event[:busy_processors] },
  'the idle completion must be delivered before the held-back one, got: ' \
  "#{events.map { |event| event[:busy_processors] }.inspect}"
)

sequences = events.map { |event| event[:sequence_number] }
assert(
  sequences.size == 5 && sequences.all?(Integer),
  "every :utilization_update payload must carry an integer sequence_number, got: #{sequences.inspect}"
)
assert_equal(
  sequences.uniq.size,
  sequences.size,
  "the sequence numbers must be unique, got: #{sequences.inspect}"
)

newest = events.max_by { |event| event[:sequence_number] }
assert_equal(
  0,
  newest[:busy_processors],
  "a listener keeping the highest sequence_number must end at the idle count, got: #{events.inspect}"
)
