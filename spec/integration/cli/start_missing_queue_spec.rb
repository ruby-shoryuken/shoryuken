# frozen_string_literal: true

# This spec tests that `shoryuken start` reports a queue that does not exist as exactly one `[FAIL]` line on
# stderr, with exit status 1 and no backtrace: `-q <missing>`, and a daemon without `-r`, which fails before it
# forks. The failed start removes its `-P` pidfile. An error that is not a wrong setting, a `NameError` in a
# `-r` file, keeps its backtrace.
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

  # --- an error that is not a wrong setting keeps its backtrace ---
  bad = File.join(dir, 'bad.rb')
  File.write(bad, "ThisQueueWorkerDoesNotExist\n")
  status, output = run_shoryuken_until_exit('-r', bad)
  assert_equal(1, status.exitstatus, "an error in a required file must exit 1, got: #{output}")
  assert_includes(output, 'bad.rb:', "an error in a required file must keep its backtrace, got: #{output}")
end
