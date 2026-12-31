# frozen_string_literal: true

# This spec tests that TERM after TSTP does the full stop with its `timeout`: a worker still busy after it is killed,
# and its message is visible again at once.
#
# TSTP fires only quiet and leaves the worker running. The TERM that follows fires shutdown and stopped, logs the kill
# and exits with status 0. Every lifecycle event fires exactly once.

setup_sqs

with_queue_and_dir(attributes: { 'VisibilityTimeout' => '60' }) do |queue, dir|
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class TstpThenTermWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('job started')
        sleep 60
      end
    end

    %i[startup quiet shutdown stopped].each do |event|
      Shoryuken.on(event) { Shoryuken.logger.info("lifecycle event: \#{event}") }
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'slow')

  tstp_sent = false
  quiet_at = nil
  status, output = run_shoryuken_until('-q', queue, '-t', '1', '-r', boot_file, signal: 'TERM') do |log, pid|
    tstp_sent ||= log.include?('job started') && Process.kill('TSTP', pid)
    quiet_at ||= Time.now if log.include?('lifecycle event: quiet')
    # Past the 1 s timeout, which must not run before TERM
    quiet_at && Time.now - quiet_at > 2
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_includes(output, 'Received TSTP, will stop accepting new work', "got: #{output}")

  assert_includes(output, 'Killing 1 busy worker after the 1s shutdown timeout', "got: #{output}")
  assert_equal({ visible: 1, in_flight: 0 }, queue_counts(queue), "the killed worker's message must be released: #{output}")

  sequence = output.scan(/lifecycle event: (\w+)|(Received TERM|Killing)/).map(&:compact).flatten
  assert_equal(
    ['startup', 'quiet', 'Received TERM', 'shutdown', 'Killing', 'stopped'],
    sequence,
    "only TERM must do the full stop, and every lifecycle event must fire once, got: #{output}"
  )
end
