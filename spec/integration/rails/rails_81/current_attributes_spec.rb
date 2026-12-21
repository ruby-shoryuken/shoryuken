# frozen_string_literal: true

# This spec tests `Shoryuken::ActiveJob::CurrentAttributes.persist` in a Rails 8.1 app run with
# `shoryuken start -R`, without and with `Shoryuken.enable_reloading`: the job sees the attributes the
# enqueue carried, inside the Rails executor, and a nested `ActiveJob::Base.execute` inside the job sees
# what the job set, not a second restore.
#
# It used to see no attributes without `Shoryuken.enable_reloading`: Active Job wraps every execute in
# the Rails executor, which clears CurrentAttributes when it starts, so the restore done before
# `ActiveJob::Base.execute` was already undone when the job ran.

setup_sqs

def write_current_attributes_app(dir, queue)
  FileUtils.mkdir_p(File.join(dir, 'config', 'initializers'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'models'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'jobs'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_job/railtie'
    require 'shoryuken'
    require 'shoryuken/active_job/current_attributes'

    module CurrentAttributesApp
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

  File.write(File.join(dir, 'config', 'initializers', 'shoryuken.rb'), <<~RUBY)
    $stdout.sync = true

    # Loading ActiveJob::Base here makes the Active Job railtie register its execute wrap before persist appends its
    # restore callback, so the callback runs inside the wrap
    ActiveJob::Base.queue_adapter = :shoryuken
    Shoryuken::ActiveJob::CurrentAttributes.persist('Current')
    Shoryuken.enable_reloading = ENV.key?('SHORYUKEN_RELOAD')
  RUBY

  File.write(File.join(dir, 'app', 'models', 'current.rb'), <<~RUBY)
    class Current < ActiveSupport::CurrentAttributes
      attribute :user
    end
  RUBY

  File.write(File.join(dir, 'app', 'jobs', 'current_job.rb'), <<~RUBY)
    class CurrentJob < ActiveJob::Base
      queue_as '#{queue}'

      def perform
        puts "user: \#{Current.user.inspect}, executor active: \#{Rails.application.executor.active?}"
        Current.user = 'changed'
        ActiveJob::Base.execute(NestedCurrentJob.new.serialize)
      end
    end
  RUBY

  File.write(File.join(dir, 'app', 'jobs', 'nested_current_job.rb'), <<~RUBY)
    class NestedCurrentJob < ActiveJob::Base
      def perform
        puts "nested user: \#{Current.user.inspect}"
      end
    end
  RUBY

  File.write(File.join(dir, 'enqueue.rb'), <<~RUBY)
    require_relative 'config/environment'

    Current.set(user: ARGV[0]) { CurrentJob.perform_later }
  RUBY
end

with_queue_and_dir do |queue, dir|
  write_current_attributes_app(dir, queue)
  env = { 'RUBYOPT' => '-rbundler/setup' }

  # --- without Shoryuken.enable_reloading ---

  status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue.rb'), 'enq-plain', env: env, chdir: dir)

  assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
  assert_equal(1, queue_size(queue), "the job must be enqueued: #{output}")

  status, output = run_shoryuken_until('-R', '-q', queue, env: env, chdir: dir) { |log, _pid| log.include?('user: ') }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'user: "enq-plain", executor active: true')
  assert_includes(output, 'nested user: "changed"')
  assert_equal(0, queue_size(queue), "the job must be performed and deleted: #{output}")

  # --- with Shoryuken.enable_reloading ---

  status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue.rb'), 'enq-reload', env: env, chdir: dir)

  assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
  assert_equal(1, queue_size(queue), "the job must be enqueued: #{output}")

  status, output = run_shoryuken_until(
    '-R', '-q', queue, env: env.merge('SHORYUKEN_RELOAD' => '1'), chdir: dir
  ) { |log, _pid| log.include?('user: ') }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'user: "enq-reload", executor active: true')
  assert_includes(output, 'nested user: "changed"')
  assert_equal(0, queue_size(queue), "the job must be performed and deleted: #{output}")
end
