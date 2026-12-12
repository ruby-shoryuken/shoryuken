# frozen_string_literal: true

# This spec tests a Rails app that requires shoryuken before it boots, as
# Bundler.require does, and sets `config.active_job.queue_adapter` and
# `config.active_job.queue_name_prefix` in `config/initializers`.
#
# It used to load ActiveJob::Base when shoryuken was required, so Rails copied
# config.active_job onto it before the initializers ran: the app kept Rails'
# default adapter and no prefix, in the app and in `shoryuken -R`.
#
# The app enqueues a job through the :shoryuken adapter to the prefixed queue,
# and `shoryuken start -R` polls that queue and performs the job.

setup_sqs

PREFIX = 'initializer'
JOB_QUEUE = DT.queue

def write_rails_app(dir)
  FileUtils.mkdir_p(File.join(dir, 'config', 'initializers'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'jobs'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_job/railtie'
    require 'shoryuken'

    module InitializerConfigApp
      class Application < Rails::Application
        config.root = '#{dir}'
        config.logger = Logger.new(nil)
        config.eager_load = false
      end
    end
  RUBY

  File.write(File.join(dir, 'config', 'environment.rb'), <<~RUBY)
    require_relative 'application'

    Rails.application.initialize!
  RUBY

  File.write(File.join(dir, 'config', 'initializers', 'active_job.rb'), <<~RUBY)
    Rails.application.config.active_job.queue_adapter = :shoryuken
    Rails.application.config.active_job.queue_name_prefix = '#{PREFIX}'
    Shoryuken.active_job_queue_name_prefixing = true
  RUBY

  File.write(File.join(dir, 'app', 'jobs', 'initializer_config_job.rb'), <<~RUBY)
    class InitializerConfigJob < ActiveJob::Base
      queue_as '#{JOB_QUEUE}'

      def perform(body)
        $stdout.puts "job ran: \#{body}"
        $stdout.flush
      end
    end
  RUBY

  File.write(File.join(dir, 'enqueue.rb'), <<~RUBY)
    require_relative 'config/environment'

    puts "adapter=\#{ActiveJob::Base.queue_adapter.class} prefix=\#{ActiveJob::Base.queue_name_prefix.inspect}"
    InitializerConfigJob.perform_later('from the app')
  RUBY
end

with_queue_name(base: "#{PREFIX}_#{JOB_QUEUE}") do |queue|
  create_test_queue(queue)

  Dir.mktmpdir do |dir|
    write_rails_app(dir)
    env = { 'RUBYOPT' => '-rbundler/setup' }

    status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue.rb'), env: env, chdir: dir)

    assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
    assert_includes(output, "adapter=ActiveJob::QueueAdapters::ShoryukenAdapter prefix=#{PREFIX.inspect}")
    assert_equal(1, queue_size(queue), "the job must be sent to the prefixed queue: #{output}")

    status, output = run_shoryuken_until('-R', '-q', JOB_QUEUE, env: env, chdir: dir) do |log, _pid|
      log.include?('job ran')
    end

    assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
    assert_includes(output, 'job ran: from the app')
    assert_equal(0, queue_size(queue), "the job must be performed and deleted: #{output}")
  end
end
