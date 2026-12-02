# frozen_string_literal: true

# This spec tests that `shoryuken check` and `shoryuken sqs` print `[FAIL]` lines
# to stderr, not stdout, and keep exit status 1.
#
# It used to print them to stdout.

setup_sqs

def assert_fail_on_stderr(name, status, stdout, stderr, message)
  assert_equal(1, status.exitstatus, "#{name} must exit 1, got: #{stdout}#{stderr}")
  assert_includes(stderr, "[FAIL] #{message}", "#{name}, stdout: #{stdout}")
  refute(stdout.include?('[FAIL]'), "#{name} must not print [FAIL] to stdout, got: #{stdout}")
end

with_queue_and_dir do |queue, dir|
  missing = "#{queue}-missing"

  status, stdout, stderr = run_shoryuken_command_until_exit('check', '-q', queue, split: true)
  assert_fail_on_stderr('check', status, stdout, stderr, "No worker supplied for #{queue}")

  status, stdout, stderr = run_shoryuken_command_until_exit('check', '-q', queue, '-d', split: true)
  assert_fail_on_stderr('check -d', status, stdout, stderr, "You should set a logfile if you're going to daemonize")

  status, stdout, stderr = run_shoryuken_sqs('purge', missing, split: true)
  assert_fail_on_stderr('sqs purge', status, stdout, stderr, "The specified queue #{missing} does not exist")

  status, stdout, stderr = run_shoryuken_sqs('requeue', queue, File.join(dir, 'missing.jsonl'), split: true)
  assert_fail_on_stderr('sqs requeue', status, stdout, stderr, 'Path')
end
