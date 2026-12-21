# frozen_string_literal: true

# This spec tests `Shoryuken::ActiveJob::CurrentAttributes.persist` in a Rails 8.1 app run with
# `shoryuken start -R`, without and with `Shoryuken.enable_reloading`: the job sees the attributes the
# enqueue carried, inside the Rails executor, and a nested `ActiveJob::Base.execute` inside the job sees
# what the job set, not a second restore.
#
# It used to see no attributes without `Shoryuken.enable_reloading`: Active Job wraps every execute in
# the Rails executor, which clears CurrentAttributes when it starts, so the restore done before
# `ActiveJob::Base.execute` was already undone when the job ran.
#
# A third run persists in the usual Rails load order: the queue adapter configured in application.rb and
# `persist` run while ActiveJob::Base is still autoloadable. A fourth run halts one job's execute with a
# prepended callback, so the restore callback never runs for it, and checks a later plain execute on the
# same processor thread does not restore that job's attributes.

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
        config.active_job.queue_adapter = :shoryuken if ENV['LOAD_ORDER'] == 'default'
      end
    end
  RUBY

  File.write(File.join(dir, 'config', 'environment.rb'), <<~RUBY)
    require_relative 'application'

    Rails.application.initialize!
  RUBY

  File.write(File.join(dir, 'config', 'initializers', 'shoryuken.rb'), <<~RUBY)
    $stdout.sync = true

    if ENV['LOAD_ORDER'] == 'default'
      # The usual setup: the queue adapter is configured in application.rb and ActiveJob::Base has not loaded yet
      raise 'ActiveJob::Base must still be autoloadable here' if ActiveJob.autoload?(:Base).nil?

      Shoryuken::ActiveJob::CurrentAttributes.persist('Current')
    else
      # Loading ActiveJob::Base here makes the Active Job railtie register its execute wrap before persist appends
      # its restore callback, so the callback runs inside the wrap
      ActiveJob::Base.queue_adapter = :shoryuken
      Shoryuken::ActiveJob::CurrentAttributes.persist('Current')
    end
    Shoryuken.enable_reloading = ENV.key?('SHORYUKEN_RELOAD')

    if ENV['HALT_TEST'] == '1'
      # Halts the first execute after boot, the Shoryuken job's, so the restore callback never runs for it,
      # and routes plain messages to ProbeWorker. An execute callback cannot see the job: the target is
      # ActiveJob::Callbacks and the job deserializes inside the inner block.
      $halt_remaining = 1
      ActiveJob::Callbacks.singleton_class.set_callback(:execute, :around, prepend: true) do |_, inner|
        if $halt_remaining > 0
          $halt_remaining -= 1
          next
        end

        inner.call
      end

      class ProbeWorker
        include Shoryuken::Worker

        shoryuken_options auto_delete: true

        # Runs a plain ActiveJob::Base.execute, outside the Shoryuken job wrapper, to see what the thread carries
        def perform(_sqs_msg, _body)
          ActiveJob::Base.execute(ProbeJob.new.serialize)
        end
      end

      Shoryuken.register_worker('#{queue}', Shoryuken::ActiveJob::JobWrapper)
      Shoryuken.register_worker('#{queue}', ProbeWorker)
    end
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

  File.write(File.join(dir, 'app', 'jobs', 'halt_job.rb'), <<~RUBY)
    class HaltJob < ActiveJob::Base
      queue_as '#{queue}'

      def perform
        puts 'halt performed'
      end
    end
  RUBY

  File.write(File.join(dir, 'app', 'jobs', 'probe_job.rb'), <<~RUBY)
    class ProbeJob < ActiveJob::Base
      def perform
        puts "probe user: \#{Current.user.inspect}"
      end
    end
  RUBY

  File.write(File.join(dir, 'enqueue.rb'), <<~RUBY)
    require_relative 'config/environment'

    Current.set(user: ARGV[0]) { CurrentJob.perform_later }
  RUBY

  File.write(File.join(dir, 'enqueue_halt.rb'), <<~RUBY)
    require_relative 'config/environment'

    Current.set(user: ARGV[0]) { HaltJob.perform_later }
  RUBY
end

# Enqueues with the user set to label, runs the processor, and asserts the job saw the attribute inside the executor
def run_restore_case(dir, queue, env, label)
  status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue.rb'), label, env: env, chdir: dir)

  assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
  assert_equal(1, queue_size(queue), "the job must be enqueued: #{output}")

  status, output = run_shoryuken_until('-R', '-q', queue, env: env, chdir: dir) { |log, _pid| log.include?('user: ') }

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, %(user: "#{label}", executor active: true))
  assert_includes(output, 'nested user: "changed"')
  assert_equal(0, queue_size(queue), "the job must be performed and deleted: #{output}")
end

# Runs a job whose execute halts, then a plain execute on the same thread, and asserts it sees no attributes
def run_halt_case(dir, queue, env)
  status, output = run_ruby_script_until_exit(File.join(dir, 'enqueue_halt.rb'), 'enq-halt', env: env, chdir: dir)

  assert(status.success?, "the app must boot and enqueue, got #{status.inspect}: #{output}")
  assert_equal(1, queue_size(queue), "the job must be enqueued: #{output}")

  # The probe goes in once the halted job is gone, so the plain execute always runs after the halted one
  probe_sent = false
  status, output = run_shoryuken_until('-R', '-q', queue, env: env, chdir: dir) do |log, _pid|
    if !probe_sent && queue_size(queue).zero?
      probe_sent = true
      Shoryuken::Client.queues(queue).send_message(
        message_body: 'probe',
        message_attributes: { 'shoryuken_class' => { string_value: 'ProbeWorker', data_type: 'String' } }
      )
    end

    log.include?('probe user: ')
  end

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  refute(output.include?('halt performed'), "the halting callback must stop the job: #{output}")
  assert_includes(output, 'probe user: nil')
  assert_equal(0, queue_size(queue), "both messages must be performed and deleted: #{output}")
end

with_queue_and_dir do |queue, dir|
  write_current_attributes_app(dir, queue)
  env = { 'RUBYOPT' => '-rbundler/setup' }

  # --- without Shoryuken.enable_reloading ---
  run_restore_case(dir, queue, env, 'enq-plain')

  # --- with Shoryuken.enable_reloading ---
  run_restore_case(dir, queue, env.merge('SHORYUKEN_RELOAD' => '1'), 'enq-reload')

  # --- the usual Rails load order: adapter configured in application.rb, persist before ActiveJob::Base loads ---
  run_restore_case(dir, queue, env.merge('LOAD_ORDER' => 'default'), 'enq-default')

  # --- a halted execute must not leak its job data to a later execute on the same thread ---
  run_halt_case(dir, queue, env.merge('HALT_TEST' => '1'))
end
