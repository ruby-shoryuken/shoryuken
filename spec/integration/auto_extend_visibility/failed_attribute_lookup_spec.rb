# frozen_string_literal: true

# This spec tests that a worker with auto_visibility_timeout still runs its jobs when the GetQueueAttributes
# request for the queue's VisibilityTimeout fails. AutoExtendVisibility reads that attribute before the job starts
# to schedule the extension, so a failed request must only skip the extension.
#
# It used to let the SQS error out before the job started: no job ran, every receive counted towards the redrive
# maxReceiveCount, and a long enough failure moved messages to the dead-letter queue without ever running them.

setup_sqs

DT.clear

# Fails the queue-attribute requests while #failing is set. The message-count helper reads attributes too, and
# Queue#fifo? is memoized per queue instance, so the failure covers the jobs only.
module FailingAttributeLookup
  class << self
    attr_accessor :failing
  end

  def get_queue_attributes(params = {}, options = {})
    raise Seahorse::Client::NetworkingError, StandardError.new('injected') if FailingAttributeLookup.failing

    super
  end
end

Aws::SQS::Client.prepend(FailingAttributeLookup)

Shoryuken.exception_handlers = [->(error, _queue, _sqs_msg) { DT[:handled] << error.class }]

log = StringIO.new
Shoryuken.logger = Logger.new(log)

def register_auto_extend_worker(queue)
  Shoryuken.add_group('default', 1)
  Shoryuken.add_queue(queue, 1, 'default')

  worker = Class.new do
    include Shoryuken::Worker

    shoryuken_options auto_delete: true, auto_visibility_timeout: true

    def perform(_sqs_msg, body)
      DT[:processed] << body
    end
  end
  worker.get_shoryuken_options['queue'] = queue
  Shoryuken.register_worker(queue, worker)
end

with_queue_and_dir(attributes: { 'VisibilityTimeout' => '30' }) do |queue, _dir|
  register_auto_extend_worker(queue)

  sqs_queue = Shoryuken::Client.queues(queue)
  # warming the memoized FIFO attribute keeps the fetcher off the failing lookup
  sqs_queue.fifo?
  sqs_queue.send_message(message_body: 'first')
  sqs_queue.send_message(message_body: 'second')

  FailingAttributeLookup.failing = true
  # 'completed in: ' is logged after the message is deleted, unlike the worker's own record
  poll_queues_until(timeout: 30) { log.string.scan('completed in: ').size >= 2 }
  FailingAttributeLookup.failing = false

  assert_equal(%w[first second], DT[:processed].sort, 'every message must be performed exactly once')
  assert_equal(0, queue_size(queue), 'both messages must be deleted')
  assert_equal([], DT[:handled], 'a failed attribute lookup must not reach the exception handlers')
  assert(
    log.string.include?('Not auto-extending visibility for'),
    "skipping the extension must be logged, got: #{log.string}"
  )
end
