# frozen_string_literal: true

# This spec tests that `shoryuken check` fails for a non-String key of
# `Shoryuken.default_worker_options`, and that `shoryuken start` logs the same problem as a warning and still
# boots. Workers read the default worker options with String keys.
#
# A Symbol key used to be ignored without a word: `Shoryuken.default_worker_options = { auto_delete: true }`
# never reached a worker, and its messages came back after each visibility timeout.

setup_sqs

def write_defaults_worker(dir, name, queue, defaults_write)
  worker_file = File.join(dir, "#{name}.rb")
  File.write(worker_file, <<~RUBY)
    #{defaults_write}

    class #{name}
      include Shoryuken::Worker
      shoryuken_options queue: '#{queue}'
      def perform(_sqs_msg, _body); end
    end
  RUBY
  worker_file
end

with_queue_and_dir do |queue, dir|
  # --- a Symbol key set with default_worker_options= ---
  worker_file = write_defaults_worker(
    dir, 'SymbolDefaultsWorker', queue, 'Shoryuken.default_worker_options = { auto_delete: true }'
  )

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', worker_file)
  assert_equal(1, status.exitstatus, "a Symbol default key must exit 1, got: #{output}")
  assert_includes(
    output,
    "[FAIL] Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key"
  )
  refute(output.include?('Configuration OK'), "got: #{output}")
  refute(output.include?('WARN'), "problems must be reported once, not also logged as warnings, got: #{output}")

  # --- the same key written into the defaults in place ---
  worker_file = write_defaults_worker(
    dir, 'InPlaceDefaultsWorker', queue, 'Shoryuken.default_worker_options[:auto_delete] = true'
  )

  status, output = run_shoryuken_until('-q', queue, '-r', worker_file) { |log| log.include?('Starting') }
  assert_includes(
    output,
    "WARN: Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key",
    "got: #{output}"
  )
  assert_includes(output, 'Starting', "start must keep booting, got: #{output}")
  assert(status.success?, "start must keep booting and stop cleanly, got: #{output}")

  # --- String keys are accepted ---
  worker_file = write_defaults_worker(
    dir, 'StringDefaultsWorker', queue, "Shoryuken.default_worker_options = { 'auto_delete' => true }"
  )

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', worker_file)
  assert_equal(0, status.exitstatus, "String default keys must exit 0, got: #{output}")
  assert_includes(output, 'Configuration OK')
end
