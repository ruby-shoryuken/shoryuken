# frozen_string_literal: true

# This spec tests that a USR1 sent after a TSTP stops `shoryuken start` gracefully and exits with status 0.
#
# TSTP fires quiet, and USR1 fires shutdown and stopped without firing quiet again.

setup_sqs

with_queue_and_dir do |queue, dir|
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class TstpThenUsr1Worker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body); end
    end

    %i[startup quiet shutdown stopped].each do |event|
      Shoryuken.on(event) { Shoryuken.logger.info("lifecycle event: \#{event}") }
    end
  RUBY

  tstp_sent = false
  status, output = run_shoryuken_until('-q', queue, '-r', boot_file, signal: 'USR1', timeout: 10) do |log, pid|
    tstp_sent ||= log.include?('lifecycle event: startup') && Process.kill('TSTP', pid)
    log.include?('lifecycle event: quiet')
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")

  sequence = output.scan(/lifecycle event: (\w+)|(Received USR1)/).map(&:compact).flatten
  assert_equal(
    ['startup', 'quiet', 'Received USR1', 'shutdown', 'stopped'],
    sequence,
    "only USR1 must stop the process, and every lifecycle event must fire once, got: #{output}"
  )
end
