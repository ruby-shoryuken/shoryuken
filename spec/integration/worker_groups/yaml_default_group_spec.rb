# frozen_string_literal: true

# This spec tests that a `default` group written under `groups:` in a YAML config
# file (`-C`) is the same group as the `default` one of the `queues:` option.
#
# - The group gets the global `polling_strategy` and the global options set with
#   `sqs_client_receive_message_opts=`, and a receive options entry set under the
#   Symbol `:default` key applies to it, also when written in an `on_start` hook
# - A `polling_strategy` written on the group wins over the global one
# - `queues:` and `groups: default:` in one file become one group: no separate
#   poller fetches the `queues:` queues next to the group
#
# It used to key such a group under the Symbol `:default`, so it polled with
# WeightedRoundRobin and ignored the global receive options.

setup_sqs

def strategy_code(polls)
  <<~RUBY
    class LastQueueOnlyStrategy < Shoryuken::Polling::BaseStrategy
      def initialize(queues, _delay = nil)
        @queue = queues.last
        @last_poll = nil
      end

      def next_queue
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if @last_poll && now - @last_poll < 1

        @last_poll = now
        File.write('#{polls}', "\#{@queue}\\n", mode: 'a')
        Shoryuken::Polling::QueueConfiguration.new(@queue, {})
      end

      def messages_found(_queue, _messages_found); end

      def active_queues
        [[@queue, 1]]
      end
    end
  RUBY
end

# --- a groups: default: gets the global polling strategy and receive options ---
def expect_default_group_inherits(dir, skipped_queue, polled_queue)
  polls = File.join(dir, 'polls')
  processed = File.join(dir, 'processed')
  receives = File.join(dir, 'receives')
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    require 'json'

    module ReceiveRecorder
      def receive_message(params = {}, options = {})
        File.write('#{receives}', "\#{JSON.generate(params)}\\n", mode: 'a')
        super
      end
    end

    Aws::SQS::Client.prepend(ReceiveRecorder)

    Shoryuken.sqs_client_receive_message_opts = { wait_time_seconds: 1 }

    #{strategy_code(polls)}

    class InheritsWorker
      include Shoryuken::Worker

      shoryuken_options auto_delete: true

      def perform(_sqs_msg, body)
        File.write('#{processed}', "\#{body}\\n", mode: 'a')
      end
    end

    Shoryuken.register_worker('#{skipped_queue}', InheritsWorker)
    Shoryuken.register_worker('#{polled_queue}', InheritsWorker)
  RUBY

  config_file = File.join(dir, 'shoryuken.yml')
  File.write(config_file, <<~YAML)
    polling_strategy: LastQueueOnlyStrategy
    groups:
      default:
        queues:
          - #{skipped_queue}
          - #{polled_queue}
  YAML

  Shoryuken::Client.queues(skipped_queue).send_message(message_body: 'skipped')
  Shoryuken::Client.queues(polled_queue).send_message(message_body: 'polled')

  # The strategy polls once per second: five polls give a poller that ignores
  # the strategy the time to fetch the skipped queue too
  status, output = run_shoryuken_until('-r', boot_file, '-C', config_file) do
    next false unless File.exist?(processed)

    processed_bodies = File.readlines(processed).map(&:chomp)
    processed_bodies.include?('skipped') || (File.exist?(polls) && File.readlines(polls).size >= 5)
  end

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal(['polled'], File.readlines(processed).map(&:chomp), "only the polled message must be processed: #{output}")
  assert_equal(["#{polled_queue}\n"], File.readlines(polls).uniq, "the global strategy must poll only #{polled_queue}")
  assert_equal(0, queue_size(polled_queue), 'the polled message must be deleted')
  assert_equal(1, queue_size(skipped_queue), 'the skipped queue must not be fetched')

  calls = File.readlines(receives).map { |line| JSON.parse(line) }
  polled_calls = calls.select { |params| params['queue_url'].end_with?(polled_queue) }
  assert(polled_calls.any?, "expected a receive_message call for #{polled_queue}")
  polled_calls.each { |params| assert_equal(1, params['wait_time_seconds'], 'the global receive options must apply') }
end

with_queue_and_dir do |skipped_queue, dir|
  with_queue_and_dir do |polled_queue, _|
    expect_default_group_inherits(dir, skipped_queue, polled_queue)
  end
end

# --- queues: and groups: default: become one group ---
def expect_merged_default_group(dir, queues_queue, group_queue)
  polls = File.join(dir, 'polls')
  processed = File.join(dir, 'processed')
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    #{strategy_code(polls)}

    class MergedWorker
      include Shoryuken::Worker

      shoryuken_options auto_delete: true

      def perform(_sqs_msg, body)
        File.write('#{processed}', "\#{body}\\n", mode: 'a')
      end
    end

    Shoryuken.register_worker('#{queues_queue}', MergedWorker)
    Shoryuken.register_worker('#{group_queue}', MergedWorker)
  RUBY

  config_file = File.join(dir, 'shoryuken.yml')
  File.write(config_file, <<~YAML)
    polling_strategy: WeightedRoundRobin
    queues:
      - #{queues_queue}
    groups:
      default:
        polling_strategy: LastQueueOnlyStrategy
        queues:
          - #{group_queue}
  YAML

  Shoryuken::Client.queues(queues_queue).send_message(message_body: 'from_queues')
  Shoryuken::Client.queues(group_queue).send_message(message_body: 'from_groups')

  # The strategy written on the group must win over the global one and poll its
  # last queue only: a second default group polling the queues: queue with the
  # global strategy must not exist; ten once-per-second polls give it the time
  status, output = run_shoryuken_until('-r', boot_file, '-C', config_file) do
    next false unless File.exist?(processed)

    processed_bodies = File.readlines(processed).map(&:chomp)
    processed_bodies.include?('from_queues') || (File.exist?(polls) && File.readlines(polls).size >= 10)
  end

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal(
    ['from_groups'], File.readlines(processed).map(&:chomp),
    "only the group's message must be processed: #{output}"
  )
  assert_equal(["#{group_queue}\n"], File.readlines(polls).uniq, "the group strategy must poll only #{group_queue}")
  assert_equal(1, queue_size(queues_queue), "the queues: message must stay in SQS: #{output}")
  assert_equal(0, queue_size(group_queue), 'the polled message must be deleted')
end

with_queue_and_dir do |queues_queue, dir|
  with_queue_and_dir do |group_queue, _|
    expect_merged_default_group(dir, queues_queue, group_queue)
  end
end

# --- a receive options entry under the Symbol :default applies to the group ---
def expect_symbol_default_receive_opts(dir, queue, in_on_start: false)
  processed = File.join(dir, 'processed')
  receives = File.join(dir, 'receives')
  boot_file = File.join(dir, 'boot.rb')
  write = 'Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }'
  File.write(boot_file, <<~RUBY)
    require 'json'

    module ReceiveRecorder
      def receive_message(params = {}, options = {})
        File.write('#{receives}', "\#{JSON.generate(params)}\\n", mode: 'a')
        super
      end
    end

    Aws::SQS::Client.prepend(ReceiveRecorder)

    #{in_on_start ? "Shoryuken.on_start { #{write} }" : write}

    class SymbolDefaultOptsWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{processed}', "done\\n", mode: 'a')
      end
    end
  RUBY

  config_file = File.join(dir, 'shoryuken.yml')
  File.write(config_file, <<~YAML)
    groups:
      default:
        queues:
          - #{queue}
  YAML

  Shoryuken::Client.queues(queue).send_message(message_body: 'msg')

  status, output = run_shoryuken_until('-r', boot_file, '-C', config_file) { File.exist?(processed) }

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  calls = File.readlines(receives).map { |line| JSON.parse(line) }
  assert(calls.any?, "expected a receive_message call for #{queue}")
  calls.each { |params| assert_equal(2, params['wait_time_seconds'], 'the Symbol :default entry must apply') }
end

with_queue_and_dir do |queue, dir|
  expect_symbol_default_receive_opts(dir, queue)
end

# --- the same, with the entry written in an on_start hook, after the launcher was built ---
with_queue_and_dir do |queue, dir|
  expect_symbol_default_receive_opts(dir, queue, in_on_start: true)
end
