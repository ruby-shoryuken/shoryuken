# frozen_string_literal: true

# This spec tests Shoryuken::Testing in a Minitest suite whose bundle has no
# Active Job: a batch worker and its middleware, an error that reaches the
# test, and the delay of a scheduled job.
#
# No region, credentials or SQS client are configured.

require 'minitest/autorun'
require 'shoryuken/testing'

class CountingMiddleware
  def call(_worker, _queue, sqs_msgs, _body)
    DT[:batch_sizes] << sqs_msgs.size
    yield
  end
end

class ImportWorker
  include Shoryuken::Worker

  shoryuken_options queue: 'imports', batch: true, auto_delete: true, body_parser: :json

  server_middleware do |chain|
    chain.add CountingMiddleware
  end

  def perform(_sqs_msgs, bodies)
    raise ArgumentError, 'row without an id' unless bodies.all? { |body| body['id'] }

    DT[:imported].concat(bodies.map { |body| body['id'] })
  end
end

class ImportWorkerTest < Minitest::Test
  def setup
    DT.clear
  end

  def test_imports_and_deletes_the_batch
    messages = [1, 2].map { |id| Shoryuken::Testing.message({ 'id' => id }) }

    Shoryuken::Testing.process(ImportWorker, *messages)

    assert_equal [2], DT[:batch_sizes]
    assert_equal [1, 2], DT[:imported]
    assert_equal [true, true], messages.map(&:deleted?)
  end

  def test_keeps_the_message_of_a_failed_import
    message = Shoryuken::Testing.message({ 'name' => 'no id' })

    assert_raises(ArgumentError) { Shoryuken::Testing.process(ImportWorker, message) }

    refute_predicate message, :deleted?
  end

  def test_schedules_an_import_in_five_minutes
    jobs = Shoryuken::Testing.enqueued { ImportWorker.perform_in(300, { 'id' => 3 }) }

    assert_equal 1, jobs.size
    assert_equal ['imports', '{"id":3}', 300], jobs.first.values_at(:queue, :message_body, :delay_seconds)
  end
end
