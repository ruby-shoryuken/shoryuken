# frozen_string_literal: true

# This spec tests `shoryuken sqs mv` and `shoryuken sqs requeue` moving
# messages from a FIFO queue to a standard queue.
#
# A standard queue rejects MessageDeduplicationId, so both commands send the
# FIFO-only parameters only when the target queue is FIFO: every message
# arrives with its body and `mv` drains the source.
#
# It used to send a new deduplication id with every message received from a
# FIFO queue, so the standard target rejected every message and the commands
# moved nothing.

setup_sqs

def send_fifo_messages(queue, bodies)
  url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue).queue_url
  bodies.each_with_index do |body, i|
    Shoryuken::Client.sqs.send_message(
      queue_url: url, message_body: body, message_group_id: 'g1', message_deduplication_id: "d-#{i}"
    )
  end
end

def received_bodies(queue, count)
  url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue).queue_url
  messages = []

  10.times do
    break if messages.size >= count

    messages.concat(
      Shoryuken::Client.sqs.receive_message(
        queue_url: url, max_number_of_messages: 10, wait_time_seconds: 1
      ).messages
    )
  end

  messages.map(&:body).sort
end

bodies = Array.new(3) { |i| "message-#{i}" }

# --- mv ---
with_queue_and_dir(fifo: true) do |source, _dir|
  with_queue_and_dir do |target, _target_dir|
    send_fifo_messages(source, bodies)

    status, output = run_shoryuken_sqs('mv', source, target)
    assert(status.success?, "mv must succeed, got: #{output}")
    assert_equal(bodies, received_bodies(target, bodies.size), 'the target must hold every message')
    assert_equal(0, queue_size(source), 'mv must drain the source')
  end
end

# --- requeue ---
with_queue_and_dir(fifo: true) do |source, dir|
  with_queue_and_dir do |target, _target_dir|
    send_fifo_messages(source, bodies)

    status, output = run_shoryuken_sqs('dump', source, '-p', dir)
    assert(status.success?, "dump must succeed, got: #{output}")

    path = Dir[File.join(dir, '*.jsonl')].first
    status, output = run_shoryuken_sqs('requeue', target, path)
    assert(status.success?, "requeue must succeed, got: #{output}")
    assert_includes(output, "Requeued #{bodies.size} messages from #{path} to #{target}")
    assert_equal(bodies, received_bodies(target, bodies.size), 'the target must hold every message')
  end
end
