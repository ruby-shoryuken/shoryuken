# frozen_string_literal: true

# This spec tests that `shoryuken start -R -L <logfile>` writes the server's log lines to the logfile when a
# Rails initializer set `Shoryuken.logger` before it.
#
# It used to be lost: `Shoryuken::Options#logger` cached the logger it first read, so the initializer's logger
# won and `-L` was ignored: the lines went to the initializer's file, not to the logfile.

setup_sqs

def write_rails_app(dir, initializer_log)
  FileUtils.mkdir_p(File.join(dir, 'config', 'initializers'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'

    module LogfileLastWriterApp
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

  File.write(File.join(dir, 'config', 'initializers', 'shoryuken_logger.rb'), <<~RUBY)
    Shoryuken.logger = Logger.new('#{initializer_log}')
    Shoryuken.logger.info('initializer logger')
  RUBY
end

with_queue_and_dir do |queue, dir|
  initializer_log = File.join(dir, 'initializer.log')
  cli_log = File.join(dir, 'cli.log')
  write_rails_app(dir, initializer_log)

  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class RailsLogfileLastWriterWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('worker performed')
      end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'start')

  status, output = run_shoryuken_until(
    '-R', '-L', cli_log, '-q', queue, '-r', boot_file,
    env: { 'RUBYOPT' => '-rbundler/setup' }, chdir: dir
  ) { queue_size(queue) == 0 }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")

  assert(File.exist?(cli_log), "the -L logfile must be written, stdout: #{output}")
  logfile = File.read(cli_log)
  assert_includes(logfile, 'Starting')
  assert_includes(logfile, 'worker performed')
  assert_includes(logfile, 'completed in:')

  assert(File.exist?(initializer_log), "the initializer logger must be opened, stdout: #{output}")
  initializer = File.read(initializer_log)
  assert_includes(initializer, 'initializer logger')
  refute(initializer.include?('Starting'), "the initializer logger must not get the launcher line: #{initializer}")
  refute(
    initializer.include?('worker performed'),
    "the initializer logger must not get the worker line: #{initializer}"
  )

  refute(output.include?('Starting'), "the log must not go to stdout, got: #{output}")
  refute(output.include?('worker performed'), "the log must not go to stdout, got: #{output}")
  refute(output.include?('completed in:'), "the log must not go to stdout, got: #{output}")
end
