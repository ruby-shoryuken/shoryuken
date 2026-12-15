# frozen_string_literal: true

# This spec tests that a process which requires an ActiveJob adapter file
# without requiring 'shoryuken' first loads both adapters and enqueues a job,
# with no circular require warning. A process that requires only 'shoryuken'
# after 'active_job' still gets both adapters. A process that requires
# 'shoryuken' before 'active_job' resolves both adapters by name too, and so
# does one that requires 'shoryuken' and then an adapter file, the job wrapper
# or the extensions while ActiveJob::Base is still lazy. Outside Bundler, a
# process that loads active_support before shoryuken resolves the adapter too.
#
# Regression: requiring active_job/queue_adapters/shoryuken_adapter (or the
# concurrent send adapter) before 'shoryuken' raised NameError for
# ActiveJob::QueueAdapters::ShoryukenAdapter.
#
# It used to raise NameError for the adapter constant when 'shoryuken' was
# required before 'active_job' and the adapter was set by name: the adapters
# were registered only when Active Job was already loaded when Shoryuken loaded.

setup_sqs

def write_script(dir, requires, adapter, queue)
  File.join(dir, 'enqueue.rb').tap do |script|
    File.write(script, <<~RUBY)
      #{requires.map { |name| "require '#{name}'" }.join("\n")}

      class RequireOrderJob < ActiveJob::Base
        queue_as '#{queue}'

        def perform; end
      end

      raise 'ActiveJob extensions not loaded' unless ActiveJob::Base.method_defined?(:sqs_send_message_parameters)

      ActiveJob::Base.queue_adapter = #{adapter}
      RequireOrderJob.perform_later
      queue_adapter = ActiveJob::Base.queue_adapter
      queue_adapter.wait_for_pending_sends if queue_adapter.respond_to?(:wait_for_pending_sends)

      puts ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.superclass
    RUBY
  end
end

[
  [['active_job', 'active_job/queue_adapters/shoryuken_adapter'], ':shoryuken'],
  [['active_job', 'active_job/queue_adapters/shoryuken_concurrent_send_adapter'],
   'ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.new'],
  [%w[active_job shoryuken], ':shoryuken'],
  [%w[shoryuken active_job], ':shoryuken'],
  [%w[shoryuken active_job], ':shoryuken_concurrent_send'],
  [%w[shoryuken active_job], 'ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.new'],
  [%w[shoryuken active_job/queue_adapters/shoryuken_adapter], ':shoryuken'],
  [%w[shoryuken active_job/queue_adapters/shoryuken_concurrent_send_adapter],
   'ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.new'],
  [%w[shoryuken shoryuken/active_job/job_wrapper], ':shoryuken'],
  [%w[shoryuken active_job active_job/extensions], ':shoryuken']
].each do |requires, adapter|
  with_queue_and_dir do |queue, dir|
    script = write_script(dir, requires, adapter, queue)
    status, output = run_ruby_script_until_exit(script, env: { 'RUBYOPT' => '-rbundler/setup -w' })

    assert(status.success?, "#{requires.inspect}: #{output}")
    assert_includes(output, 'ActiveJob::QueueAdapters::ShoryukenAdapter')
    refute(output.include?('circular require'), output)
    assert_equal(1, queue_size(queue))
  end
end

# Outside Bundler Gem.loaded_specs has no activejob before it is required, so the
# ActiveSupport load hook is the only registration path for this order.
def write_active_support_first_script(dir, queue)
  File.join(dir, 'active_support_first.rb').tap do |script|
    File.write(script, <<~RUBY)
      raise 'this child must run outside Bundler' if ENV.key?('BUNDLE_GEMFILE')

      require 'active_support'
      require 'shoryuken'
      raise 'shoryuken must not load ActiveJob' if defined?(ActiveJob)

      require 'active_job'

      class SupportFirstJob < ActiveJob::Base
        queue_as '#{queue}'

        def perform; end
      end

      ActiveJob::Base.queue_adapter = :shoryuken
      SupportFirstJob.perform_later
    RUBY
  end
end

with_queue_and_dir do |queue, dir|
  script = write_active_support_first_script(dir, queue)
  Bundler.with_unbundled_env do
    status, output = run_ruby_script_until_exit(
      script,
      # with_unbundled_env strips the bundle env; GEM_PATH keeps the gems reachable when they
      # are installed into a bundle path, as CI installs them
      env: { 'RUBYOPT' => "-I#{SHORYUKEN_LIB}", 'GEM_PATH' => Gem.path.join(File::PATH_SEPARATOR) },
      chdir: dir
    )

    assert(status.success?, output)
    assert_equal(1, queue_size(queue))
  end
end
