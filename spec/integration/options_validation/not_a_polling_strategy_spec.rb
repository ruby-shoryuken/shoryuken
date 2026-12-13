# frozen_string_literal: true

# This spec tests that `shoryuken check` and `shoryuken start` reject a
# `polling_strategy` that is not a polling strategy: a module (`Kernel`), a
# plain class, and the abstract `Shoryuken::Polling::BaseStrategy`, named in a
# config file or passed as a class from a `-r` file, globally or in a group.
#
# Both print `[FAIL]` with the key path and exit 1 without a backtrace; `start`
# exits before it processes the message waiting in the queue. A class that
# implements the strategy interface without inheriting `BaseStrategy` is a
# strategy: `check` accepts it and `start` processes with it.
#
# It used to pass `check` with "Configuration OK" and crash `start` with a
# backtrace when the launcher built the managers.

setup_sqs

MESSAGE = 'needs to be WeightedRoundRobin, StrictPriority or the name of a defined polling strategy class'

def write_config(dir, config)
  config_file = File.join(dir, "#{DT.uuid}.yml")
  File.write(config_file, config)
  config_file
end

def expect_check_rejected(dir, boot_file, config, key)
  status, output = run_shoryuken_command_until_exit('check', '-C', write_config(dir, config), '-r', boot_file)

  assert_equal(1, status.exitstatus, "check must exit 1, got: #{output}")
  assert_includes(output, '[FAIL]', "got: #{output}")
  assert_includes(output, key, "got: #{output}")
  assert_includes(output, MESSAGE, "got: #{output}")
  refute(output.include?('.rb:'), "check must not print a backtrace, got: #{output}")
end

def expect_start_rejected(dir, boot_file, config, key)
  status, stdout, stderr = run_shoryuken_until_exit('-C', write_config(dir, config), '-r', boot_file, split: true)

  assert_equal(1, status.exitstatus, "the process must fail to start, got: #{stdout}#{stderr}")
  assert_includes(stderr, '[FAIL]', "the error must go to stderr, got: #{stderr}, stdout: #{stdout}")
  assert_includes(stderr, 'Shoryuken::Errors::InvalidPollingStrategyError', "got: #{stderr}")
  refute(stderr.include?('.rb:'), "start must not print a backtrace, got: #{stderr}")
  assert_includes(stderr, key, "got: #{stderr}")
  assert_includes(stderr, MESSAGE, "got: #{stderr}")
  refute(stdout.include?('[FAIL]'), "the error must not go to stdout, got: #{stdout}")
  refute(stdout.include?('Starting'), "the process must not start, got: #{stdout}")
end

def expect_rejected(command, boot_file, key, *args)
  status, stdout, stderr = run_shoryuken_command_until_exit(command, *args, '-r', boot_file, split: true)

  assert_equal(1, status.exitstatus, "#{command} must exit 1, got: #{stdout}#{stderr}")
  assert_includes(stderr, '[FAIL]', "#{command} must report to stderr, got: #{stderr}, stdout: #{stdout}")
  assert_includes(stderr, key, "#{command}, got: #{stderr}")
  assert_includes(stderr, MESSAGE, "#{command}, got: #{stderr}")
  refute(stderr.include?('.rb:'), "#{command} must not print a backtrace, got: #{stderr}")
  refute(stdout.include?('[FAIL]'), "#{command} must not report to stdout, got: #{stdout}")
end

def write_boot_file(dir, queue, marker, setup = '')
  boot_file = File.join(dir, "#{DT.uuid}.rb")

  File.write(boot_file, <<~RUBY)
    class NotAStrategy; end

    class DuckStrategy
      def initialize(queues, _delay = nil)
        @queue = queues.first
      end

      def next_queue
        Shoryuken::Polling::QueueConfiguration.new(@queue, {})
      end

      def messages_found(_queue, _messages_found); end
    end

    #{setup}
    class NotAPollingStrategyWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{marker}', '')
      end
    end
  RUBY

  boot_file
end

with_queue_and_dir do |queue, dir|
  marker = File.join(dir, 'processed')
  boot_file = write_boot_file(dir, queue, marker)

  Shoryuken::Client.queues(queue).send_message(message_body: 'must not be processed')

  kernel = "polling_strategy: Kernel\nqueues:\n  - #{queue}\n"
  plain = "polling_strategy: NotAStrategy\nqueues:\n  - #{queue}\n"
  base = "polling_strategy: Shoryuken::Polling::BaseStrategy\nqueues:\n  - #{queue}\n"
  group = "groups:\n  custom:\n    polling_strategy: Kernel\n    queues:\n      - #{queue}\n"

  # --- check ---
  expect_check_rejected(dir, boot_file, kernel, 'polling_strategy')
  expect_check_rejected(dir, boot_file, plain, 'polling_strategy')
  expect_check_rejected(dir, boot_file, base, 'polling_strategy')
  expect_check_rejected(dir, boot_file, group, 'groups.custom.polling_strategy')

  # --- start ---
  expect_start_rejected(dir, boot_file, kernel, 'polling_strategy')
  expect_start_rejected(dir, boot_file, group, 'groups.custom.polling_strategy')

  refute(File.exist?(marker), 'no message must be processed')
  assert_equal(1, queue_size(queue), 'the message must still be in the queue')
end

with_queue_and_dir do |queue, dir|
  marker = File.join(dir, 'processed')

  Shoryuken::Client.queues(queue).send_message(message_body: 'must not be processed')

  global_boot = write_boot_file(dir, queue, marker, "Shoryuken.options[:polling_strategy] = NotAStrategy\n")
  group_boot = write_boot_file(
    dir,
    queue,
    marker,
    "Shoryuken.add_group('ruby_group', 1, polling_strategy: NotAStrategy)\n" \
    "Shoryuken.add_queue('#{queue}', 1, 'ruby_group')\n"
  )

  # --- check ---
  expect_rejected('check', global_boot, 'polling_strategy', '-q', queue)
  expect_rejected('check', group_boot, 'groups.ruby_group.polling_strategy')

  # --- start ---
  expect_rejected('start', global_boot, 'polling_strategy', '-q', queue)
  expect_rejected('start', group_boot, 'groups.ruby_group.polling_strategy')

  refute(File.exist?(marker), 'no message must be processed')
  assert_equal(1, queue_size(queue), 'the message must still be in the queue')
end

with_queue_and_dir do |queue, dir|
  marker = File.join(dir, 'processed')
  boot_file = write_boot_file(dir, queue, marker)

  Shoryuken::Client.queues(queue).send_message(message_body: 'must be processed')

  # --- the built-ins and a class that only implements the interface are strategies ---
  %w[WeightedRoundRobin StrictPriority DuckStrategy].each do |name|
    config_file = write_config(dir, "polling_strategy: #{name}\nqueues:\n  - #{queue}\n")
    status, output = run_shoryuken_command_until_exit('check', '-C', config_file, '-r', boot_file)

    assert_equal(0, status.exitstatus, "#{name} must be accepted, got: #{output}")
    assert_includes(output, 'Configuration OK')
  end

  config_file = write_config(dir, "polling_strategy: DuckStrategy\nqueues:\n  - #{queue}\n")
  status, output = run_shoryuken_until('-C', config_file, '-r', boot_file) { File.exist?(marker) }

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  assert(File.exist?(marker), "the message must be processed, got: #{output}")
  assert_equal(0, queue_size(queue), 'the message must be deleted')
end
