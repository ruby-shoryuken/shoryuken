# frozen_string_literal: true

# This spec tests Queue#send_messages with client middleware: when no entry yields, no SendMessageBatch request is
# sent and the result is empty. Entries the middleware grows over the 1 MiB batch limit go out in more requests and
# all arrive. When a later request raises, its entries are reported in failed and logged while the requests around
# it are still sent; a raise in the first request reaches the caller.

setup_sqs

SKIP_QUEUE = DT.queues[0]
SPLIT_QUEUE = DT.queues[1]
FAILED_QUEUE = DT.queues[2]
RAISED_QUEUE = DT.queues[3]

# Records the entry ids of every SendMessageBatch request and raises on the requests whose call number is marked
module SendBatchSpy
  def send_message_batch(params = {}, options = {})
    DT[:batch_ids] << params[:entries].map { |entry| entry[:id] }

    if DT[:fail_send_at].include?(DT[:batch_ids].size)
      raise Seahorse::Client::NetworkingError.new(Errno::ECONNRESET.new, 'injected')
    end

    super
  end
end

Aws::SQS::Client.prepend(SendBatchSpy)

class SkipAllMiddleware
  def call(_options); end
end

# Adds a 300 KB attribute: three grown entries fit in one request, the fourth crosses the 1 MiB batch limit
class GrowMiddleware
  def call(options)
    (options[:message_attributes] ||= {})['payload'] = { string_value: 'x' * 300_000, data_type: 'String' }
    yield
  end
end

def receive_bodies(queue_name)
  bodies = []

  10.times do
    messages = Shoryuken::Client.sqs.receive_message(
      queue_url: queue_url(queue_name),
      max_number_of_messages: 10,
      wait_time_seconds: 1
    ).messages
    break if messages.empty?

    bodies.concat(messages.map(&:body))
  end

  bodies
end

[SKIP_QUEUE, SPLIT_QUEUE, FAILED_QUEUE, RAISED_QUEUE].each { |name| create_test_queue(name) }

# --- no entry yields ---

Shoryuken.configure_client do |config|
  config.client_middleware.add(SkipAllMiddleware)
end

sends = DT[:batch_ids].size
response = Shoryuken::Client.queues(SKIP_QUEUE).send_messages(%w[one two three])

assert_equal(0, DT[:batch_ids].size - sends, 'no request must be sent when no middleware yields')
assert_equal([], response.successful)
assert_equal([], response.failed)
assert_equal(0, queue_size(SKIP_QUEUE))

# --- the middleware grows the entries over the batch limit ---

Shoryuken.configure_client do |config|
  config.client_middleware.remove(SkipAllMiddleware)
  config.client_middleware.add(GrowMiddleware)
end

sends = DT[:batch_ids].size
response = Shoryuken::Client.queues(SPLIT_QUEUE).send_messages(Array.new(5) { |i| "message-#{i}" })

assert_equal([%w[0 1 2], %w[3 4]], DT[:batch_ids][sends..], 'the grown entries must go out in two requests')
assert_equal(%w[0 1 2 3 4], response.successful.map(&:id).sort)
assert_equal([], response.failed)
assert_equal(%w[message-0 message-1 message-2 message-3 message-4], receive_bodies(SPLIT_QUEUE).sort)

# --- a later request raises ---

log = StringIO.new
Shoryuken.logger = Logger.new(log)

DT[:fail_send_at] << DT[:batch_ids].size + 2

sends = DT[:batch_ids].size
response = Shoryuken::Client.queues(FAILED_QUEUE).send_messages(Array.new(8) { |i| "message-#{i}" })

assert_equal(
  [%w[0 1 2], %w[3 4 5], %w[6 7]],
  DT[:batch_ids][sends..],
  'the request after the failed one must still be sent'
)
assert_equal(%w[3 4 5], response.failed.map(&:id).sort)
assert_equal(%w[0 1 2 6 7], response.successful.map(&:id).sort)

response.failed.each do |failure|
  assert_equal('Seahorse::Client::NetworkingError', failure.code)
  assert_equal('injected', failure.message)
  refute(failure.sender_fault)
end

assert_equal(%w[message-0 message-1 message-2 message-6 message-7], receive_bodies(FAILED_QUEUE).sort)

errors = log.string.lines.grep(/\AE, .* ERROR -- : Could not send /)
assert_equal(3, errors.size, "one error line per failed entry, got:\n#{log.string}")

response.failed.each do |failure|
  line = "Could not send #{failure.id}, code: '#{failure.code}', message: '#{failure.message}', " \
         "sender_fault: #{failure.sender_fault}"

  assert(errors.any? { |error| error.chomp.end_with?(line) }, "missing error line: #{line}")
end

refute(log.string.include?('Could not send 0'), 'the sent entries must not be logged as failed')

# --- the first request raises ---

DT[:fail_send_at] << DT[:batch_ids].size + 1

sends = DT[:batch_ids].size
error = raised_error(Seahorse::Client::NetworkingError) do
  Shoryuken::Client.queues(RAISED_QUEUE).send_messages(Array.new(5) { |i| "message-#{i}" })
end

assert(error, 'a raise in the first request must reach the caller')
assert_equal(1, DT[:batch_ids].size - sends, 'the second request must not be attempted after the first raised')
assert_equal(0, queue_size(RAISED_QUEUE))

[SKIP_QUEUE, SPLIT_QUEUE, FAILED_QUEUE, RAISED_QUEUE].each { |name| delete_test_queue(name) }
