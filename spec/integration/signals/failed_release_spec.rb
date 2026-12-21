# frozen_string_literal: true

# This spec tests that a hard stop logs a failed release of a killed worker's message and the stop goes on.
#
# A hard stop releases the messages of the workers it killed. When the release fails, Shoryuken logs the failure as
# an error, the process exits as a normal hard stop, and the message stays in flight until the queue's visibility
# timeout instead of becoming visible at once.

def write_worker(dir, queue, release_failure)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    #{release_failure}
    class StuckWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write(File.join('#{dir}', 'started'), '')
        sleep 60
      end
    end
  RUBY
  boot_file
end

setup_sqs

# --- the whole change_message_visibility_batch request fails ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |queue, dir|
  boot_file = write_worker(dir, queue, <<~RUBY)
    module FailingVisibilityBatch
      def change_message_visibility_batch(*)
        raise Seahorse::Client::NetworkingError.new(Errno::ECONNRESET.new, 'release request failed')
      end
    end

    Aws::SQS::Client.prepend(FailingVisibilityBatch)
  RUBY
  Shoryuken::Client.queues(queue).send_message(message_body: 'stuck')

  status, output = run_shoryuken_until('-q', queue, '-t', '1', '-r', boot_file, signal: 'TERM') do
    File.exist?(File.join(dir, 'started'))
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_includes(output, 'Killing 1 busy worker', "the worker must be killed at the shutdown timeout: #{output}")
  assert_includes(
    output,
    "Failed to release 1 messages of #{queue_url(queue)}: release request failed",
    "the failed release request must be logged as an error: #{output}"
  )

  assert_equal(
    { visible: 0, in_flight: 1 },
    queue_counts(queue),
    "the message must stay in flight after the failed release: #{output}"
  )
  Timeout.timeout(15) { sleep 0.5 until queue_counts(queue)[:visible] == 1 }
  assert_equal(
    0,
    queue_counts(queue)[:in_flight],
    "the message must be visible again after its visibility timeout: #{output}"
  )
end

# --- one entry of the batch fails with a code that is not a not-in-flight code ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |queue, dir|
  boot_file = write_worker(dir, queue, <<~RUBY)
    module FailingReleaseEntry
      def change_message_visibility_batch(params)
        failed = params[:entries].map do |entry|
          Aws::SQS::Types::BatchResultErrorEntry.new(
            id: entry[:id], sender_fault: false, code: 'InternalError', message: 'release entry failed'
          )
        end

        Aws::SQS::Types::ChangeMessageVisibilityBatchResult.new(successful: [], failed: failed)
      end
    end

    Aws::SQS::Client.prepend(FailingReleaseEntry)
  RUBY
  sent = Shoryuken::Client.queues(queue).send_message(message_body: 'stuck')

  status, output = run_shoryuken_until('-q', queue, '-t', '1', '-r', boot_file, signal: 'TERM') do
    File.exist?(File.join(dir, 'started'))
  end

  assert(
    status.success?,
    "the stop must go on after a failed release entry, got #{status.inspect}: #{output}"
  )
  assert_includes(output, 'Killing 1 busy worker', "the worker must be killed at the shutdown timeout: #{output}")
  assert_includes(
    output,
    "Failed to release message #{sent.message_id}: InternalError: release entry failed",
    "the failed release entry must be logged as an error: #{output}"
  )
end
