# frozen_string_literal: true

# This spec tests that `thread_priority` has one store: `Shoryuken.thread_priority=` sets the
# `thread_priority` option, so the config file value wins over one set in a Rails initializer, the contract
# checks a value set in Ruby, and a `-r` file still wins because it loads after validation.
#
# It used to store the Ruby value outside the options: an initializer's value won over the config file, the
# contract never saw it, and `shoryuken check` and `start` accepted a non-Integer.

setup_sqs

CHILD_ENV = { 'RUBYOPT' => '-rbundler/setup' }.freeze

def write_rails_app(dir)
  FileUtils.mkdir_p(File.join(dir, 'config', 'initializers'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'

    module ThreadPriorityApp
      class Application < Rails::Application
        config.root = '#{dir}'
        config.eager_load = false
        config.logger = Logger.new(nil)
      end
    end
  RUBY

  File.write(File.join(dir, 'config', 'environment.rb'), <<~RUBY)
    require_relative 'application'

    Rails.application.initialize!
  RUBY
end

def write_initializer(dir, body)
  File.write(File.join(dir, 'config', 'initializers', 'shoryuken_thread_priority.rb'), body)
end

def write_worker(dir, queue, priority = nil)
  boot_file = File.join(dir, 'boot.rb')
  setup = priority ? "Shoryuken.thread_priority = #{priority.inspect}\n" : ''
  File.write(boot_file, <<~RUBY)
    #{setup}class RailsThreadPriorityWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        puts "priority: \#{Shoryuken.thread_priority}"
      end
    end
  RUBY
  boot_file
end

def run_and_print_priority(dir, queue, config_file, boot_file)
  Shoryuken::Client.queues(queue).send_message(message_body: 'run')
  status, output = run_shoryuken_until(
    '-R', '-C', config_file, '-q', queue, '-r', boot_file, env: CHILD_ENV, chdir: dir
  ) { queue_size(queue) == 0 }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  output
end

def expect_rejected(dir, queue, config_file, boot_file)
  status, output = run_shoryuken_command_until_exit(
    'check', '-R', '-C', config_file, '-q', queue, '-r', boot_file, env: CHILD_ENV, chdir: dir
  )

  assert_equal(1, status.exitstatus, "check must exit 1, got: #{output}")
  assert_includes(output, '[FAIL] thread_priority needs to be an Integer', "got: #{output}")
  refute(output.include?('.rb:'), "check must not print a backtrace, got: #{output}")

  Shoryuken::Client.queues(queue).send_message(message_body: 'must not be processed')
  status, output = run_shoryuken_until_exit(
    '-R', '-C', config_file, '-q', queue, '-r', boot_file, env: CHILD_ENV, chdir: dir
  )

  assert_equal(1, status.exitstatus, "start must exit 1, got: #{output}")
  assert_includes(
    output,
    '[FAIL] thread_priority needs to be an Integer (Shoryuken::Errors::InvalidConfigurationError)',
    "got: #{output}"
  )
  refute(output.include?('.rb:'), "start must not print a backtrace, got: #{output}")
  assert_equal(1, queue_size(queue), 'the message must still be in the queue')
end

with_queue_and_dir do |queue, dir|
  write_rails_app(dir)
  boot_file = write_worker(dir, queue)
  config_file = File.join(dir, 'shoryuken.yml')

  # --- initializer 2, the config file sets 0: the file wins ---
  write_initializer(dir, 'Shoryuken.thread_priority = 2')
  File.write(config_file, "thread_priority: 0\n")
  output = run_and_print_priority(dir, queue, config_file, boot_file)
  assert_includes(output, 'priority: 0', "the config file value must win, got: #{output}")

  # --- initializer 2, no config file key: the initializer's value applies ---
  File.write(config_file, "concurrency: 2\n")
  output = run_and_print_priority(dir, queue, config_file, boot_file)
  assert_includes(output, 'priority: 2', "the initializer value must apply, got: #{output}")

  # --- -r file 2, the config file sets 0: -r loads after validation and wins unchecked ---
  write_initializer(dir, '')
  boot_file = write_worker(dir, queue, 2)
  File.write(config_file, "thread_priority: 0\n")
  output = run_and_print_priority(dir, queue, config_file, boot_file)
  assert_includes(output, 'priority: 2', "the -r value must win, got: #{output}")

  # --- initializer 'high': check and start fail on the contract ---
  write_initializer(dir, "Shoryuken.thread_priority = 'high'")
  boot_file = write_worker(dir, queue)
  File.write(config_file, "concurrency: 2\n")
  expect_rejected(dir, queue, config_file, boot_file)
end
