# frozen_string_literal: true

# This spec tests that `shoryuken start` reports a queue that does not exist as exactly one `[FAIL]` line on
# stderr, with exit status 1 and no backtrace: `-q <missing>`, and a daemon without `-r`, which fails before it
# forks. The failed start removes its `-P` pidfile. An error that is not the configured-queue check keeps its
# backtrace: a `NameError` in a `-r` file, and a `QueueNotFoundError` that a `-r` file or the `start_callback`
# raises for a queue it looks up.
#
# It used to print the raised `Shoryuken::Errors::QueueNotFoundError` with its backtrace.

setup_sqs

def assert_one_fail_line(missing, *args)
  status, stdout, stderr = run_shoryuken_until_exit(*args, split: true)

  assert_equal(1, status.exitstatus, "#{args.join(' ')} must exit 1, got: #{stdout}#{stderr}")
  assert_equal("[FAIL] The specified queue(s) #{missing} do not exist.\n", stderr, "got: #{stderr}")
  refute(stdout.include?('[FAIL]'), "the report must not go to stdout, got: #{stdout}")
end

with_queue_and_dir do |_queue, dir|
  missing = DT.uuid
  pidfile = File.join(dir, 'shoryuken.pid')
  logfile = File.join(dir, 'shoryuken.log')

  # --- the report is one stderr line, with nothing else ---
  assert_one_fail_line(missing, '-q', missing)

  # --- the failed start removes its pidfile ---
  status, output = run_shoryuken_until_exit('-q', missing, '-P', pidfile)
  assert_equal(1, status.exitstatus, "a missing queue must exit 1, got: #{output}")
  refute(File.exist?(pidfile), 'the failed start must remove its pidfile')

  # --- a daemon without -r fails before the fork ---
  assert_one_fail_line(missing, '-d', '-L', logfile, '-P', pidfile, '-q', missing)
  refute(File.exist?(pidfile), 'the daemon must fail before it writes the pidfile')
end

with_queue_and_dir do |_queue, dir|
  # --- a NameError in a required file keeps its backtrace ---
  bad = File.join(dir, 'bad.rb')
  File.write(bad, "ThisQueueWorkerDoesNotExist\n")
  status, output = run_shoryuken_until_exit('-r', bad)
  assert_equal(1, status.exitstatus, "an error in a required file must exit 1, got: #{output}")
  assert_includes(output, 'bad.rb:', "an error in a required file must keep its backtrace, got: #{output}")

  # --- a QueueNotFoundError that a required file raises for a queue it looks up keeps its backtrace ---
  lookup = File.join(dir, 'lookup.rb')
  File.write(lookup, "Shoryuken::Client.queues('#{DT.uuid}')\n")
  status, output = run_shoryuken_until_exit('-r', lookup)
  assert_equal(1, status.exitstatus, "a lookup in a required file must exit 1, got: #{output}")
  assert_includes(output, 'lookup.rb:', "a lookup in a required file must keep its backtrace, got: #{output}")
  refute(output.include?('[FAIL]'), "a lookup in a required file must not print [FAIL], got: #{output}")

  # --- a QueueNotFoundError that the start_callback raises for a queue it looks up keeps its backtrace ---
  callback = File.join(dir, 'callback.rb')
  File.write(callback, "Shoryuken.start_callback = -> { Shoryuken::Client.queues('#{DT.uuid}') }\n")
  status, output = run_shoryuken_until_exit('-r', callback)
  assert_equal(1, status.exitstatus, "a lookup in the start_callback must exit 1, got: #{output}")
  assert_includes(output, 'callback.rb:', "a lookup in the start_callback must keep its backtrace, got: #{output}")
  refute(output.include?('[FAIL]'), "a lookup in the start_callback must not print [FAIL], got: #{output}")
end
