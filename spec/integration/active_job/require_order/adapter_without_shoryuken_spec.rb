# frozen_string_literal: true

# This spec tests that a process which requires an ActiveJob adapter file
# without requiring 'shoryuken' first loads both adapters and enqueues a job,
# with no circular require warning. A process that requires only 'shoryuken'
# after 'active_job' still gets both adapters.
#
# Regression: requiring active_job/queue_adapters/shoryuken_adapter (or the
# concurrent send adapter) before 'shoryuken' raised NameError for
# ActiveJob::QueueAdapters::ShoryukenAdapter.

setup_sqs

def write_script(dir, required_file, adapter, queue)
  File.join(dir, 'enqueue.rb').tap do |script|
    File.write(script, <<~RUBY)
      require 'active_job'
      require '#{required_file}'

      class RequireOrderJob < ActiveJob::Base
        queue_as '#{queue}'

        def perform; end
      end

      adapter = #{adapter}
      ActiveJob::Base.queue_adapter = adapter
      RequireOrderJob.perform_later
      adapter.wait_for_pending_sends if adapter.respond_to?(:wait_for_pending_sends)

      puts ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.superclass
    RUBY
  end
end

{
  'active_job/queue_adapters/shoryuken_adapter' => ':shoryuken',
  'active_job/queue_adapters/shoryuken_concurrent_send_adapter' =>
    'ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.new',
  'shoryuken' => ':shoryuken'
}.each do |required_file, adapter|
  with_queue_and_dir do |queue, dir|
    script = write_script(dir, required_file, adapter, queue)
    status, output = run_ruby_script_until_exit(script, env: { 'RUBYOPT' => '-rbundler/setup -w' })

    assert(status.success?, "#{required_file}: #{output}")
    assert_includes(output, 'ActiveJob::QueueAdapters::ShoryukenAdapter')
    refute(output.include?('circular require'), output)
    assert_equal(1, queue_size(queue))
  end
end
