# frozen_string_literal: true

# This spec tests that a Symbol queue name is used as the same String: a worker registered with `queue: :name` is
# registered and consumes on the String name, `perform_async` with `queue: :name` sends and the message is consumed,
# and `Shoryuken::Client.queues` returns one queue named by the String for `:name` and `'name'`. A nil queue name
# raises `Shoryuken::Errors::QueueNotSpecifiedError` on `Shoryuken::Client.queues` and on the `perform_async` of a
# worker with `queue: nil`.
#
# It used to raise `NoMethodError` (`undefined method 'include?'`) from `Shoryuken::Queue#set_name_and_url` for a
# Symbol name and for a nil one.

setup_sqs

SYMBOL_QUEUE = DT.queues[0]

create_test_queue(SYMBOL_QUEUE)

class SymbolQueueWorker
  include Shoryuken::Worker

  shoryuken_options queue: SYMBOL_QUEUE.to_sym, auto_delete: true

  def perform(_sqs_msg, body)
    DT[:processed] << body
  end
end

class NilQueueWorker
  include Shoryuken::Worker

  shoryuken_options queue: nil

  def perform(_sqs_msg, _body); end
end

assert_equal([SymbolQueueWorker], Shoryuken.worker_registry.workers(SYMBOL_QUEUE), 'Symbol registration')
assert_equal(SYMBOL_QUEUE, Shoryuken::Client.queues(SYMBOL_QUEUE.to_sym).name, 'Symbol name')
assert(Shoryuken::Client.queues(SYMBOL_QUEUE.to_sym).equal?(Shoryuken::Client.queues(SYMBOL_QUEUE)), 'one queue')

SymbolQueueWorker.perform_async('worker queue', queue: SYMBOL_QUEUE.to_sym)
SymbolQueueWorker.perform_async('call queue')

Shoryuken.add_group('default', 1)
Shoryuken.add_queue(SYMBOL_QUEUE, 1, 'default')

poll_queues_until { DT[:processed].size >= 2 }

client_error = raised_error(Shoryuken::Errors::QueueNotSpecifiedError) { Shoryuken::Client.queues(nil) }
assert_equal('No queue name given: pass a queue name, URL or ARN', client_error.message, 'Client.queues(nil)')

worker_error = raised_error(Shoryuken::Errors::QueueNotSpecifiedError) { NilQueueWorker.perform_async('nil worker') }
assert_equal('No queue name given: pass a queue name, URL or ARN', worker_error.message, 'queue: nil worker')
