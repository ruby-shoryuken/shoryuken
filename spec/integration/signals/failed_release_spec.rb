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

      def perform(sqs_msg, _body)
        File.write(File.join('#{dir}', sqs_msg.message_id), sqs_msg.receipt_handle)
        sleep 60
      end
    end
  RUBY
  boot_file
end

setup_sqs

# --- the whole change_message_visibility_batch request fails ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |queue, dir|
  sent = Shoryuken::Client.queues(queue).send_message(message_body: 'stuck')
  boot_file = write_worker(dir, queue, <<~RUBY)
    module FailingVisibilityBatch
      def change_message_visibility_batch(*)
        raise Seahorse::Client::NetworkingError.new(Errno::ECONNRESET.new, 'release request failed')
      end
    end

    Aws::SQS::Client.prepend(FailingVisibilityBatch)
  RUBY

  status, output = run_shoryuken_until('-q', queue, '-t', '1', '-r', boot_file, signal: 'TERM') do
    File.exist?(File.join(dir, sent.message_id))
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_includes(output, 'Killing 1 busy worker', "the worker must be killed at the shutdown timeout: #{output}")
  assert_includes(
    output,
    "ERROR: Failed to release 1 messages of #{queue_url(queue)}: release request failed",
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

# --- two entries of a three-entry batch fail with a code that is not a not-in-flight code ---
with_queue_and_dir(attributes: { 'VisibilityTimeout' => '5' }) do |queue, dir|
  sent_ids = Array.new(3) { |i| Shoryuken::Client.queues(queue).send_message(message_body: "stuck-#{i}").message_id }
  boot_file = write_worker(dir, queue, <<~RUBY)
    module PartialFailingReleaseEntry
      def change_message_visibility_batch(params)
        released, failing = params[:entries].partition { |entry| entry[:id] == '0' }
        result = super(params.merge(entries: released))
        File.open(File.join('#{dir}', 'failed_handles'), 'a') do |file|
          failing.each { |entry| file.puts(entry[:receipt_handle]) }
        end

        failed = failing.map do |entry|
          Aws::SQS::Types::BatchResultErrorEntry.new(
            id: entry[:id], sender_fault: false, code: 'InternalError', message: 'release entry failed'
          )
        end

        Aws::SQS::Types::ChangeMessageVisibilityBatchResult.new(successful: result.successful, failed: failed)
      end
    end

    Aws::SQS::Client.prepend(PartialFailingReleaseEntry)
  RUBY

  status, output = run_shoryuken_until('-q', queue, '-c', '3', '-t', '1', '-r', boot_file, signal: 'TERM') do
    sent_ids.all? { |id| File.exist?(File.join(dir, id)) }
  end

  assert(status.success?, "the stop must go on after failed release entries, got #{status.inspect}: #{output}")
  assert_includes(output, 'Killing 3 busy workers', "the workers must be killed at the shutdown timeout: #{output}")

  failed_handles = File.readlines(File.join(dir, 'failed_handles'), chomp: true)
  assert_equal(2, failed_handles.size, "two entries must have failed: #{output}")
  ids_by_handle = sent_ids.to_h { |id| [File.read(File.join(dir, id)), id] }
  failed_ids = failed_handles.map { |handle| ids_by_handle.fetch(handle) }
  released_ids = sent_ids - failed_ids
  assert_equal(1, released_ids.size, "one entry must have been released: #{output}")

  failed_ids.each do |id|
    assert_includes(
      output,
      "ERROR: Failed to release message #{id}: InternalError: release entry failed",
      "the failed release entry for #{id} must be logged as an error: #{output}"
    )
  end
  refute(
    output.include?("Failed to release message #{released_ids.first}"),
    "the released message #{released_ids.first} must not appear in a release error: #{output}"
  )

  assert_equal(
    { visible: 1, in_flight: 2 },
    queue_counts(queue),
    "the released message must be visible and the two failed ones must stay in flight: #{output}"
  )
end
