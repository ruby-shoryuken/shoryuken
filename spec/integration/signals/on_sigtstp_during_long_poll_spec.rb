# frozen_string_literal: true

# This spec tests that a message returned by a long poll in flight when TSTP arrives is not processed and is visible
# again at once, for single and batch workers.
#
# The process keeps running, so nothing else would return the message before the queue's visibility timeout.
#
# It used to process the message.

def write_long_poll_worker(dir, queue, batch:)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    Shoryuken.sqs_client_receive_message_opts = { wait_time_seconds: 10 }

    class LongPollWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true, batch: #{batch}

      def perform(_sqs_msg, body)
        Shoryuken.logger.info("performed: \#{body}")
      end
    end

    Shoryuken.on(:quiet) { Shoryuken.logger.info('lifecycle event: quiet') }
  RUBY
  boot_file
end

setup_sqs

[false, true].each do |batch|
  with_queue_and_dir(attributes: { 'VisibilityTimeout' => '60' }) do |queue, dir|
    boot_file = write_long_poll_worker(dir, queue, batch: batch)

    polling_at = nil
    tstp_sent = false
    sent_at = nil
    counts = nil
    _status, output = run_shoryuken_until('-q', queue, '-v', '-r', boot_file, signal: 'TERM') do |log, pid|
      polling_at ||= Time.now if log.include?("Looking for new messages in #{queue}")
      # The receive request starts right after the log line
      tstp_sent ||= polling_at && Time.now - polling_at > 1 && Process.kill('TSTP', pid)

      if !sent_at && log.include?('lifecycle event: quiet')
        Shoryuken::Client.queues(queue).send_message(message_body: 'late')
        sent_at = Time.now
      end

      counts ||= queue_counts(queue) if sent_at && Time.now - sent_at > 2
    end

    assert_includes(output, 'Found 1 messages', "batch: #{batch}: the long poll must return the message: #{output}")
    refute(output.include?('performed: '), "batch: #{batch}: the message must not be processed: #{output}")
    assert_equal({ visible: 1, in_flight: 0 }, counts, "batch: #{batch}: the message must be released before TERM: #{output}")
  end
end
