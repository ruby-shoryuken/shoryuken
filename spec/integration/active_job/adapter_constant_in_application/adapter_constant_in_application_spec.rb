# frozen_string_literal: true

# This spec tests a Rails app that requires shoryuken before it boots, as
# Bundler.require does, and sets `config.active_job.queue_adapter` to a Shoryuken
# adapter instance in the `config/application.rb` class body, the way
# `shoryuken start -R` boots it. A Rails app without Active Job boots with
# shoryuken required too.
#
# It used to raise NameError for the adapter constant in the class body: the
# Active Job integration registered its adapter autoloads only when
# ActiveJob::Base loaded, which is after the class body runs.

setup_sqs

def write_rails_app(dir, queue, adapter)
  FileUtils.mkdir_p(File.join(dir, 'config'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'jobs'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_job/railtie'
    require 'shoryuken'

    module AdapterConstantApp
      class Application < Rails::Application
        config.root = '#{dir}'
        config.logger = Logger.new(nil)
        config.eager_load = false
        config.active_job.queue_adapter = #{adapter}
      end
    end

    puts "base_lazy=\#{!!ActiveJob.autoload?(:Base)}"
  RUBY

  File.write(File.join(dir, 'config', 'environment.rb'), <<~RUBY)
    require_relative 'application'

    Rails.application.initialize!
  RUBY

  File.write(File.join(dir, 'app', 'jobs', 'adapter_constant_job.rb'), <<~RUBY)
    class AdapterConstantJob < ActiveJob::Base
      queue_as '#{queue}'

      def perform
        $stdout.puts 'job ran'
        $stdout.flush
      end
    end
  RUBY

  File.write(File.join(dir, 'enqueue.rb'), <<~RUBY)
    require 'shoryuken'
    require_relative 'config/environment'

    puts "adapter=\#{ActiveJob::Base.queue_adapter.class}"
    AdapterConstantJob.perform_later
    queue_adapter = ActiveJob::Base.queue_adapter
    queue_adapter.wait_for_pending_sends if queue_adapter.respond_to?(:wait_for_pending_sends)
  RUBY
end

[
  'ActiveJob::QueueAdapters::ShoryukenConcurrentSendAdapter.new',
  'ActiveJob::QueueAdapters::ShoryukenAdapter.new'
].each do |adapter|
  with_queue_and_dir do |queue, dir|
    write_rails_app(dir, queue, adapter)
    env = { 'RUBYOPT' => '-rbundler/setup -w' }

    status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue.rb'), env: env, chdir: dir)

    assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
    assert_includes(output, "adapter=#{adapter.delete_suffix('.new')}")
    assert_includes(output, 'base_lazy=true')
    refute(output.include?('circular require'), output)
    assert_equal(1, queue_size(queue), "the job must be sent to the queue: #{output}")

    status, output = run_shoryuken_until('-R', '-q', queue, env: env, chdir: dir) do |log, _pid|
      log.include?('job ran')
    end

    assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
    assert_includes(output, 'job ran')
    refute(output.include?('circular require'), output)
    assert_equal(0, queue_size(queue), "the job must be performed and deleted: #{output}")
  end
end

Dir.mktmpdir do |dir|
  script = File.join(dir, 'no_active_job.rb')
  File.write(script, <<~RUBY)
    require 'shoryuken'
    require 'rails'

    class NoJobApp < Rails::Application
      config.eager_load = false
    end

    raise 'ActiveJob loaded' if defined?(ActiveJob)

    puts 'booted'
  RUBY

  status, output = run_ruby_script_until_exit(script, env: { 'RUBYOPT' => '-rbundler/setup' }, chdir: dir)

  assert(status.success?, "a Rails app without Active Job must boot, got #{status.inspect}: #{output}")
  assert_includes(output, 'booted')
end
