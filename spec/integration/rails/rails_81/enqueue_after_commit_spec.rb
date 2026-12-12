# frozen_string_literal: true

# This spec tests `perform_later` with the :shoryuken adapter inside an Active Record transaction, in a Rails 8.1 app
# with sqlite3 and a job that sets `enqueue_after_transaction_commit`.
#
# `perform_later` returns the job marked as successfully enqueued and sends nothing until the commit; the message is
# on the queue after it. A send error, such as a missing queue, does not raise from `perform_later` but from the
# commit, once the record is saved.

require 'rails'
require 'active_record/railtie'
require 'active_job/railtie'

setup_sqs

QUEUE = DT.queue
MISSING_QUEUE = DT.queues[1]

create_test_queue(QUEUE)

ENV['DATABASE_URL'] = 'sqlite3::memory:'

module EnqueueAfterCommitApp
  class Application < Rails::Application
    config.root = Dir.mktmpdir
    config.eager_load = false
    config.logger = Logger.new(nil)
  end
end

Rails.application.initialize!

setup_active_job

ActiveRecord::Base.lease_connection.create_table(:orders) { |t| t.string :name }

class Order < ActiveRecord::Base
end

class AfterCommitJob < ActiveJob::Base
  self.enqueue_after_transaction_commit = true

  queue_as QUEUE

  def perform; end
end

class MissingQueueAfterCommitJob < ActiveJob::Base
  self.enqueue_after_transaction_commit = true

  queue_as MISSING_QUEUE

  def perform; end
end

# --- send after the commit ---

ActiveRecord::Base.transaction do
  Order.create!(name: 'sent')

  job = AfterCommitJob.perform_later

  assert(job, 'perform_later must return the job')
  assert_equal(true, job.successfully_enqueued?)
  assert_equal(0, queue_size(QUEUE), 'nothing must be sent before the commit')
end

assert_equal(1, queue_size(QUEUE), 'the message must be sent after the commit')

# --- send error after the commit ---

DT[:missing_jobs] = []

error = raised_error(StandardError) do
  ActiveRecord::Base.transaction do
    Order.create!(name: 'missing')

    DT[:missing_jobs] << MissingQueueAfterCommitJob.perform_later
  end
end

assert(
  [Shoryuken::Errors::QueueNotFoundError, Aws::SQS::Errors::QueueDoesNotExist].include?(error.class),
  "the commit must raise the send error, got #{error.inspect}"
)
assert_includes(error.message, MISSING_QUEUE)

assert_equal(1, DT[:missing_jobs].size, 'perform_later must return inside the transaction')
assert_equal(true, DT[:missing_jobs].first.is_a?(MissingQueueAfterCommitJob))
assert_equal(1, Order.where(name: 'missing').count, 'the send must fail after the commit')
