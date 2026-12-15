# frozen_string_literal: true

# This spec tests that `shoryuken check` and `shoryuken start` print each contract
# error as its own `[FAIL] <key path> <message>` line: a flat or a nested key path,
# and one line per error when several options are invalid. `start` keeps the error
# class suffix on every line.
#
# It used to print all the errors as one Ruby `Hash#inspect` line, whose form
# differs between Ruby 3.3 and 3.4+.

setup_sqs

CONCURRENCY = 'concurrency needs to be an Integer greater than 0'
DELAY = 'delay needs to be nil or a number greater than or equal to 0'
GROUP_CONCURRENCY = 'groups.custom.concurrency needs to be nil or an Integer greater than 0'
POLLING_STRATEGY = 'polling_strategy needs to be WeightedRoundRobin, StrictPriority ' \
                   'or the name of a defined polling strategy class'

def write_config(dir, config)
  config_file = File.join(dir, "#{DT.uuid}.yml")
  File.write(config_file, config)
  config_file
end

with_queue_and_dir do |queue, dir|
  queues = "queues:\n  - #{queue}\n"

  # --- check: one [FAIL] line per error, flat and nested key paths ---
  status, output = run_shoryuken_command_until_exit(
    'check', '-C', write_config(dir, "concurrency: 0\ndelay: -1\n#{queues}")
  )

  assert_equal(1, status.exitstatus, "check must exit 1, got: #{output}")
  assert_includes(output, "[FAIL] #{CONCURRENCY}", "got: #{output}")
  assert_includes(output, "[FAIL] #{DELAY}", "got: #{output}")
  refute(output.include?('{'), "the errors must not print a Hash inspect, got: #{output}")
  refute(output.include?('.rb:'), "check must not print a backtrace, got: #{output}")

  status, output = run_shoryuken_command_until_exit(
    'check',
    '-C', write_config(dir, "groups:\n  custom:\n    concurrency: 0\n    queues:\n      - #{queue}\n")
  )

  assert_equal(1, status.exitstatus, "check must exit 1, got: #{output}")
  assert_includes(output, "[FAIL] #{GROUP_CONCURRENCY}", "got: #{output}")
  refute(output.include?('{'), "the error must not print a Hash inspect, got: #{output}")

  # --- check: the polling_strategy path ---
  status, output = run_shoryuken_command_until_exit(
    'check', '-C', write_config(dir, "polling_strategy: NoSuchStrategy\n#{queues}")
  )

  assert_equal(1, status.exitstatus, "check must exit 1, got: #{output}")
  assert_includes(output, "[FAIL] #{POLLING_STRATEGY}", "got: #{output}")
  refute(output.include?('{'), "the error must not print a Hash inspect, got: #{output}")

  # --- start: every line keeps the error class suffix ---
  status, stdout, stderr = run_shoryuken_until_exit(
    '-C', write_config(dir, "concurrency: 0\ndelay: -1\n#{queues}"), split: true
  )

  assert_equal(1, status.exitstatus, "start must exit 1, got: #{stdout}#{stderr}")
  assert_includes(
    stderr,
    "[FAIL] #{CONCURRENCY} (Shoryuken::Errors::InvalidConfigurationError)",
    "got: #{stderr}"
  )
  assert_includes(
    stderr,
    "[FAIL] #{DELAY} (Shoryuken::Errors::InvalidConfigurationError)",
    "got: #{stderr}"
  )
  refute(stderr.include?('{'), "the errors must not print a Hash inspect, got: #{stderr}")
  refute(stdout.include?('[FAIL]'), "the errors must not go to stdout, got: #{stdout}")
end
