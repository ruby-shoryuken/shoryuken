# frozen_string_literal: true

# This spec tests the options of the QueueConfiguration a custom polling
# strategy returns from next_queue.
#
# - They are added to the ReceiveMessage request and replace the same keys from
#   the group's sqs_client_receive_message_opts
# - A visibility_timeout among them does not change the timeout
#   auto_visibility_timeout extends a message by: that still comes from
#   sqs_client_receive_message_opts

setup_sqs

QUEUE = DT.queue

module ReceiveRecorder
  def receive_message(params = {}, options = {})
    DT[:receives] << params
    super
  end

  def change_message_visibility(params = {}, options = {})
    DT[:extensions] << params[:visibility_timeout]
    super
  end
end

Aws::SQS::Client.prepend(ReceiveRecorder)

class OptionsOverrideStrategy < Shoryuken::Polling::BaseStrategy
  def initialize(queues, _delay = nil)
    super()
    @queue = queues.first
    @paused_until = Time.at(0)
  end

  def next_queue
    return nil if Time.now < @paused_until

    Shoryuken::Polling::QueueConfiguration.new(@queue, wait_time_seconds: 0, visibility_timeout: 4)
  end

  # Pause on an empty receive: with wait_time_seconds 0 the dispatch loop would
  # otherwise poll the drained queue without a break
  def messages_found(_queue, count)
    @paused_until = Time.now + 0.5 if count.zero?
  end

  def active_queues
    [[@queue, 1]]
  end
end

class ExtendedWorker
  include Shoryuken::Worker

  shoryuken_options queue: QUEUE, auto_visibility_timeout: true, auto_delete: true, batch: false

  # Long enough for the first extension of a 10s timeout (due after 5s)
  def perform(_sqs_msg, body)
    sleep 6
    DT[:processed] << body
  end
end

create_test_queue(QUEUE, attributes: { 'VisibilityTimeout' => '30' })
Shoryuken.add_group('custom', 1, polling_strategy: OptionsOverrideStrategy)
Shoryuken.add_queue(QUEUE, 1, 'custom')
Shoryuken.sqs_client_receive_message_opts['custom'] = { wait_time_seconds: 1, visibility_timeout: 10 }

Shoryuken::Client.queues(QUEUE).send_message(message_body: 'extended')

poll_queues_until(timeout: 30) { DT[:processed].size >= 1 && DT[:extensions].size >= 1 }

assert(DT[:receives].any?, 'expected a receive_message call')

DT[:receives].each do |params|
  assert_equal(0, params[:wait_time_seconds])
  assert_equal(4, params[:visibility_timeout])
end

assert_equal([10], DT[:extensions].uniq, "auto extension must use the receive options timeout, got #{DT[:extensions]}")

delete_test_queue(QUEUE)
