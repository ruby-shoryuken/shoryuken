# frozen_string_literal: true

# This spec tests that `shoryuken check`, `shoryuken sqs` and the daemonize
# check of `shoryuken start` print `[FAIL]` lines to stderr, not stdout, and keep
# exit status 1. The `[FAIL]` lines of `check`
# and `start` are red when stderr is a terminal, also with stdout redirected,
# but not with `NO_COLOR` set or `TERM=dumb`, and carry no color codes when
# stderr is redirected, also with stdout on a terminal.
#
# It used to print them to stdout.

setup_sqs

def assert_fail_on_stderr(name, status, stdout, stderr, message)
  assert_equal(1, status.exitstatus, "#{name} must exit 1, got: #{stdout}#{stderr}")
  assert_includes(stderr, "[FAIL] #{message}", "#{name}, stdout: #{stdout}")
  refute(stdout.include?('[FAIL]'), "#{name} must not print [FAIL] to stdout, got: #{stdout}")
end

def write_tty_stdout_wrapper(dir)
  wrapper = File.join(dir, 'tty_stdout.rb')
  File.write(wrapper, <<~RUBY)
    require 'pty'

    _master, slave = PTY.open
    $stdout.reopen(slave)
    load ARGV.shift
  RUBY
  wrapper
end

def write_tty_stderr_wrapper(dir)
  wrapper = File.join(dir, 'tty_stderr.rb')
  File.write(wrapper, <<~RUBY)
    require 'pty'

    master, slave = PTY.open
    $stderr.reopen(slave)
    at_exit { $stdout.write(master.read_nonblock(65_536)) }
    load ARGV.shift
  RUBY
  wrapper
end

def assert_terminal_stderr_colors(wrapper, queue)
  env = { 'TERM' => 'xterm', 'NO_COLOR' => '' }

  status, stdout, = run_ruby_script_until_exit(wrapper, SHORYUKEN_BIN, 'check', '-q', queue, env: env, split: true)
  assert_equal(1, status.exitstatus, "check must exit 1, got: #{stdout}")
  assert_includes(stdout, "\e[31m[FAIL] No worker supplied for #{queue}", 'a terminal stderr must be red')

  status, stdout, = run_ruby_script_until_exit(
    wrapper, SHORYUKEN_BIN, 'start', '-q', queue, '-c', '0', env: env, split: true
  )
  assert_equal(1, status.exitstatus, "start must exit 1, got: #{stdout}")
  assert_includes(stdout, "\e[31m[FAIL] ", 'a terminal stderr must be red')

  [{ 'TERM' => 'xterm', 'NO_COLOR' => '1' }, { 'TERM' => 'dumb', 'NO_COLOR' => '' }].each do |opt_out|
    status, stdout, = run_ruby_script_until_exit(wrapper, SHORYUKEN_BIN, 'check', '-q', queue, env: opt_out, split: true)
    assert_equal(1, status.exitstatus, "check must exit 1, got: #{stdout}")
    assert_includes(stdout, "[FAIL] No worker supplied for #{queue}", "#{opt_out}, got: #{stdout.inspect}")
    refute(stdout.include?("\e["), "#{opt_out} must turn color off, got: #{stdout.inspect}")
  end
end

with_queue_and_dir do |queue, dir|
  missing = "#{queue}-missing"

  status, stdout, stderr = run_shoryuken_command_until_exit('check', '-q', queue, split: true)
  assert_fail_on_stderr('check', status, stdout, stderr, "No worker supplied for #{queue}")

  status, stdout, stderr = run_shoryuken_command_until_exit('check', '-q', queue, '-d', split: true)
  assert_fail_on_stderr('check -d', status, stdout, stderr, "You should set a logfile if you're going to daemonize")

  status, stdout, stderr = run_shoryuken_until_exit('-q', queue, '-d', split: true)
  assert_fail_on_stderr('start -d', status, stdout, stderr, "You should set a logfile if you're going to daemonize")

  status, stdout, stderr = run_shoryuken_sqs('purge', missing, split: true)
  assert_fail_on_stderr('sqs purge', status, stdout, stderr, "The specified queue #{missing} does not exist")

  status, stdout, stderr = run_shoryuken_sqs('requeue', queue, File.join(dir, 'missing.jsonl'), split: true)
  assert_fail_on_stderr('sqs requeue', status, stdout, stderr, 'Path')

  wrapper = write_tty_stdout_wrapper(dir)

  status, stdout, stderr = run_ruby_script_until_exit(wrapper, SHORYUKEN_BIN, 'check', '-q', queue, split: true)
  assert_fail_on_stderr('check, stdout a tty', status, stdout, stderr, "No worker supplied for #{queue}")
  refute(stderr.include?("\e["), "a redirected stderr must have no color codes, got: #{stderr.inspect}")

  status, stdout, stderr = run_ruby_script_until_exit(wrapper, SHORYUKEN_BIN, 'start', '-q', queue, '-c', '0', split: true)
  assert_fail_on_stderr('start, stdout a tty', status, stdout, stderr, '')
  assert_includes(stderr, 'concurrency')
  refute(stderr.include?("\e["), "a redirected stderr must have no color codes, got: #{stderr.inspect}")

  assert_terminal_stderr_colors(write_tty_stderr_wrapper(dir), queue)
end
