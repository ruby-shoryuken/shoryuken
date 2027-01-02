# frozen_string_literal: true

# This spec tests `shoryuken sqs mv` and `shoryuken sqs requeue` moving
# messages from a FIFO queue to a standard queue, and between standard queues.
#
# A standard queue rejects MessageDeduplicationId, so both commands send a new
# deduplication id only when the target queue is FIFO. Every message keeps its
# MessageGroupId, and `mv` drains the source.
#
# It used to send a new deduplication id with every message received from a
# FIFO queue, so the standard target rejected every message and the commands
# moved nothing.

setup_sqs

def send_messages(queue, bodies, group: nil, dedup: false)
  url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue).queue_url
  bodies.each_with_index do |body, i|
    params = { queue_url: url, message_body: body }
    params[:message_group_id] = group if group
    params[:message_deduplication_id] = "d-#{i}" if dedup
    Shoryuken::Client.sqs.send_message(**params)
  end
end

def received(queue, count)
  url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue).queue_url
  messages = []

  10.times do
    break if messages.size >= count

    messages.concat(
      Shoryuken::Client.sqs.receive_message(
        queue_url: url, max_number_of_messages: 10, attribute_names: ['MessageGroupId'], wait_time_seconds: 1
      ).messages
    )
  end

  messages
end

def assert_moved(target, source, bodies)
  messages = received(target, bodies.size)
  assert_equal(bodies, messages.map(&:body).sort, 'the target must hold every message')
  assert_equal(['g1'], messages.map { |m| m.attributes['MessageGroupId'] }.uniq, 'every message must keep its group id')
  assert_equal(0, queue_size(source), 'the source must be empty')
end

bodies = Array.new(3) { |i| "message-#{i}" }

# --- mv FIFO to standard ---
with_queue_and_dir(fifo: true) do |source, _dir|
  with_queue_and_dir do |target, _target_dir|
    send_messages(source, bodies, group: 'g1', dedup: true)

    status, output = run_shoryuken_sqs('mv', source, target)
    assert(status.success?, "mv must succeed, got: #{output}")
    assert_moved(target, source, bodies)
  end
end

# --- requeue a FIFO dump into a standard queue ---
with_queue_and_dir(fifo: true) do |source, dir|
  with_queue_and_dir do |target, _target_dir|
    send_messages(source, bodies, group: 'g1', dedup: true)

    status, output = run_shoryuken_sqs('dump', source, '-p', dir)
    assert(status.success?, "dump must succeed, got: #{output}")

    path = Dir[File.join(dir, '*.jsonl')].first
    status, output = run_shoryuken_sqs('requeue', target, path)
    assert(status.success?, "requeue must succeed, got: #{output}")
    assert_includes(output, "Requeued #{bodies.size} messages from #{path} to #{target}")
    assert_moved(target, source, bodies)
  end
end

# --- mv standard to standard keeps the group id ---
with_queue_and_dir do |source, _dir|
  with_queue_and_dir do |target, _target_dir|
    send_messages(source, bodies, group: 'g1')

    status, output = run_shoryuken_sqs('mv', source, target)
    assert(status.success?, "mv must succeed, got: #{output}")
    assert_moved(target, source, bodies)
  end
end
