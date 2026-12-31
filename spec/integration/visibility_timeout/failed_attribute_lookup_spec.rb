# frozen_string_literal: true

# This spec tests that a failed GetQueueAttributes request for the queue's VisibilityTimeout does not fail a job
# that already finished. Timing reads that attribute for every message to warn about a job that ran longer than
# the timeout, so when the request itself fails the job must still be logged as completed and nothing may reach
# the exception handlers.
#
# It used to let the SQS error out of Timing: every finished job logged `failed in`, `Processor failed: ...`, and
# was passed to every exception handler as if the job itself had failed.

setup_sqs

DT.clear

# Fails the queue-attribute requests while #failing is set. The message-count helper reads attributes too, and
# Queue#fifo? is memoized per queue instance, so the failure covers the jobs only.
module FailingAttributeLookup
  class << self
    attr_accessor :failing
  end

  def get_queue_attributes(params = {}, options = {})
    raise Aws::SQS::Errors::ServiceError.new(nil, 'injected') if FailingAttributeLookup.failing

    super
  end
end

Aws::SQS::Client.prepend(FailingAttributeLookup)

Shoryuken.exception_handlers = [->(error, _queue, _sqs_msg) { DT[:handled] << error.class }]

log = StringIO.new
Shoryuken.logger = Logger.new(log)

def register_timing_worker(queue)
  Shoryuken.add_group('default', 1)
  Shoryuken.add_queue(queue, 1, 'default')

  worker = Class.new do
    include Shoryuken::Worker

    shoryuken_options auto_delete: true

    def perform(_sqs_msg, body)
      DT[:processed] << body
    end
  end
  worker.get_shoryuken_options['queue'] = queue
  Shoryuken.register_worker(queue, worker)
end

with_queue_and_dir(attributes: { 'VisibilityTimeout' => '30' }) do |queue, _dir|
  register_timing_worker(queue)

  sqs_queue = Shoryuken::Client.queues(queue)
  # warming the memoized FIFO attribute keeps the fetcher off the failing lookup
  sqs_queue.fifo?
  sqs_queue.send_message(message_body: 'first')
  sqs_queue.send_message(message_body: 'second')

  FailingAttributeLookup.failing = true
  # 'completed in: ' is logged after the message is deleted, unlike the worker's own record
  poll_queues_until(timeout: 30) { log.string.scan('completed in: ').size >= 2 }
  FailingAttributeLookup.failing = false

  assert_equal(%w[first second], DT[:processed].sort, 'both jobs must run')
  assert_equal(0, queue_size(queue), 'both messages must be deleted')
  assert_equal([], DT[:handled], 'a failed attribute lookup must not reach the exception handlers')
  assert_includes(
    log.string,
    "Could not read the visibility timeout of #{queue}: injected (Aws::SQS::Errors::ServiceError)",
    'the failed lookup must be logged'
  )
  refute(
    log.string.include?('failed in'),
    "a job that finished must not be logged as failed, got: #{log.string}"
  )
end
