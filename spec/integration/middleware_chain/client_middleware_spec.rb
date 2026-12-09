# frozen_string_literal: true

# This spec tests the client middleware on single sends: Queue#send_message, perform_async, perform_in and ActiveJob
# perform_later. A body change and a message attribute the middleware adds reach the worker, and a message whose
# middleware does not yield is not sent. With Shoryuken::Worker::InlineExecutor the middleware is not called.

setup_sqs
setup_active_job

WORKER_QUEUE = DT.queues[0]
JOB_QUEUE = DT.queues[1]

class RecordSendMiddleware
  def call(options)
    DT[:client_calls] << options[:message_body]
    yield
  end
end

class DropMarkedMiddleware
  def call(options)
    yield unless options[:message_body].include?('drop-me')
  end
end

class RewriteMiddleware
  def call(options)
    options[:message_body] = options[:message_body].sub('before-middleware', 'after-middleware')
    (options[:message_attributes] ||= {})['middleware'] = { string_value: 'added', data_type: 'String' }
    yield
  end
end

class ReceivedMessageRecorder
  def call(_worker, _queue, sqs_msg, _body)
    DT[:received] << [sqs_msg.body, sqs_msg.message_attributes['middleware']&.string_value]
    yield
  end
end

class ClientMiddlewareWorker
  include Shoryuken::Worker

  shoryuken_options queue: WORKER_QUEUE, auto_delete: true, body_parser: :text

  def perform(_sqs_msg, body)
    DT[:worker_bodies] << body
  end
end

class ClientMiddlewareJob < ActiveJob::Base
  queue_as JOB_QUEUE

  def perform(text)
    DT[:job_arguments] << text
  end
end

Shoryuken.configure_client do |config|
  config.client_middleware do |chain|
    chain.add RecordSendMiddleware
    chain.add DropMarkedMiddleware
    chain.add RewriteMiddleware
  end
end

# configure_server yields only in a shoryuken process
Shoryuken.server_middleware { |chain| chain.add ReceivedMessageRecorder }

create_test_queue(WORKER_QUEUE)
create_test_queue(JOB_QUEUE)

Shoryuken.add_group('default', 2)
Shoryuken.add_queue(WORKER_QUEUE, 1, 'default')
Shoryuken.add_queue(JOB_QUEUE, 1, 'default')
Shoryuken.register_worker(JOB_QUEUE, Shoryuken::ActiveJob::JobWrapper)

# Marked messages go first so a sent one would be received before the kept ones
worker_queue = Shoryuken::Client.queues(WORKER_QUEUE)
worker_queue.send_message('send_message drop-me')
ClientMiddlewareWorker.perform_async('perform_async drop-me')
ClientMiddlewareWorker.perform_in(1, 'perform_in drop-me')
ClientMiddlewareJob.perform_later('perform_later drop-me')

worker_queue.send_message('send_message before-middleware')
ClientMiddlewareWorker.perform_async('perform_async before-middleware')
ClientMiddlewareWorker.perform_in(1, 'perform_in before-middleware')
ClientMiddlewareJob.perform_later('perform_later before-middleware')

assert_equal(8, DT[:client_calls].size, "every send must run the middleware: #{DT[:client_calls].inspect}")

poll_queues_until(timeout: 30) { DT[:worker_bodies].size >= 3 && DT[:job_arguments].size >= 1 }

assert_equal(
  ['perform_async after-middleware', 'perform_in after-middleware', 'send_message after-middleware'],
  DT[:worker_bodies].sort
)
assert_equal(['perform_later after-middleware'], DT[:job_arguments])

assert_equal(4, DT[:received].size, "only the kept messages must be received: #{DT[:received].inspect}")
DT[:received].each do |body, attribute|
  assert_equal('added', attribute, "the middleware attribute must reach SQS: #{body}")
  refute(body.include?('drop-me'), "a message whose middleware did not yield must not be sent: #{body}")
end

[WORKER_QUEUE, JOB_QUEUE].each do |queue_name|
  messages = Shoryuken::Client.sqs.receive_message(queue_url: queue_url(queue_name), wait_time_seconds: 2).messages
  assert_equal([], messages.map(&:body), "#{queue_name} must hold no message after the run")
  assert_equal(0, queue_size(queue_name, delayed: true))
end

Shoryuken.worker_executor = Shoryuken::Worker::InlineExecutor
ClientMiddlewareWorker.perform_async('inline perform_async before-middleware')
ClientMiddlewareWorker.perform_in(1, 'inline perform_in before-middleware')

assert_equal(8, DT[:client_calls].size, 'InlineExecutor must not call the client middleware')
assert_includes(DT[:worker_bodies], 'inline perform_async before-middleware')
assert_includes(DT[:worker_bodies], 'inline perform_in before-middleware')
