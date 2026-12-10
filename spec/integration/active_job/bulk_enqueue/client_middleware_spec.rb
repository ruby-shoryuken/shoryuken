# frozen_string_literal: true

# This spec tests that perform_all_later runs the client middleware for each job of its SQS batches. Attributes a
# middleware adds reach the worker, and a job whose middleware does not yield is not sent.
# It used to send the batches without running the client middleware.

setup_sqs
setup_active_job

queue_name = DT.queue
create_test_queue(queue_name)

class TraceInjectMiddleware
  def call(options)
    DT[:client_calls] << options[:queue_url]
    return if JSON.parse(options[:message_body])['arguments'] == [0]

    options[:message_attributes]['traceparent'] = { string_value: "trace-#{options[:id]}", data_type: 'String' }
    yield
  end
end

class TraceCaptureMiddleware
  def call(_worker, _queue, sqs_msg, _body)
    DT[:traces] << sqs_msg.message_attributes['traceparent']&.string_value
    yield
  end
end

class BulkTracedJob < ActiveJob::Base
  def perform(index)
    DT[:executions] << index
  end
end

BulkTracedJob.queue_as(queue_name)

Shoryuken.client_middleware do |chain|
  chain.add TraceInjectMiddleware
end

Shoryuken.server_middleware do |chain|
  chain.add TraceCaptureMiddleware
end

Shoryuken.add_group('default', 1)
Shoryuken.add_queue(queue_name, 1, 'default')
Shoryuken.register_worker(queue_name, Shoryuken::ActiveJob::JobWrapper)

jobs = (0..11).map { |i| BulkTracedJob.new(i) }

ActiveJob.perform_all_later(jobs)

assert_equal(12, DT[:client_calls].size)
assert_equal([Shoryuken::Client.queues(queue_name).url], DT[:client_calls].uniq)
refute(jobs.first.successfully_enqueued?, 'A job whose middleware does not yield should not be enqueued')
assert_equal(11, jobs.count(&:successfully_enqueued?))

poll_queues_until(timeout: 30) { DT[:executions].size >= 11 }

assert_equal((1..11).to_a, DT[:executions].sort)
assert_equal(11, DT[:traces].compact.size)
# Entry ids restart in each batch: 0-9 for jobs 0-9, 0-1 for jobs 10-11
assert_equal(((1..9).map { |i| "trace-#{i}" } + %w[trace-0 trace-1]).sort, DT[:traces].sort)
assert_equal(0, queue_size(queue_name))
