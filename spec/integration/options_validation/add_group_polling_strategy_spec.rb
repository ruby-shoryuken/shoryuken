# frozen_string_literal: true

# This spec tests that `shoryuken check` and `shoryuken start` reject a
# polling strategy name passed to `Shoryuken.add_group` in a `-r` file when it
# resolves to no strategy, and accept a defined one.
#
# Both print `[FAIL]` to stderr with the group's key path and exit 1 without a
# backtrace; `start` exits before it processes the message waiting in the
# queue.
#
# It used to pass `check` with "Configuration OK"; `start` failed without the
# key path when the launcher built the managers.

setup_sqs

MESSAGE = 'needs to be WeightedRoundRobin, StrictPriority or the name of a defined polling strategy class'

def write_boot_file(dir, queue, marker, strategy)
  boot_file = File.join(dir, "#{DT.uuid}.rb")
  File.write(boot_file, <<~RUBY)
    Shoryuken.add_group('ruby_group', 1, polling_strategy: '#{strategy}')
    Shoryuken.add_queue('#{queue}', 1, 'ruby_group')

    class AddGroupStrategyWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{marker}', '')
      end
    end
  RUBY
  boot_file
end

def expect_rejected(command, boot_file)
  status, stdout, stderr = run_shoryuken_command_until_exit(command, '-r', boot_file, split: true)

  assert_equal(1, status.exitstatus, "#{command} must exit 1, got: #{stdout}#{stderr}")
  assert_includes(stderr, '[FAIL]', "#{command} must report to stderr, got: #{stderr}, stdout: #{stdout}")
  assert_includes(stderr, 'groups.ruby_group.polling_strategy', "#{command}, got: #{stderr}")
  assert_includes(stderr, MESSAGE, "#{command}, got: #{stderr}")
  refute(stderr.include?('.rb:'), "#{command} must not print a backtrace, got: #{stderr}")
  refute(stdout.include?('[FAIL]'), "#{command} must not report to stdout, got: #{stdout}")
end

with_queue_and_dir do |queue, dir|
  marker = File.join(dir, 'processed')

  Shoryuken::Client.queues(queue).send_message(message_body: 'must not be processed')

  boot_file = write_boot_file(dir, queue, marker, 'NoSuchStrategy')
  expect_rejected('check', boot_file)
  expect_rejected('start', boot_file)

  refute(File.exist?(marker), 'no message must be processed')
  assert_equal(1, queue_size(queue), 'the message must still be in the queue')

  boot_file = write_boot_file(dir, queue, marker, 'StrictPriority')
  status, output = run_shoryuken_command_until_exit('check', '-r', boot_file)

  assert_equal(0, status.exitstatus, "a defined strategy must be accepted, got: #{output}")
  assert_includes(output, 'Configuration OK')
end
