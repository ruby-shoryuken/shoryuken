# frozen_string_literal: true

# This spec tests that a logger set with `Shoryuken::Logging.logger=` in a `-r` file gets the server's log lines
# when the server starts with `-v`.
#
# It used to be ignored: `-v` read `Shoryuken.logger` to set its level before the `-r` files load and that read
# logger stayed cached, so the lines went to stdout and the custom file stayed empty.

setup_sqs

with_queue_and_dir do |queue, dir|
  custom_log = File.join(dir, 'custom.log')
  boot_file = File.join(dir, 'boot.rb')

  File.write(boot_file, <<~RUBY)
    Shoryuken::Logging.logger = Logger.new('#{custom_log}')

    class VerboseCustomLoggerWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('worker performed')
      end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'start')

  status, output = run_shoryuken_until('-v', '-q', queue, '-r', boot_file) do
    queue_size(queue) == 0
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")

  custom = File.read(custom_log)
  assert_includes(custom, 'Starting')
  assert_includes(custom, 'worker performed')
  assert_includes(custom, 'completed in:')

  refute(output.include?('Starting'), "the default logger must not get the launcher line: #{output}")
  refute(output.include?('worker performed'), "the default logger must not get the worker line: #{output}")
  refute(output.include?('completed in:'), "the default logger must not get the Timing line: #{output}")
end
