# frozen_string_literal: true

# This spec tests when a worker's server_middleware chain copies the global chain.
#
# - A worker with a server_middleware block copies the global chain when the
#   block runs: it keeps middleware added before, not middleware added later
# - A worker without a block copies the global chain on its first message
# - A subclass starts from a new copy of the global chain, not from the parent's
#   chain, and keeps the parent's shoryuken_options

setup_sqs

PARENT_QUEUE = DT.queues[0]
PLAIN_QUEUE = DT.queues[1]
CHILD_QUEUE = DT.queues[2]

Shoryuken.add_group('default', 3)
[PARENT_QUEUE, PLAIN_QUEUE, CHILD_QUEUE].each do |queue|
  create_test_queue(queue)
  Shoryuken.add_queue(queue, 1, 'default')
end

def recording_middleware(name)
  Class.new do
    define_method(:call) do |worker, _queue, _sqs_msg, _body, &block|
      DT[:middleware] << [worker.class.name, name]
      block.call
    end
  end
end

EarlyGlobal = recording_middleware(:early_global)
WorkerOnly = recording_middleware(:worker_only)
LateGlobal = recording_middleware(:late_global)
AfterRunGlobal = recording_middleware(:after_run_global)

Shoryuken.server_middleware do |chain|
  chain.add EarlyGlobal
end

class ParentWorker
  include Shoryuken::Worker

  shoryuken_options queue: PARENT_QUEUE, auto_delete: true, body_parser: :json

  server_middleware do |chain|
    chain.add WorkerOnly
  end

  def perform(_sqs_msg, body)
    DT[:performed] << [self.class.name, body]
  end
end

class PlainWorker
  include Shoryuken::Worker

  shoryuken_options queue: PLAIN_QUEUE, auto_delete: true, body_parser: :json

  def perform(_sqs_msg, body)
    DT[:performed] << [self.class.name, body]
  end
end

class ChildWorker < ParentWorker
  shoryuken_options queue: CHILD_QUEUE
end

Shoryuken.server_middleware do |chain|
  chain.add LateGlobal
end

[PARENT_QUEUE, PLAIN_QUEUE, CHILD_QUEUE].each do |queue|
  Shoryuken::Client.queues(queue).send_message(message_body: JSON.dump('queue' => queue))
end

poll_queues_until { DT[:performed].size >= 3 }

def middleware_names(worker_name)
  DT[:middleware].filter_map { |name, middleware| middleware if name == worker_name }
end

assert_equal(%i[early_global worker_only], middleware_names('ParentWorker'))
assert_equal(%i[early_global late_global], middleware_names('PlainWorker'))
assert_equal(%i[early_global late_global], middleware_names('ChildWorker'))

assert_equal(
  [
    ['ChildWorker', { 'queue' => CHILD_QUEUE }],
    ['ParentWorker', { 'queue' => PARENT_QUEUE }],
    ['PlainWorker', { 'queue' => PLAIN_QUEUE }]
  ],
  DT[:performed].sort_by(&:first)
)
assert_equal(0, queue_size(CHILD_QUEUE))

Shoryuken.server_middleware do |chain|
  chain.add AfterRunGlobal
end

[ParentWorker, PlainWorker, ChildWorker].each do |worker|
  refute(worker.server_middleware.exists?(AfterRunGlobal), "#{worker} shares the global chain")
end
