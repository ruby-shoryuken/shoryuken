# frozen_string_literal: true

# This spec tests when a worker takes its copy of Shoryuken.default_worker_options.
#
# A worker that calls shoryuken_options copies the defaults at that moment: a default merged in
# before the copy reaches the worker, one merged in after does not. A subclass that does not call
# shoryuken_options uses the parent's copy, not the later defaults. `shoryuken check` does not
# report an unknown key of the defaults, but an invalid body_parser among them fails the check
# when a worker loads.

setup_sqs

def wait_until_visible(queue)
  Timeout.timeout(10) { sleep 0.1 until queue_counts(queue) == { visible: 1, in_flight: 0 } }
rescue Timeout::Error
  raise IntegrationsHelper::TestFailure, "the message must come back after the visibility timeout: #{queue_counts(queue)}"
end

# --- a default merged before the worker class loads reaches it ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |queue, dir|
  boot_file = File.join(dir, 'defaults_before_load.rb')
  File.write(boot_file, <<~RUBY)
    Shoryuken.default_worker_options.merge!('auto_delete' => true)

    class DefaultsBeforeLoadWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}'

      def perform(_sqs_msg, _body); end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'before')

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) { |log, _pid| log.include?('completed in: ') }

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal(0, queue_size(queue), 'the processed message must be deleted')
end

# --- a default merged after the worker class loads does not reach it ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |queue, dir|
  boot_file = File.join(dir, 'defaults_after_load.rb')
  File.write(boot_file, <<~RUBY)
    class DefaultsAfterLoadWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}'

      def perform(_sqs_msg, _body); end
    end

    Shoryuken.default_worker_options.merge!('auto_delete' => true)
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'after')

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) { |log, _pid| log.include?('completed in: ') }

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal({ visible: 0, in_flight: 1 }, queue_counts(queue), 'the processed message must stay in flight')
  wait_until_visible(queue)
end

# --- a subclass without its own shoryuken_options uses the parent's copy ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |parent_queue, dir|
  with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |sub_queue, _sub_dir|
    boot_file = File.join(dir, 'subclass_defaults.rb')
    File.write(boot_file, <<~RUBY)
      class DefaultsSubParentWorker
        include Shoryuken::Worker

        shoryuken_options queue: '#{parent_queue}'

        def perform(_sqs_msg, _body); end
      end

      Shoryuken.default_worker_options.merge!('auto_delete' => true)

      # the subclass is defined after the merge so the later defaults differ from the parent's copy
      class DefaultsSubWorker < DefaultsSubParentWorker; end

      Shoryuken.register_worker('#{sub_queue}', DefaultsSubWorker)
    RUBY

    Shoryuken::Client.queues(sub_queue).send_message(message_body: 'subclass')

    status, output = run_shoryuken_until('-q', parent_queue, sub_queue, '-r', boot_file) do |log, _pid|
      log.include?('completed in: ')
    end

    assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
    assert_equal(
      { visible: 0, in_flight: 1 }, queue_counts(sub_queue),
      'the subclass must keep the parent copy without auto_delete, not the later default'
    )
    wait_until_visible(sub_queue)
  end
end

# --- check ignores an unknown default key but fails on an invalid default body_parser ---
with_queue_and_dir do |queue, dir|
  unknown_file = File.join(dir, 'unknown_default_key.rb')
  File.write(unknown_file, <<~RUBY)
    Shoryuken.default_worker_options.merge!('no_such_option' => 1)

    class UnknownDefaultKeyWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}'

      def perform(_sqs_msg, _body); end
    end
  RUBY

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', unknown_file)
  assert_equal(0, status.exitstatus, "an unknown default key must not fail check, got: #{output}")
  assert_includes(output, 'Configuration OK')
  refute(output.include?('no_such_option'), "check must not report the unknown default key, got: #{output}")

  parser_file = File.join(dir, 'bad_default_parser.rb')
  File.write(parser_file, <<~RUBY)
    Shoryuken.default_worker_options.merge!('body_parser' => :JSON)

    class BadDefaultParserWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}'

      def perform(_sqs_msg, _body); end
    end
  RUBY

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', parser_file)
  assert_equal(1, status.exitstatus, "an invalid default body_parser must fail check, got: #{output}")
  assert_includes(
    output,
    '[FAIL] BadDefaultParserWorker.body_parser needs to be nil, :json, :text, a Proc or an object ' \
    'that responds to parse or load',
    "got: #{output}"
  )
  refute(output.include?('Configuration OK'), "got: #{output}")
  refute(output.include?('.rb:'), "check must not print a backtrace, got: #{output}")
end
