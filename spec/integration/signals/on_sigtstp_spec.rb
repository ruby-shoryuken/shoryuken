# frozen_string_literal: true

# This spec tests that TSTP quiets `shoryuken start`: it stops fetching in every group, and the process and its busy
# workers run on until TERM does the full stop.
#
# The quiet event fires on TSTP, once for two TSTPs. A job that runs longer than `timeout` still finishes and its
# message is deleted, the process stays healthy, and the messages sent after TSTP stay in their queues. The
# stop_callback, shutdown and stopped run only after TERM, and the process exits with status 0.
#
# It used to do the full stop on TSTP: the job was killed after `timeout`, and shutdown and stopped fired at once.

def write_quiet_workers(dir, queue, other_queue)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class QuietWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, body)
        File.write(File.join('#{dir}', 'started'), '')
        sleep 4
        Shoryuken.logger.info("performed: \#{body}, healthy: \#{Shoryuken.healthy?}")
      end
    end

    class OtherGroupWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{other_queue}', auto_delete: true

      def perform(_sqs_msg, body)
        Shoryuken.logger.info("performed: \#{body}")
      end
    end

    Shoryuken.add_group('other', 1)
    Shoryuken.add_queue('#{other_queue}', 1, 'other')

    Shoryuken.on_stop { Shoryuken.logger.info('lifecycle event: stop_callback') }

    %i[startup quiet shutdown stopped].each do |event|
      Shoryuken.on(event) { Shoryuken.logger.info("lifecycle event: \#{event}") }
    end
  RUBY
  boot_file
end

setup_sqs

with_queue_and_dir do |queue, dir|
  with_queue_and_dir do |other_queue, _dir|
    queues = [queue, other_queue]
    started = File.join(dir, 'started')
    boot_file = write_quiet_workers(dir, queue, other_queue)

    Shoryuken::Client.queues(queue).send_message(message_body: 'in flight')

    tstp_sent = false
    quiet_at = nil
    status, output = run_shoryuken_until('-q', queue, '-t', '1', '-r', boot_file, signal: 'TERM') do |log, pid|
      tstp_sent ||= File.exist?(started) && Process.kill('TSTP', pid)

      if !quiet_at && log.include?('lifecycle event: quiet')
        quiet_at = Time.now
        Process.kill('TSTP', pid)
        queues.each { |name| Shoryuken::Client.queues(name).send_message(message_body: 'after quiet') }
      end

      # Past the end of the job, and long enough for a still-polling fetcher to pick up the new messages
      quiet_at && Time.now - quiet_at > 6
    end

    assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
    assert_equal(2, output.scan('Received TSTP, will stop accepting new work').size, "got: #{output}")
    assert_includes(output, 'performed: in flight, healthy: true', "the busy worker must finish, got: #{output}")
    refute(output.include?('performed: after quiet'), "no new message must be processed after TSTP, got: #{output}")
    queues.each do |name|
      assert_equal({ visible: 1, in_flight: 0 }, queue_counts(name), 'only the message sent after TSTP must be left')
    end

    sequence = output.scan(/lifecycle event: (\w+)|(performed|Received TERM)/).map(&:compact).flatten
    assert_equal(
      ['startup', 'quiet', 'performed', 'Received TERM', 'stop_callback', 'shutdown', 'stopped'],
      sequence,
      "TSTP must fire only quiet and TERM must do the full stop, got: #{output}"
    )
  end
end
