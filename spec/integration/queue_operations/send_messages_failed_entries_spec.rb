# frozen_string_literal: true

# This spec tests that Queue#send_messages logs one error per batch entry SQS rejects and returns the response with
# those entries in failed, with and without client middleware.
# It used to return the failed entries without logging them.
#
# The FIFO queue has ContentBasedDeduplication off and Shoryuken.fifo_message_deduplication is false, so SQS rejects
# the entries sent without a message_deduplication_id.

setup_sqs

Shoryuken.fifo_message_deduplication = false

class PassThroughMiddleware
  def call(_options)
    DT[:middleware_calls] << true
    yield
  end
end

def assert_failed_entries_logged
  log = StringIO.new
  Shoryuken.logger = Logger.new(log)

  with_queue_and_dir(fifo: true, attributes: { 'ContentBasedDeduplication' => 'false' }) do |queue, _dir|
    response = Shoryuken::Client.queues(queue).send_messages(
      entries: [
        { id: 'no-dedup-a', message_body: 'body-a' },
        { id: 'sent', message_body: 'body-b', message_deduplication_id: 'dedup-b' },
        { id: 'no-dedup-c', message_body: 'body-c' }
      ]
    )

    assert_equal(%w[no-dedup-a no-dedup-c], response.failed.map(&:id).sort)
    assert_equal(%w[sent], response.successful.map(&:id))
    assert_equal(1, queue_size(queue))

    errors = log.string.lines.grep(/\AE, .* ERROR -- : Could not send /)

    assert_equal(2, errors.size, "one error line per failed entry, got:\n#{log.string}")

    response.failed.each do |failure|
      line = "Could not send #{failure.id}, code: '#{failure.code}', message: '#{failure.message}', " \
             "sender_fault: #{failure.sender_fault}"

      assert(errors.any? { |error| error.chomp.end_with?(line) }, "missing error line: #{line}")
    end

    refute(log.string.include?('Could not send sent'), 'the sent entry should not be logged as failed')
  end
end

# --- without client middleware ---

assert_failed_entries_logged

# --- with client middleware ---

Shoryuken.configure_client do |config|
  config.client_middleware.add(PassThroughMiddleware)
end

assert_failed_entries_logged

assert_equal(3, DT[:middleware_calls].size)
