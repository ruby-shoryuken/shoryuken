# frozen_string_literal: true

# This spec tests `shoryuken sqs mv` and `shoryuken sqs dump` draining a FIFO
# queue that holds more than one receive of a message group.
#
# When the source is FIFO and the command deletes from it, both work in rounds:
# receive, send or write, delete, receive again, until a round finds no message
# or --number is reached. One run takes the whole group in order and prints one
# summary. Moving a FIFO queue onto itself stays one-pass, because a round would
# receive the copies it just sent. A FIFO source the command does not delete from
# cannot drain in rounds: the run then prints one line after the summary that
# the queue can hold more messages of the same groups, and still exits with 0.
#
# It used to take only the first receive of each group, leave the rest in the
# source and report success.

setup_sqs

def send_fifo(queue, bodies, group: 'g1')
  bodies.each_with_index do |body, i|
    Shoryuken::Client.sqs.send_message(
      queue_url: queue_url(queue),
      message_body: body,
      message_group_id: group,
      message_deduplication_id: "d-#{i}"
    )
  end
end

# Receives and deletes until the queue is empty: SQS holds a FIFO group back
# while its messages are in flight, so a plain receive loop stops at 10
def drain_bodies(queue)
  bodies = []

  10.times do
    messages = Shoryuken::Client.sqs.receive_message(
      queue_url: queue_url(queue), max_number_of_messages: 10, wait_time_seconds: 1
    ).messages
    break if messages.empty?

    bodies.concat(messages.map(&:body))
    Shoryuken::Client.sqs.delete_message_batch(
      queue_url: queue_url(queue),
      entries: messages.map { |m| { id: m.message_id, receipt_handle: m.receipt_handle } }
    )
  end

  bodies
end

def dump_bodies(dir)
  File.readlines(Dir[File.join(dir, '*.jsonl')].first).map { |line| JSON.parse(line).fetch('body') }
end

HINT = 'is a FIFO queue: it can hold more messages of the same message groups'
bodies = Array.new(25) { |i| format('message-%02d', i) }

# --- mv FIFO to FIFO drains the group ---
with_queue_and_dir(fifo: true) do |source, _dir|
  with_queue_and_dir(fifo: true) do |target, _target_dir|
    send_fifo(source, bodies)

    status, output = run_shoryuken_sqs('mv', source, target)

    assert(status.success?, "mv must succeed, got: #{output}")
    assert_includes(output, "Moved 25 messages from #{source} to #{target}")
    assert_equal(1, output.scan('Moved 25 messages').size, "the summary must print once, got: #{output}")
    refute(output.include?(HINT), "a drained FIFO source must not print the hint, got: #{output}")
    assert_equal(0, queue_size(source), 'mv must drain the source')
    assert_equal(bodies, drain_bodies(target), 'the target must hold every message in order')
  end
end

# --- mv FIFO to standard drains both groups ---
with_queue_and_dir(fifo: true) do |source, _dir|
  with_queue_and_dir do |target, _target_dir|
    bodies.first(12).each_with_index do |body, i|
      Shoryuken::Client.sqs.send_message(
        queue_url: queue_url(source),
        message_body: body,
        message_group_id: i < 6 ? 'g1' : 'g2',
        message_deduplication_id: "d-#{i}"
      )
    end

    status, output = run_shoryuken_sqs('mv', source, target)

    assert(status.success?, "mv must succeed, got: #{output}")
    assert_includes(output, 'Moved 12 messages')
    assert_equal(0, queue_size(source), 'mv must drain both groups of the source')
    assert_equal(bodies.first(12).sort, drain_bodies(target).sort, 'the target must hold every message')
  end
end

# --- dump drains the group ---
with_queue_and_dir(fifo: true) do |source, dir|
  send_fifo(source, bodies)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir)

  assert(status.success?, "dump must succeed, got: #{output}")
  assert_includes(output, 'with 25 messages')
  assert_equal(1, output.scan('Dump saved in').size, "the summary must print once, got: #{output}")
  assert_equal(0, queue_size(source), 'dump must drain the source')
  assert_equal(bodies, dump_bodies(dir), 'the dump file must hold every message in order')
end

# --- mv stops at --number above one receive ---
with_queue_and_dir(fifo: true) do |source, _dir|
  with_queue_and_dir(fifo: true) do |target, _target_dir|
    send_fifo(source, bodies)

    status, output = run_shoryuken_sqs('mv', source, target, '-n', '12')

    assert(status.success?, "mv must succeed, got: #{output}")
    assert_includes(output, 'Moved 12 messages')
    assert_equal({ visible: 13, in_flight: 0 }, queue_counts(source), 'the rest must stay in the source')
    assert_equal(bodies.first(12), drain_bodies(target), 'the target must hold the first 12 messages in order')
  end
end

# --- dump stops at --number above one receive ---
with_queue_and_dir(fifo: true) do |source, dir|
  send_fifo(source, bodies)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir, '-n', '12')

  assert(status.success?, "dump must succeed, got: #{output}")
  assert_includes(output, 'with 12 messages')
  assert_equal({ visible: 13, in_flight: 0 }, queue_counts(source), 'the rest must stay in the source')
  assert_equal(bodies.first(12), dump_bodies(dir), 'the dump file must hold the first 12 messages in order')
end

# --- mv without deletes prints the hint after the summary ---
with_queue_and_dir(fifo: true) do |source, _dir|
  with_queue_and_dir(fifo: true) do |target, _target_dir|
    send_fifo(source, bodies)

    status, output = run_shoryuken_sqs('mv', source, target, '--delete=false')

    assert(status.success?, "mv must succeed, got: #{output}")
    assert_includes(output, "Moved 10 messages from #{source} to #{target}")
    assert_includes(output, "#{source} #{HINT}")
    assert_equal(25, queue_size(source), 'the source must still hold every message')
  end
end

# --- dump without deletes prints the hint after the summary ---
with_queue_and_dir(fifo: true) do |source, dir|
  send_fifo(source, bodies)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir, '--delete=false')

  assert(status.success?, "dump must succeed, got: #{output}")
  assert_includes(output, 'with 10 messages')
  assert_includes(output, "#{source} #{HINT}")
  assert_equal(25, queue_size(source), 'the source must still hold every message')
end

# --- a standard source gets no hint ---
with_queue_and_dir do |source, _dir|
  with_queue_and_dir do |target, _target_dir|
    12.times { |i| Shoryuken::Client.sqs.send_message(queue_url: queue_url(source), message_body: "message-#{i}") }

    status, output = run_shoryuken_sqs('mv', source, target, '--delete=false')

    assert(status.success?, "mv must succeed, got: #{output}")
    refute(output.include?(HINT), "a standard source must not print the hint, got: #{output}")
  end
end

# --- an empty FIFO source gets no hint ---
with_queue_and_dir(fifo: true) do |source, dir|
  status, output = run_shoryuken_sqs('dump', source, '-p', dir, '--delete=false')

  assert(status.success?, "dump must succeed, got: #{output}")
  assert_includes(output, "Queue #{source} is empty")
  refute(output.include?(HINT), "an empty source must not print the hint, got: #{output}")
  assert_equal([], Dir[File.join(dir, '*.jsonl')], 'an empty dump must create no file')
end

# --- an empty FIFO source with deletes creates no file ---
with_queue_and_dir(fifo: true) do |source, dir|
  status, output = run_shoryuken_sqs('dump', source, '-p', dir)

  assert(status.success?, "dump must succeed, got: #{output}")
  assert_includes(output, "Queue #{source} is empty")
  assert_equal([], Dir[File.join(dir, '*.jsonl')], 'an empty dump must create no file')
end

# --- mv of a FIFO queue onto itself ends and prints the hint ---
with_queue_and_dir(fifo: true) do |queue, _dir|
  send_fifo(queue, bodies.first(12))

  status, output = run_shoryuken_sqs('mv', queue, queue)

  assert(status.success?, "mv onto itself must end and succeed, got: #{output}")
  assert_includes(output, "Moved 10 messages from #{queue} to #{queue}")
  assert_includes(output, "#{queue} #{HINT}")
  assert_equal(12, queue_size(queue), 'the queue must hold the moved copies')
end
