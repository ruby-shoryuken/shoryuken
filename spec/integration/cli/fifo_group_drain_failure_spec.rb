# frozen_string_literal: true

# This spec tests `shoryuken sqs mv` and `shoryuken sqs dump` draining a FIFO
# queue when a round fails: an injected error in a receive, send or delete
# request, one rejected entry or delete entry, and a dump write that fails.
# The delete failures use two message groups: without the stop rule the next
# receive would take the second group, so the specs prove the run stops.
#
# A round in which a send, a write or a delete failed is the last one: the run
# prints its summary and a [FAIL] line naming the counts, exits with 1, and
# leaves the rest of the group in the source; a re-run takes the rest. A dump
# keeps the lines of the rounds it completed and truncates the unfinished one;
# the messages it did not delete stay in the queue. None of these prints a
# backtrace; a receive that fails before any round completed, and any failed
# request on a standard source, exits with 1 as it did before.

setup_sqs

BACKTRACE = /\.rb:\d+:in /

def injection_env(dir, name, source)
  path = File.join(dir, "inject_#{name}.rb")
  File.write(path, source)
  { 'RUBYOPT' => "#{ENV.fetch('RUBYOPT', '')} -r#{path}" }
end

def fail_request_env(dir, name, method, call)
  injection_env(dir, name, <<~RUBY)
    require 'aws-sdk-sqs'

    module FailRequest
      def #{method}(*)
        $calls = ($calls || 0) + 1
        raise Seahorse::Client::NetworkingError.new(Errno::ECONNRESET.new, 'injected') if $calls == #{call}

        super
      end
    end

    Aws::SQS::Client.prepend(FailRequest)
  RUBY
end

def drop_group_env(dir)
  injection_env(dir, 'drop_group', <<~RUBY)
    require 'aws-sdk-sqs'

    module DropGroup
      def send_message_batch(params)
        $sends = ($sends || 0) + 1
        if $sends == 2
          entries = params[:entries].map.with_index { |entry, i| i.zero? ? entry.except(:message_group_id) : entry }
          params = params.merge(entries: entries)
        end

        super
      end
    end

    Aws::SQS::Client.prepend(DropGroup)
  RUBY
end

def bogus_handle_env(dir)
  injection_env(dir, 'bogus_handle', <<~RUBY)
    require 'aws-sdk-sqs'

    module BogusHandle
      def delete_message_batch(params)
        $deletes = ($deletes || 0) + 1
        if $deletes == 1
          entries = params[:entries].map.with_index { |entry, i| i.zero? ? entry.merge(receipt_handle: 'bogus') : entry }
          params = params.merge(entries: entries)
        end

        super
      end
    end

    Aws::SQS::Client.prepend(BogusHandle)
  RUBY
end

def fail_puts_env(dir, line)
  injection_env(dir, 'fail_puts', <<~RUBY)
    module FailPuts
      def puts(*args)
        args.each do |arg|
          next unless arg.to_s.start_with?('{"message_id"')

          $dump_lines = ($dump_lines || 0) + 1
          raise Errno::ENOSPC if $dump_lines == #{line}
        end

        super
      end
    end

    File.prepend(FailPuts)
  RUBY
end

def send_fifo(queue, bodies, group: 'g1', first_id: 0)
  bodies.each_with_index do |body, i|
    Shoryuken::Client.sqs.send_message(
      queue_url: queue_url(queue), message_body: body, message_group_id: group,
      message_deduplication_id: "d-#{first_id + i}"
    )
  end
end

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

def dump_lines(dir)
  File.readlines(Dir[File.join(dir, '*.jsonl')].first)
end

bodies = Array.new(25) { |i| format('message-%02d', i) }

# --- mv, the second send request fails ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  with_queue_and_dir(fifo: true) do |target, _target_dir|
    env = fail_request_env(dir, 'send', 'send_message_batch', 2)
    status, output = run_shoryuken_sqs('mv', source, target, env: env)

    assert_equal(1, status.exitstatus, "mv must exit with 1, got: #{output}")
    assert_includes(
      output,
      "[FAIL] Could not move 10 messages from #{source} to #{target}, they stay in #{source}: " \
      'injected (Seahorse::Client::NetworkingError). Moved 10 messages before the error',
      "got: #{output}"
    )
    refute(output.match?(BACKTRACE), "mv must not print a backtrace, got: #{output}")
    assert_equal(10, queue_size(target), 'the first round must be in the target')
    assert_equal(
      { visible: 15, in_flight: 0 }, queue_counts(source),
      'the moved round must be deleted and the rest visible again'
    )

    status, output = run_shoryuken_sqs('mv', source, target)

    assert(status.success?, "a re-run of mv must succeed, got: #{output}")
    assert_includes(output, "Moved 15 messages from #{source} to #{target}", "got: #{output}")
    assert_equal(bodies, drain_bodies(target), 'the target must hold every message once, in order')
  end
end

# --- mv, the target rejects one entry of the second round ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  with_queue_and_dir(fifo: true) do |target, _target_dir|
    status, output = run_shoryuken_sqs('mv', source, target, env: drop_group_env(dir))

    assert_equal(1, status.exitstatus, "mv must exit with 1, got: #{output}")
    assert_includes(output, "Moved 19 messages from #{source} to #{target}", "got: #{output}")
    assert_includes(output, "[FAIL] Could not move 1 messages, they stay in #{source}", "got: #{output}")
    assert_equal(19, queue_size(target), 'the accepted messages must be in the target')
    assert_equal(
      { visible: 6, in_flight: 0 }, queue_counts(source),
      'the rejected message must be visible again and the rest of the group must stay in the source'
    )
  end
end

# --- mv, the first delete request fails: the second group must stay in the source ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies.first(10))
  send_fifo(source, bodies[10, 10], group: 'g2', first_id: 10)

  with_queue_and_dir(fifo: true) do |target, _target_dir|
    env = fail_request_env(dir, 'delete', 'delete_message_batch', 1)
    status, output = run_shoryuken_sqs('mv', source, target, env: env)

    assert_equal(1, status.exitstatus, "mv must exit with 1, got: #{output}")
    assert_includes(
      output,
      "[FAIL] Could not delete moved messages from #{source}: injected (Seahorse::Client::NetworkingError). " \
      "Stopped, 0 messages were not sent, they stay in #{source}. Moved 10 messages before the error",
      "got: #{output}"
    )
    assert_includes(output, "[FAIL] Could not delete 10 moved messages from #{source}", "got: #{output}")
    refute(output.match?(BACKTRACE), "mv must not print a backtrace, got: #{output}")
    assert_equal(10, queue_size(target), 'the moved round must be in the target')
    assert_equal(
      { visible: 10, in_flight: 10 }, queue_counts(source),
      'the undeleted round must stay in flight and the second group must stay visible'
    )
  end
end

# --- mv, the source rejects one delete of the first round: the second group must stay ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies.first(10))
  send_fifo(source, bodies[10, 10], group: 'g2', first_id: 10)

  with_queue_and_dir(fifo: true) do |target, _target_dir|
    status, output = run_shoryuken_sqs('mv', source, target, env: bogus_handle_env(dir))

    assert_equal(1, status.exitstatus, "mv must exit with 1, got: #{output}")
    assert_equal(1, output.scan(/Could not delete \S+, code: ReceiptHandleIsInvalid/).size, "got: #{output}")
    assert_includes(output, "Moved 10 messages from #{source} to #{target}", "got: #{output}")
    assert_includes(output, "[FAIL] Could not delete 1 moved messages from #{source}", "got: #{output}")
    assert_equal(10, queue_size(target), 'the moved round must be in the target')
    assert_equal(
      { visible: 10, in_flight: 1 }, queue_counts(source),
      'the undeleted message must stay in flight and the second group must stay visible'
    )
  end
end

# --- dump, the source rejects one delete of the first round: the second group must stay ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies.first(10))
  send_fifo(source, bodies[10, 10], group: 'g2', first_id: 10)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: bogus_handle_env(dir))

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  assert_includes(output, 'with 10 messages', "got: #{output}")
  assert_includes(output, "[FAIL] Could not delete 1 dumped messages from #{source}", "got: #{output}")
  assert_equal(10, dump_lines(dir).size, 'the file must hold the completed round')
  assert_equal(
    { visible: 10, in_flight: 1 }, queue_counts(source),
    'the undeleted message must stay in flight and the second group must stay visible'
  )
end

# --- mv, the second receive fails ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  with_queue_and_dir(fifo: true) do |target, _target_dir|
    env = fail_request_env(dir, 'receive', 'receive_message', 2)
    status, output = run_shoryuken_sqs('mv', source, target, env: env)

    assert_equal(1, status.exitstatus, "mv must exit with 1, got: #{output}")
    assert_includes(
      output,
      "[FAIL] Could not receive more messages from #{source}: injected (Seahorse::Client::NetworkingError). " \
      'Moved 10 messages before the error',
      "got: #{output}"
    )
    refute(output.match?(BACKTRACE), "mv must not print a backtrace, got: #{output}")
    assert_equal(10, queue_size(target), 'the first round must be in the target')
    assert_equal({ visible: 15, in_flight: 0 }, queue_counts(source), 'the rest must stay in the source')
  end
end

# --- dump, the second receive fails ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: fail_request_env(dir, 'receive', 'receive_message', 2))

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  assert_includes(output, 'with 10 messages', "got: #{output}")
  assert_includes(
    output,
    "[FAIL] Stopped the dump of #{source}: injected (Seahorse::Client::NetworkingError). " \
    "The messages that were not deleted stay in #{source}",
    "got: #{output}"
  )
  refute(output.match?(BACKTRACE), "dump must not print a backtrace, got: #{output}")
  assert_equal(10, dump_lines(dir).size, 'the file must hold the completed round')
  assert_equal({ visible: 15, in_flight: 0 }, queue_counts(source), 'the rest must stay in the source')
end

# --- mv, the first receive fails: it raises as before ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  with_queue_and_dir(fifo: true) do |target, _target_dir|
    env = fail_request_env(dir, 'first_receive', 'receive_message', 1)
    status, output = run_shoryuken_sqs('mv', source, target, env: env)

    assert_equal(1, status.exitstatus, "mv must exit with 1, got: #{output}")
    refute(output.include?('Moved'), "mv must print no Moved line, got: #{output}")
    assert_equal({ visible: 25, in_flight: 0 }, queue_counts(source), 'every message must stay in the source')
  end
end

# --- dump, the second delete request fails ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  env = fail_request_env(dir, 'delete', 'delete_message_batch', 2)
  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: env)

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  assert_includes(output, 'with 20 messages', "got: #{output}")
  assert_includes(
    output,
    "[FAIL] Stopped the dump of #{source}: injected (Seahorse::Client::NetworkingError). " \
    "The messages that were not deleted stay in #{source}",
    "got: #{output}"
  )
  refute(output.match?(BACKTRACE), "dump must not print a backtrace, got: #{output}")
  assert_equal(20, dump_lines(dir).size, 'the file must hold both rounds')
end

# --- dump, the first delete request fails: the file keeps the round it saved ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies.first(15))

  env = fail_request_env(dir, 'delete', 'delete_message_batch', 1)
  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: env)

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  assert_includes(output, 'with 10 messages', "got: #{output}")
  assert_includes(
    output,
    "[FAIL] Stopped the dump of #{source}: injected (Seahorse::Client::NetworkingError). " \
    "The messages that were not deleted stay in #{source}",
    "got: #{output}"
  )
  refute(output.match?(BACKTRACE), "dump must not print a backtrace, got: #{output}")
  assert_equal(10, dump_lines(dir).size, 'the file must keep the round it saved')
  assert_equal({ visible: 5, in_flight: 10 }, queue_counts(source), 'the undeleted round must stay in flight')
end

# --- dump from a standard source whose delete request fails: it raises as before ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  3.times { |i| Shoryuken::Client.sqs.send_message(queue_url: queue_url(source), message_body: "message-#{i}") }

  env = fail_request_env(dir, 'delete', 'delete_message_batch', 1)
  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: env)

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  refute(output.include?('[FAIL] Stopped'), "a standard source must not print the rounds [FAIL] line, got: #{output}")
  assert_equal(3, dump_lines(dir).size, 'the file must hold the received messages')
  assert_equal(3, queue_size(source), 'no message may be deleted')
end

# --- dump, the write fails in a later round ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: fail_puts_env(dir, 13))

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  assert_includes(output, 'with 10 messages', "got: #{output}")
  assert_includes(output, '[FAIL] Stopped the dump', "got: #{output}")
  lines = dump_lines(dir)
  assert_equal(10, lines.size, 'the file must hold exactly the completed round')
  lines.each { |line| JSON.parse(line) }
  assert_equal(15, queue_size(source), 'the messages of the unfinished round must stay in the source')
end

# --- dump, the write fails in the first round ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies)

  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: fail_puts_env(dir, 3))

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  refute(output.include?('is empty'), "a failed first round must not print the empty line, got: #{output}")
  refute(output.include?('[FAIL] Stopped'), "a failed first round must not print the stopped line, got: #{output}")
  assert_equal([], Dir[File.join(dir, '*.jsonl')], 'a dump that fails in the first round must leave no dump file')
  assert_equal(25, queue_size(source), 'no message may be deleted')
end

# --- dump, the first receive fails: it raises as before ---
with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '60' }) do |source, dir|
  send_fifo(source, bodies.first(15))

  env = fail_request_env(dir, 'first_receive', 'receive_message', 1)
  status, output = run_shoryuken_sqs('dump', source, '-p', dir, env: env)

  assert_equal(1, status.exitstatus, "dump must exit with 1, got: #{output}")
  refute(output.include?('is empty'), "a failed first receive must not print the empty line, got: #{output}")
  refute(output.include?('[FAIL] Stopped'), "a failed first receive must not print the stopped line, got: #{output}")
  assert_equal([], Dir[File.join(dir, '*.jsonl')], 'a dump that fails on the first receive must leave no dump file')
  assert_equal({ visible: 15, in_flight: 0 }, queue_counts(source), 'every message must stay in the source')
end
