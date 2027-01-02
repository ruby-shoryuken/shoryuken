# frozen_string_literal: true

# This spec tests that a backward step of the system clock does not extend the
# pause of an empty queue in either built-in polling strategy.
#
# - Each strategy pauses its empty queue for the configured `delay`
# - The wall clock steps back 30 s while both queues are paused
# - Both queues are polled again about `delay` after their pause started, not
#   after the delay plus the step
#
# It used to time the pause with the wall clock, so a queue paused at the
# moment of the step stayed paused for the delay plus the size of the step.

setup_sqs

WRR_QUEUE = DT.queues[0]
SP_QUEUE = DT.queues[1]

create_test_queue(WRR_QUEUE)
create_test_queue(SP_QUEUE)

delay = 2
STEP_BACK = 30

# The step must land after both empty fetches have stored their pause
# deadlines: each strategy signals a pause here and the stepper consumes two.
PAUSE_SIGNAL = Queue.new

class PauseSignalingWeightedRoundRobin < Shoryuken::Polling::WeightedRoundRobin
  def messages_found(queue, messages_found)
    super
    PAUSE_SIGNAL << queue if messages_found.zero?
  end
end

class PauseSignalingStrictPriority < Shoryuken::Polling::StrictPriority
  def messages_found(queue, messages_found)
    super
    PAUSE_SIGNAL << queue if messages_found.zero?
  end
end

Shoryuken.options[:delay] = delay
Shoryuken.add_group('wrr', 1, polling_strategy: PauseSignalingWeightedRoundRobin)
Shoryuken.add_queue(WRR_QUEUE, 1, 'wrr')
Shoryuken.add_group('sp', 1, polling_strategy: PauseSignalingStrictPriority)
Shoryuken.add_queue(SP_QUEUE, 1, 'sp')

class IdleWrrWorker
  include Shoryuken::Worker

  shoryuken_options queue: WRR_QUEUE, auto_delete: true, batch: false

  def perform(_sqs_msg, _body); end
end

class IdleSpWorker
  include Shoryuken::Worker

  shoryuken_options queue: SP_QUEUE, auto_delete: true, batch: false

  def perform(_sqs_msg, _body); end
end

Shoryuken.on(:dispatch) do |event|
  DT[:polls] << [event[:queue_name], Process.clock_gettime(Process::CLOCK_MONOTONIC)]
end

# A backward wall-clock step, as an NTP step correction or a VM resume makes
# one. It stays in effect: a step does not heal itself.
stepper = Thread.new do
  2.times { PAUSE_SIGNAL.pop }
  Time.singleton_class.prepend(
    Module.new do
      def now
        super - STEP_BACK
      end
    end
  )
end

poll_queues_until(timeout: 45) do
  DT[:polls].count { |name, _| name == WRR_QUEUE } >= 3 &&
    DT[:polls].count { |name, _| name == SP_QUEUE } >= 3
end
stepper.join(5)

[WRR_QUEUE, SP_QUEUE].each do |queue|
  polls = DT[:polls].select { |name, _| name == queue }.map(&:last)
  gaps = polls.first(3).each_cons(2).map { |a, b| b - a }

  gaps.each do |gap|
    assert(gap >= delay, "#{queue} polled again after #{gap.round(2)}s, before the #{delay}s delay: #{gaps}")
    assert(
      gap < delay + 1,
      "#{queue} stayed paused for #{gap.round(2)}s across a #{STEP_BACK}s backward clock step: #{gaps}"
    )
  end
end
