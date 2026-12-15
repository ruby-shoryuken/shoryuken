# frozen_string_literal: true

# This spec tests that the messages of one receive whose worker posts the
# executor rejects are released together, with one ChangeMessageVisibilityBatch
# request, not one request per message.
#
# When the launcher executor rejects the worker posts (it was shut down between
# the running? check and the post, or a bounded custom launcher_executor is
# saturated), none of the fetched messages starts. It used to release each of
# them with its own request.

require 'timeout'

setup_sqs

DT.clear

module ReleaseSpy
  def change_message_visibility_batch(params = {}, options = {})
    DT[:release_requests] << params[:entries].size
    super
  end
end

Aws::SQS::Client.prepend(ReleaseSpy)

MESSAGES = 5

# Accepts the dispatch loop's posts but rejects every worker post (those come
# from Manager#assign), so each fetched message hits the rejection path.
rejecting_executor_class = Class.new(Concurrent::CachedThreadPool) do
  def post(*args, &block)
    raise Concurrent::RejectedExecutionError if caller_locations.any? do |l|
      l.base_label == 'assign' && l.path.end_with?('shoryuken/manager.rb')
    end

    super
  end
end

executor = rejecting_executor_class.new(auto_terminate: true)
Shoryuken.define_singleton_method(:launcher_executor) { executor }

queue_name = DT.queue
# Far longer than the spec runs, so the messages can only reappear if released.
create_test_queue(queue_name, attributes: { 'VisibilityTimeout' => '60' })
Shoryuken.add_group('default', MESSAGES)
Shoryuken.add_queue(queue_name, 1, 'default')

worker = Class.new do
  include Shoryuken::Worker

  shoryuken_options auto_delete: true

  def perform(sqs_msg, _body)
    DT[:processed] << sqs_msg.message_id
  end
end

worker.get_shoryuken_options['queue'] = queue_name
Shoryuken.register_worker(queue_name, worker)

queue_url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue_name).queue_url
Shoryuken::Client.sqs.send_message_batch(
  queue_url: queue_url,
  entries: Array.new(MESSAGES) { |index| { id: index.to_s, message_body: "rejected post #{index}" } }
)

launcher = Shoryuken::Launcher.new
launcher.start

# Each release makes the messages visible, so the next poll fetches them again.
# Stop after the first release to end that loop.
Timeout.timeout(15) { sleep 0.05 while DT[:release_requests].empty? }
Timeout.timeout(20) { launcher.stop! }

received = Shoryuken::Client.sqs.receive_message(
  queue_url: queue_url,
  max_number_of_messages: 10,
  wait_time_seconds: 3
).messages

assert_equal(MESSAGES, received.size, 'every message whose worker post was rejected must be released at once')
assert_equal(
  MESSAGES,
  DT[:release_requests].first,
  'the messages of one receive must be released with one request, not one request per message'
)
assert(DT[:processed].empty?, 'a message whose worker post was rejected must not be processed')
