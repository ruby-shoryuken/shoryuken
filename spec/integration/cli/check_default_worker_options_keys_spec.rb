# frozen_string_literal: true

# This spec tests that `shoryuken check` and `shoryuken start` fail for a non-String key of
# `Shoryuken.default_worker_options`. Workers read the default worker options with String keys.
#
# It used to pass `check` with "Configuration OK" and boot: a Symbol key was ignored without a word,
# `Shoryuken.default_worker_options[:auto_delete] = true` never reached a worker, and its messages
# came back after each visibility timeout.

setup_sqs

MESSAGE = "Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key"

def write_defaults_worker(dir, name, queue, marker, defaults_write)
  worker_file = File.join(dir, "#{name}.rb")
  File.write(worker_file, <<~RUBY)
    #{defaults_write}

    class #{name}
      include Shoryuken::Worker
      shoryuken_options queue: '#{queue}'

      def perform(_sqs_msg, _body)
        File.write('#{marker}', '')
      end
    end
  RUBY
  worker_file
end

with_queue_and_dir do |queue, dir|
  marker = File.join(dir, 'processed')
  Shoryuken::Client.queues(queue).send_message(message_body: 'must not be processed')

  # --- a Symbol key set with default_worker_options= ---
  set_file = write_defaults_worker(
    dir, 'SetDefaultsWorker', queue, marker, 'Shoryuken.default_worker_options = { auto_delete: true }'
  )

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', set_file)
  assert_equal(1, status.exitstatus, "a Symbol default key must exit 1, got: #{output}")
  assert_includes(output, "[FAIL] #{MESSAGE}", "got: #{output}")
  refute(output.include?('Configuration OK'), "got: #{output}")
  refute(output.include?('.rb:'), "check must not print a backtrace, got: #{output}")

  # --- the same key written into the defaults in place ---
  in_place_file = write_defaults_worker(
    dir, 'InPlaceDefaultsWorker', queue, marker, 'Shoryuken.default_worker_options[:auto_delete] = true'
  )

  status, stdout, stderr = run_shoryuken_until_exit('-q', queue, '-r', in_place_file, split: true)
  assert_equal(1, status.exitstatus, "start must fail to boot, got: #{stdout}#{stderr}")
  assert_includes(stderr, "[FAIL] #{MESSAGE}", "the error must go to stderr, got: #{stderr}")
  assert_includes(stderr, 'Shoryuken::Errors::InvalidConfigurationError', "got: #{stderr}")
  refute(stderr.include?('.rb:'), "start must not print a backtrace, got: #{stderr}")
  refute(stdout.include?('Starting'), "the process must not start, got: #{stdout}")
  refute(File.exist?(marker), 'no message must be processed')
  assert_equal(1, queue_size(queue), 'the message must still be in the queue')

  # --- String keys are accepted ---
  string_file = write_defaults_worker(
    dir, 'StringDefaultsWorker', queue, marker, "Shoryuken.default_worker_options = { 'auto_delete' => true }"
  )

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', string_file)
  assert_equal(0, status.exitstatus, "String default keys must exit 0, got: #{output}")
  assert_includes(output, 'Configuration OK')
end
