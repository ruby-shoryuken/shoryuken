# frozen_string_literal: true

# This spec tests that `shoryuken start -R` eager loads the gem after the Rails initializers ran: the adapter
# and the queue name prefix set in an initializer take effect, a job runs, and at `:startup` only the gem's
# own Active Job files are left lazy. It runs with `-w`: loading the gem must not warn about a circular require.
#
# It used to leave the gem's files to autoload: at `:startup` most constants under `Shoryuken` were still
# autoloads.

setup_sqs

PREFIX = 'eagerload'
JOB_QUEUE = DT.queue

def write_rails_app(dir, lazy_file)
  FileUtils.mkdir_p(File.join(dir, 'config', 'initializers'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'jobs'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_job/railtie'
    require 'shoryuken'

    module EagerLoadApp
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

  File.write(File.join(dir, 'config', 'initializers', 'lazy_walk.rb'), <<~RUBY)
    # Records the constants under mod that are still autoloads, without loading anything
    def lazy_constants(mod, out, path)
      mod.constants(false).sort.each do |name|
        if mod.autoload?(name, false)
          out << "\#{path}::\#{name}"
        else
          value = mod.const_get(name, false)
          if value.is_a?(Module) && value.name&.start_with?("\#{path}::")
            lazy_constants(value, out, "\#{path}::\#{name}")
          end
        end
      end
      out
    end

    Shoryuken.on(:startup) do
      File.write('#{lazy_file}', lazy_constants(Shoryuken, [], 'Shoryuken').join(','))
    end
  RUBY

  File.write(File.join(dir, 'app', 'jobs', 'eager_load_job.rb'), <<~RUBY)
    class EagerLoadJob < ActiveJob::Base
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
    EagerLoadJob.perform_later('from the app')
  RUBY
end

with_queue_name(base: "#{PREFIX}_#{JOB_QUEUE}") do |queue|
  create_test_queue(queue)

  Dir.mktmpdir do |dir|
    lazy_file = File.join(dir, 'lazy.txt')
    write_rails_app(dir, lazy_file)
    env = { 'RUBYOPT' => '-w -rbundler/setup' }

    status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue.rb'), env: env, chdir: dir)

    assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
    assert_includes(output, "adapter=ActiveJob::QueueAdapters::ShoryukenAdapter prefix=#{PREFIX.inspect}")
    assert_equal(1, queue_size(queue), "the job must be sent to the prefixed queue: #{output}")

    status, output = run_shoryuken_until('-R', '-q', JOB_QUEUE, env: env, chdir: dir) do |log|
      File.exist?(lazy_file) && log.include?('job ran')
    end

    assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
    assert_equal(
      'Shoryuken::ActiveJob::CurrentAttributes',
      File.read(lazy_file),
      "at :startup only the gem files that need Active Job may still be autoloads, got: #{File.read(lazy_file)}"
    )
    assert_includes(output, 'job ran: from the app')
    assert_equal(0, queue_size(queue), 'the job must be performed and deleted')
    refute(output.include?('circular require'), "starting under -w must not warn about a circular require: #{output}")
  end
end
