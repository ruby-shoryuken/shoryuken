# frozen_string_literal: true

# This spec tests that the sequence number and the busy count are taken together under the lock that changes
# the count. A worker held at the counter increment must not end a max-sequence listener on a stale count:
# if the increment ran after the lock was released, the held worker's event would carry the older count with
# the highest number and the listener would end at one busy processor while the group is idle.

require 'timeout'

setup_sqs

DT.clear

queue = DT.queue
create_test_queue(queue)

Shoryuken.add_group('default', 2)
Shoryuken.add_queue(queue, 1, 'default')

class DoneRaceWorker
  include Shoryuken::Worker

  shoryuken_options auto_delete: true

  def perform(_sqs_msg, body)
    if body == 'late'
      # Finish while the other worker is held at the increment
      sleep 0.1
    else
      Thread.current[:hold_increment] = true
    end
    DT[:processed] << body
  end
end

Shoryuken.register_worker(queue, DoneRaceWorker)

# Hold the flagged worker at the counter increment, so the other worker can complete in the meantime
module HeldIncrement
  def increment
    if Thread.current[:hold_increment]
      Thread.current[:hold_increment] = nil
      sleep 0.5
    end

    super
  end
end

Shoryuken::Helpers::AtomicCounter.prepend(HeldIncrement)

Shoryuken.on(:utilization_update) { |payload| DT[:events] << payload.dup }

Shoryuken::Client.queues(queue).send_message(message_body: 'early')
Shoryuken::Client.queues(queue).send_message(message_body: 'late')

sleep 1

poll_queues_until { DT[:processed].size >= 2 && DT[:events].size >= 5 }

assert_equal(%w[early late], DT[:processed].sort, 'both messages must be processed')

events = DT[:events]

sequences = events.map { |event| event[:sequence_number] }
assert_equal(
  sequences.uniq.size,
  sequences.size,
  "the sequence numbers must be unique, got: #{sequences.inspect}"
)

newest = events.max_by { |event| event[:sequence_number] }
assert_equal(
  0,
  newest[:busy_processors],
  "the held worker must not deliver a stale count as the newest event, got: #{events.inspect}"
)
