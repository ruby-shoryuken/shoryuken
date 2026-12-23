# frozen_string_literal: true

# This spec tests that `shoryuken start` applies its loggers in the order they are set: the last writer wins.
#
# It used to be broken: `Shoryuken::Options#logger` cached the logger it first read, so with `-v` the logfile
# logger read to set the DEBUG level won and a `-r` file that set `Shoryuken::Logging.logger=` after it was
# ignored.
#
# A `-r` file that sets `Shoryuken::Logging.logger=` after `-L` wins, with and without `-v`: the launcher,
# worker and Timing lines go to its file, not to the `-L` logfile or stdout. With `-v -L` the logfile logger
# gets DEBUG and a debug line reaches the logfile.

setup_sqs

# --- -L then a -r file logger: the -r file is the last writer ---
with_queue_and_dir do |queue, dir|
  cli_log = File.join(dir, 'cli.log')
  custom_log = File.join(dir, 'custom.log')
  boot_file = File.join(dir, 'boot.rb')

  File.write(boot_file, <<~RUBY)
    Shoryuken::Logging.logger = Logger.new('#{custom_log}')

    class LogfileLastWriterWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('worker performed')
      end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'start')

  status, output = run_shoryuken_until('-L', cli_log, '-q', queue, '-r', boot_file) do
    queue_size(queue) == 0
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")

  custom = File.read(custom_log)
  assert_includes(custom, 'Starting')
  assert_includes(custom, 'worker performed')
  assert_includes(custom, 'completed in:')

  assert(File.exist?(cli_log), "the -L logfile must be opened, stdout: #{output}")
  cli = File.read(cli_log)
  refute(cli.include?('Starting'), "the -L logfile must not get the launcher line: #{cli}")
  refute(cli.include?('worker performed'), "the -L logfile must not get the worker line: #{cli}")
  refute(cli.include?('completed in:'), "the -L logfile must not get the Timing line: #{cli}")

  refute(output.include?('Starting'), "the default logger must not get the launcher line: #{output}")
  refute(output.include?('worker performed'), "the default logger must not get the worker line: #{output}")
  refute(output.include?('completed in:'), "the default logger must not get the Timing line: #{output}")
end

# --- -v -L then a -r file logger: the -r file is still the last writer ---
with_queue_and_dir do |queue, dir|
  cli_log = File.join(dir, 'cli.log')
  custom_log = File.join(dir, 'custom.log')
  boot_file = File.join(dir, 'boot.rb')

  File.write(boot_file, <<~RUBY)
    Shoryuken::Logging.logger = Logger.new('#{custom_log}')

    class VerboseLastWriterWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('worker performed')
      end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'start')

  status, output = run_shoryuken_until('-v', '-L', cli_log, '-q', queue, '-r', boot_file) do
    queue_size(queue) == 0
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")

  custom = File.read(custom_log)
  assert_includes(custom, 'Starting')
  assert_includes(custom, 'worker performed')
  assert_includes(custom, 'completed in:')

  assert(File.exist?(cli_log), "the -L logfile must be opened, stdout: #{output}")
  cli = File.read(cli_log)
  refute(cli.include?('Starting'), "the -L logfile must not get the launcher line: #{cli}")
  refute(cli.include?('worker performed'), "the -L logfile must not get the worker line: #{cli}")
  refute(cli.include?('completed in:'), "the -L logfile must not get the Timing line: #{cli}")

  refute(output.include?('Starting'), "the default logger must not get the launcher line: #{output}")
  refute(output.include?('worker performed'), "the default logger must not get the worker line: #{output}")
  refute(output.include?('completed in:'), "the default logger must not get the Timing line: #{output}")
end

# --- -v -L: the logfile logger gets DEBUG ---
with_queue_and_dir do |queue, dir|
  cli_log = File.join(dir, 'cli.log')
  boot_file = File.join(dir, 'boot.rb')

  File.write(boot_file, <<~RUBY)
    class VerboseLogfileWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.debug('worker debug')
      end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'start')

  status, output = run_shoryuken_until('-v', '-L', cli_log, '-q', queue, '-r', boot_file) do
    queue_size(queue) == 0
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")

  logfile = File.read(cli_log)
  assert_includes(logfile, 'Starting')
  assert_includes(logfile, 'worker debug')

  refute(output.include?('worker debug'), "the default logger must not get the debug line: #{output}")
end
