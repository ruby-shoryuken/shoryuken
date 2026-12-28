# frozen_string_literal: true

# This spec tests that `shoryuken start` reports queues that do not exist as one `[FAIL]` line naming them on
# stderr and exits with status 1, without a backtrace: `-q <missing>`, `-q <missing> <existing>`, two missing
# queues, and a missing queue from a `-C` config file. A daemon without `-r` fails the same way before it forks.
# An error that is not a wrong setting, a `NameError` in a `-r` file, keeps its backtrace.
#
# It used to print the raised `Shoryuken::Errors::QueueNotFoundError` with its backtrace.

setup_sqs

def assert_one_fail_line(expected, *args)
  status, stdout, stderr = run_shoryuken_until_exit(*args, split: true)

  assert_equal(1, status.exitstatus, "#{args.join(' ')} must exit 1, got: #{stdout}#{stderr}")
  assert_equal("[FAIL] The specified queue(s) #{expected} do not exist.\n", stderr, "got: #{stderr}")
  refute(stdout.include?('[FAIL]'), "the report must not go to stdout, got: #{stdout}")
end

with_queue_and_dir do |queue, dir|
  missing = DT.uuid
  pidfile = File.join(dir, 'shoryuken.pid')
  logfile = File.join(dir, 'shoryuken.log')

  # --- -q with one missing queue ---
  assert_one_fail_line(missing, '-q', missing)

  # --- only the missing queue of a -q list is named ---
  assert_one_fail_line(missing, '-q', missing, queue)

  # --- two missing queues share one line ---
  second = DT.uuid
  assert_one_fail_line("#{missing}, #{second}", '-q', missing, second)

  # --- a missing queue from the config file ---
  config = File.join(dir, 'shoryuken.yml')
  File.write(config, "queues:\n  - #{missing}\n")
  assert_one_fail_line(missing, '-C', config)

  # --- the failed start removes its pidfile ---
  status, output = run_shoryuken_until_exit('-q', missing, '-P', pidfile)
  assert_equal(1, status.exitstatus, "a missing queue must exit 1, got: #{output}")
  refute(File.exist?(pidfile), 'the failed start must remove its pidfile')

  # --- a daemon without -r fails before the fork ---
  status, stdout, stderr = run_shoryuken_until_exit('-d', '-L', logfile, '-P', pidfile, '-q', missing, split: true)
  assert_equal(1, status.exitstatus, "a daemon without -r must exit 1, got: #{stdout}#{stderr}")
  assert_equal("[FAIL] The specified queue(s) #{missing} do not exist.\n", stderr, "got: #{stderr}")
  refute(File.exist?(pidfile), 'the daemon must fail before it writes the pidfile')

  # --- an error that is not a wrong setting keeps its backtrace ---
  bad = File.join(dir, 'bad.rb')
  File.write(bad, "ThisQueueWorkerDoesNotExist\n")
  status, output = run_shoryuken_until_exit('-r', bad)
  assert_equal(1, status.exitstatus, "an error in a required file must exit 1, got: #{output}")
  assert_includes(output, 'bad.rb:', "an error in a required file must keep its backtrace, got: #{output}")
end
