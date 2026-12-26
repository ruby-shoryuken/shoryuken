# frozen_string_literal: true

# This spec tests Shoryuken::Testing with Async: a call nested in an enqueued
# block from another task belongs to that block, and tasks that each call
# enqueued take turns and get only their own messages.

require 'async'
require 'shoryuken/testing'

SQS_CLIENT = Aws::SQS::Client.new(stub_responses: true)
Shoryuken.sqs_client = SQS_CLIENT

class ForwardWorker
  include Shoryuken::Worker

  shoryuken_options queue: 'forward'

  def perform(_sqs_msg, body)
    sleep 0.05
    self.class.perform_async("forwarded #{body}")
  end
end

def forward(body)
  Shoryuken::Testing.process(ForwardWorker, Shoryuken::Testing.message(body))
end

def bodies(jobs)
  jobs.map { |job| job[:message_body] }
end

thread = Thread.new do
  DT[:nested] = bodies(Shoryuken::Testing.enqueued { Sync { forward('nested') } })

  Sync do |task|
    tasks = %w[first second].map { |body| task.async { bodies(Shoryuken::Testing.enqueued { forward(body) }) } }
    DT[:siblings] = tasks.map(&:wait)
  end
end

assert(thread.join(15), 'The helpers block a fiber')
assert_equal(['forwarded nested'], DT[:nested])
assert_equal([['forwarded first'], ['forwarded second']], DT[:siblings])
assert_equal([], SQS_CLIENT.api_requests)
