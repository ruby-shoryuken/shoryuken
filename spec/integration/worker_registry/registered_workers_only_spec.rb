# frozen_string_literal: true

# This spec tests which class from the shoryuken_class message attribute a polled queue runs.
#
# A worker registered for a queue this process does not poll runs. A worker class that is not
# registered, a class that is not a worker and the Active Job wrapper on a queue with a worker go
# to the worker registered for the queue; the class that is not a worker is never instantiated.
# On a queue without a worker, the Active Job wrapper runs the job, also when this process never
# enqueued a job.

setup_sqs
setup_active_job

WORKER_QUEUE = DT.queues[0]
JOBS_QUEUE = DT.queues[1]
UNPOLLED_QUEUE = DT.queues[2]

[WORKER_QUEUE, JOBS_QUEUE].each { |queue| create_test_queue(queue) }

Shoryuken.add_group('default', 1)
Shoryuken.add_queue(WORKER_QUEUE, 1, 'default')
Shoryuken.add_queue(JOBS_QUEUE, 1, 'default')

class RegisteredQueueWorker
  include Shoryuken::Worker

  shoryuken_options queue: WORKER_QUEUE, auto_delete: true

  def perform(sqs_msg, body)
    DT[:runs] << [self.class.name, sqs_msg.queue_name, body]
  end
end

class UnpolledQueueWorker
  include Shoryuken::Worker

  shoryuken_options queue: UNPOLLED_QUEUE, auto_delete: true

  def perform(sqs_msg, body)
    DT[:runs] << [self.class.name, sqs_msg.queue_name, body]
  end
end

class UnregisteredWorker
  include Shoryuken::Worker

  def perform(sqs_msg, body)
    DT[:runs] << [self.class.name, sqs_msg.queue_name, body]
  end
end

class NotAWorker
  def initialize
    DT[:initialized] << self.class.name
  end
end

class RegistryJob < ActiveJob::Base
  def perform(label)
    DT[:runs] << [self.class.name, label]
  end
end

def send_with_class(queue, class_name, body)
  Shoryuken::Client.queues(queue).send_message(
    message_body: body,
    message_attributes: { 'shoryuken_class' => { string_value: class_name, data_type: 'String' } }
  )
end

send_with_class(WORKER_QUEUE, 'UnpolledQueueWorker', 'unpolled')
send_with_class(WORKER_QUEUE, 'UnregisteredWorker', 'unregistered')
send_with_class(WORKER_QUEUE, 'NotAWorker', 'not a worker')
send_with_class(WORKER_QUEUE, 'Shoryuken::ActiveJob::JobWrapper', RegistryJob.new('worker queue').serialize.to_json)
send_with_class(JOBS_QUEUE, 'Shoryuken::ActiveJob::JobWrapper', RegistryJob.new('jobs queue').serialize.to_json)

assert_equal([], Shoryuken.worker_registry.workers(JOBS_QUEUE))

poll_queues_until(timeout: 20) { DT[:runs].size >= 5 }

wrapped_job = DT[:runs].find { |run| run.last.is_a?(String) && run.last.include?('RegistryJob') }

assert_equal(
  [
    ['RegisteredQueueWorker', WORKER_QUEUE, 'not a worker'],
    ['RegisteredQueueWorker', WORKER_QUEUE, 'unregistered'],
    ['RegistryJob', 'jobs queue'],
    ['UnpolledQueueWorker', WORKER_QUEUE, 'unpolled']
  ],
  (DT[:runs] - [wrapped_job]).sort_by { |run| [run.first, run.last] }
)
assert_equal(['RegisteredQueueWorker', WORKER_QUEUE], wrapped_job.first(2))
assert_equal([], DT[:initialized])
assert_equal(0, queue_size(WORKER_QUEUE))
assert_equal(0, queue_size(JOBS_QUEUE))

[WORKER_QUEUE, JOBS_QUEUE].each { |queue| delete_test_queue(queue) }
