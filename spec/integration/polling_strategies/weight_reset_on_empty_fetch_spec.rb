# frozen_string_literal: true

# This spec tests that WeightedRoundRobin drops a queue back to weight 1 after a
# fetch from it returns no messages, with `delay: 0` as well as with `delay: 1`.
#
# - Each group has queue A (weight 4) and queue B (weight 1), both always full
# - A grows to weight 4, then runs empty once and is refilled at once
# - After the empty fetch the group fetches A once per B fetch, then A grows
#   back to weight 4 as it did at the start

module FetchRecorder
  def fetch(queue, limit)
    group, name = LABELS.fetch(queue.name)

    drain(queue.name) if name == 'A' && DT[group].count { |fetched, _size| fetched == 'A' } == GROWN_A_FETCHES

    messages = super
    DT[group] << [name, messages.size]
    fill(queue.name) if messages.empty?
    messages
  end
end

Shoryuken::Fetcher.prepend(FetchRecorder)

NO_DELAY_A = DT.queues[0]
NO_DELAY_B = DT.queues[1]
DELAY_A = DT.queues[2]
DELAY_B = DT.queues[3]

LABELS = {
  NO_DELAY_A => [:no_delay, 'A'],
  NO_DELAY_B => [:no_delay, 'B'],
  DELAY_A => [:delay, 'A'],
  DELAY_B => [:delay, 'B']
}.freeze

GROUPS = %i[no_delay delay].freeze
GROWTH = %w[A B A A B A A A A B].freeze
GROWN_A_FETCHES = GROWTH.count('A')

def fill(queue)
  Shoryuken::Client.queues(queue).send_messages(Array.new(10) { |i| { message_body: "msg-#{i}" } })
end

def drain(queue)
  Shoryuken::Client.sqs.purge_queue(queue_url: Shoryuken::Client.queues(queue).url)
end

def after_empty_fetch(fetches)
  index = fetches.index { |_name, size| size.zero? }
  return [] if index.nil?

  fetches.drop(index + 1).map(&:first)
end

setup_sqs

# Received messages become visible again at once, so a queue runs dry only when purged
LABELS.each_key { |queue| create_test_queue(queue, attributes: { 'VisibilityTimeout' => '0' }) }

Shoryuken.add_group('no_delay', 5, delay: 0)
Shoryuken.add_queue(NO_DELAY_A, 4, 'no_delay')
Shoryuken.add_queue(NO_DELAY_B, 1, 'no_delay')

Shoryuken.add_group('delay', 5, delay: 1)
Shoryuken.add_queue(DELAY_A, 4, 'delay')
Shoryuken.add_queue(DELAY_B, 1, 'delay')

class FullQueueWorker
  include Shoryuken::Worker

  shoryuken_options auto_delete: false, batch: false

  def perform(_sqs_msg, _body); end
end

LABELS.each_key do |queue|
  Shoryuken.register_worker(queue, FullQueueWorker)
  fill(queue)
end

poll_queues_until(timeout: 30) do
  GROUPS.all? { |group| after_empty_fetch(DT[group]).drop_while { |name| name == 'B' }.size >= GROWTH.size }
end

GROUPS.each do |group|
  fetches = DT[group]

  assert_equal(GROWTH + ['A'], fetches.first(GROWTH.size + 1).map(&:first), "#{group}: #{fetches.map(&:first)}")
  assert_equal(0, fetches[GROWTH.size].last, "#{group}: A did not run empty: #{fetches}")

  after = after_empty_fetch(fetches)
  leading_b = after.take_while { |name| name == 'B' }.size

  assert(leading_b >= 1, "#{group}: A fetched again before B after the empty fetch: #{after}")
  assert_equal(GROWTH, after.drop(leading_b).first(GROWTH.size), "#{group}: weight not reset to 1: #{after}")
end

assert_equal(1, after_empty_fetch(DT[:no_delay]).take_while { |name| name == 'B' }.size, 'delay 0 paused A')
