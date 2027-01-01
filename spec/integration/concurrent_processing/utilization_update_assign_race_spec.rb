# frozen_string_literal: true

# This spec tests that the sequence number and the busy count are taken together under the lock that changes
# the count when a worker is assigned while another worker of the group completes. The assignment is held at
# the counter increment and the running worker finishes in the meantime: if the increment ran after the lock
# was released, the assignment's event would carry the older busy count with the highest number, and a
# listener keeping the newest event would see two busy processors while only the new worker is running.

require 'timeout'

setup_sqs

DT.clear

queue = DT.queue
create_test_queue(queue)

Shoryuken.add_group('default', 2)
Shoryuken.add_queue(queue, 1, 'default')

HOLD = Queue.new
HELD = Queue.new
RELEASE_LONG = Queue.new
RELEASE_THIRD = Queue.new

class AssignRaceWorker
  include Shoryuken::Worker

  shoryuken_options auto_delete: true

  def perform(_sqs_msg, body)
    case body
    when 'long'
      # Finish only when released, so that the completion can race with the held assignment
      Timeout.timeout(20) { RELEASE_LONG.pop }
      DT[:processed] << 'long-done'
    when 'quick'
      DT[:processed] << 'quick-done'
    else
      # Stay running until checked, so the group is verifiably busy with exactly one processor while the
      # assignment event of this worker is the newest one
      DT[:processed] << 'third-started'
      Timeout.timeout(20) { RELEASE_THIRD.pop }
      DT[:processed] << 'third-done'
    end
  end
end

Shoryuken.register_worker(queue, AssignRaceWorker)

# Hold the armed counter increment (the assignment of the third message) for a bounded time
module HeldIncrement
  def increment
    armed = begin
      HOLD.pop(true)
      true
    rescue ThreadError
      false
    end
    if armed
      HELD << true
      sleep 0.5
    end

    super
  end
end

Shoryuken::Helpers::AtomicCounter.prepend(HeldIncrement)

Shoryuken.on(:utilization_update) { |payload| DT[:events] << payload.dup }

# Release the long worker as soon as the assignment is held at the increment, so its completion lands inside
# the window the held increment opens
Thread.new do
  Timeout.timeout(15) { HELD.pop }
rescue Timeout::Error
  nil
ensure
  RELEASE_LONG << true
end

Shoryuken::Client.queues(queue).send_message(message_body: 'long')
Shoryuken::Client.queues(queue).send_message(message_body: 'quick')

def newest(events)
  events.max_by { |event| event[:sequence_number] }
end

stage = 0
poll_queues_until do
  events = DT[:events]
  case stage
  when 0
    if events.size >= 4
      sequences = events.map { |event| event[:sequence_number] }
      assert_equal(
        sequences.size,
        sequences.uniq.size,
        "the sequence numbers must be unique, got: #{sequences.inspect}"
      )
    end
    # The quick worker completing is the second event that reports one busy processor (the first is the
    # assignment of the long worker). Arm the hold and enqueue a third message, so its assignment is the
    # next increment and the long worker is released while it is held.
    if events.count { |event| event[:busy_processors] == 1 } >= 2
      stage = 1
      HOLD << true
      Shoryuken::Client.queues(queue).send_message(message_body: 'third')
    end
    false
  when 1
    # The long worker has completed and the third worker is running: the group is busy with exactly one
    # processor, so the newest event must report one, whatever order the two events were built in
    if events.size >= 6 && DT[:processed].include?('third-started')
      assert_equal(
        1,
        newest(events)[:busy_processors],
        "the held assignment must not deliver a stale count as the newest event, got: #{events.inspect}"
      )
      stage = 2
      RELEASE_THIRD << true
    end
    false
  else
    events.size >= 7 && DT[:processed].size >= 3
  end
end

assert_equal(
  %w[long-done quick-done third-done third-started],
  DT[:processed].sort,
  'all three messages must be processed'
)

events = DT[:events]

sequences = events.map { |event| event[:sequence_number] }
assert_equal(
  sequences.uniq.size,
  sequences.size,
  "the sequence numbers must be unique, got: #{sequences.inspect}"
)

assert_equal(
  0,
  newest(events)[:busy_processors],
  "the group ends idle, so the newest event must report no busy processor, got: #{events.inspect}"
)
