# frozen_string_literal: true

# This spec tests ActiveJob Continuations under `shoryuken start -R`, stopped
# with a real signal while a continuable job runs its second step.
#
# USR1 and TERM make `stopping?` true, so the job stops at its next
# checkpoint, enqueues itself again and its message is deleted. A second
# `shoryuken start` runs the resume from the saved cursor and skips the first
# step. TSTP leaves `stopping?` false, so the job runs to its end.
#
# A resume that cannot be sent fails the job and keeps its message: on a FIFO
# queue the default `resume_options` wait raises
# `Shoryuken::Errors::FifoDelayNotSupportedError`, and the message comes back
# after its visibility timeout to restart from the first step; a wait over 15
# minutes raises `Shoryuken::Errors::InvalidDelayError`.

setup_sqs
setup_active_job

def write_rails_app(dir)
  FileUtils.mkdir_p(File.join(dir, 'config', 'initializers'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_job/railtie'

    module ContinuationApp
      class Application < Rails::Application
        config.root = '#{dir}'
        config.eager_load = false
        config.logger = Logger.new(nil)
        config.active_job.queue_adapter = :shoryuken
      end
    end
  RUBY

  File.write(File.join(dir, 'config', 'environment.rb'), <<~RUBY)
    require_relative 'application'

    Rails.application.initialize!
  RUBY

  File.write(File.join(dir, 'config', 'initializers', 'exception_handlers.rb'), <<~RUBY)
    Shoryuken.exception_handlers = [->(error, _queue, _sqs_msg) { puts "job raised \#{error.class}" }]
  RUBY

  File.write(File.join(dir, 'config', 'initializers', 'continuation_jobs.rb'), <<~RUBY)
    module ContinuationSteps
      STEP_TWO_ITEMS = 100

      def perform
        step(:one) { puts 'step one ran' }

        step(:two, start: 0) do |step|
          puts "step two from \#{step.cursor}"

          (step.cursor...STEP_TWO_ITEMS).each do |item|
            puts "step two at \#{item}"
            sleep 0.05
            step.advance!
          end
        end

        step(:three) { puts 'step three ran' }
      end
    end

    class ResumeNowJob < ActiveJob::Base
      include ActiveJob::Continuable
      include ContinuationSteps

      self.resume_options = { wait: 0 }
    end

    class DefaultResumeJob < ActiveJob::Base
      include ActiveJob::Continuable
      include ContinuationSteps
    end

    class LateResumeJob < ActiveJob::Base
      include ActiveJob::Continuable
      include ContinuationSteps

      self.resume_options = { wait: 16.minutes }
    end
  RUBY
end

def run_app(dir, queue, signal:, &condition)
  run_shoryuken_until(
    '-R', '-q', queue,
    signal: signal,
    env: { 'RUBYOPT' => '-rbundler/setup', 'RAILS_ENV' => 'production' },
    chdir: dir,
    &condition
  )
end

def last_step_two_item(output)
  output.scan(/^step two at (\d+)$/).flatten.map(&:to_i).max
end

app_dir = Dir.mktmpdir
at_exit { FileUtils.remove_entry(app_dir) }

write_rails_app(app_dir)
load File.join(app_dir, 'config', 'initializers', 'continuation_jobs.rb')

# --- signal stop and resume ---

%w[USR1 TERM].each do |signal|
  with_queue_and_dir do |queue, _dir|
    ResumeNowJob.set(queue: queue).perform_later

    status, output = run_app(app_dir, queue, signal: signal) { |log, _pid| log.include?('step two at 2') }

    assert(status.success?, "#{signal}: shoryuken must exit cleanly, got #{status.inspect}: #{output}")
    refute(output.include?('step three ran'), "#{signal}: the job must stop in step two: #{output}")
    refute(output.include?('job raised'), "#{signal}: the interrupted job must not fail: #{output}")
    assert_equal(
      { visible: 1, in_flight: 0 },
      queue_counts(queue),
      "#{signal}: only the resume message must be left: #{output}"
    )

    cursor = last_step_two_item(output) + 1

    status, output = run_app(app_dir, queue, signal: 'TERM') { |log, _pid| log.include?('step three ran') }

    assert(status.success?, "#{signal}: the resumed run must exit cleanly, got #{status.inspect}: #{output}")
    refute(output.include?('step one ran'), "#{signal}: the resumed job must skip step one: #{output}")
    assert_includes(output, "step two from #{cursor}", "#{signal}: the job must resume at its cursor: #{output}")
    assert_equal(0, queue_size(queue), "#{signal}: the resumed job must be deleted: #{output}")
  end
end

# --- TSTP does not interrupt ---

with_queue_and_dir do |queue, _dir|
  ResumeNowJob.set(queue: queue).perform_later

  tstp_sent = false
  status, output = run_app(app_dir, queue, signal: 'TERM') do |log, pid|
    tstp_sent ||= log.include?('step two at 2') && Process.kill('TSTP', pid)
    log.include?('step three ran')
  end

  assert(status.success?, "TSTP: shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal(1, output.scan('step two from').size, "TSTP: the job must not be interrupted: #{output}")
  assert_equal(0, queue_size(queue), "TSTP: the finished job must be deleted and not enqueued again: #{output}")
end

# --- FIFO queue with the default resume wait ---

with_queue_and_dir(fifo: true, attributes: { 'VisibilityTimeout' => '10' }) do |queue, _dir|
  DefaultResumeJob.set(queue: queue).perform_later

  status, output = run_app(app_dir, queue, signal: 'USR1') { |log, _pid| log.include?('step two at 2') }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'job raised Shoryuken::Errors::FifoDelayNotSupportedError')
  assert_equal(
    { visible: 0, in_flight: 1 },
    queue_counts(queue),
    "the message must be kept for a retry and no resume sent: #{output}"
  )

  status, output = run_app(app_dir, queue, signal: 'TERM') { |log, _pid| log.include?('step three ran') }

  assert(status.success?, "the second run must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'step one ran', "the job must restart from its first step: #{output}")
  assert_includes(output, 'step two from 0', "the job must restart from its first step: #{output}")
  assert_equal(0, queue_size(queue), "the job must be deleted once it completes: #{output}")
end

# --- resume wait over 15 minutes ---

with_queue_and_dir do |queue, _dir|
  LateResumeJob.set(queue: queue).perform_later

  status, output = run_app(app_dir, queue, signal: 'USR1') { |log, _pid| log.include?('step two at 2') }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'job raised Shoryuken::Errors::InvalidDelayError')
  assert_equal(
    { visible: 0, in_flight: 1, delayed: 0 },
    queue_counts(queue, delayed: true),
    "the message must be kept and no resume sent: #{output}"
  )
end
