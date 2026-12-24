# frozen_string_literal: true

# This spec tests Shoryuken::Testing with ShoryukenConcurrentSendAdapter, which
# sends on another thread after perform_later returned: the jobs a test block
# or a processed worker enqueues are returned, and none reaches the configured
# SQS client.

require 'shoryuken/testing'

setup_active_job
ActiveJob::Base.queue_adapter = :shoryuken_concurrent_send

SQS_CLIENT = Aws::SQS::Client.new(stub_responses: true)
Shoryuken.sqs_client = SQS_CLIENT

class SlowSendMiddleware
  def call(_options)
    sleep 0.1
    yield
  end
end

Shoryuken.client_middleware do |chain|
  chain.add SlowSendMiddleware
end

class ReportJob < ActiveJob::Base
  queue_as :reports

  def perform(id); end
end

class ReportWorker
  include Shoryuken::Worker

  shoryuken_options queue: 'report-requests'

  def perform(_sqs_msg, body)
    ReportJob.set(wait: 60).perform_later(body)
  end
end

jobs = Shoryuken::Testing.enqueued do
  ReportJob.perform_later('direct')
  Shoryuken::Testing.process(ReportWorker, Shoryuken::Testing.message('from the worker'))
end

sent = jobs.map { |job| [job[:queue], JSON.parse(job[:message_body])['arguments'], job[:delay_seconds]] }

assert_equal([['reports', ['direct'], nil], ['reports', ['from the worker'], 60]], sent.sort_by { |job| job[1] })

Shoryuken::Testing.process(ReportWorker, Shoryuken::Testing.message('without enqueued'))

assert(ActiveJob::Base.queue_adapter.wait_for_pending_sends(5), 'A send is still pending')
assert_equal([], SQS_CLIENT.api_requests)
