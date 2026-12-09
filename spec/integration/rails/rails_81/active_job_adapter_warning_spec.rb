# frozen_string_literal: true

# This spec tests the boot warning of `shoryuken start -R` and `shoryuken check -R` in a Rails app whose Active Job
# queue adapter is not Shoryuken. A new Rails 8 app writes config.active_job.queue_adapter = :solid_queue into
# config/environments/production.rb, which overrides an adapter set in config/application.rb. The jobs then go to
# another backend: retry_on retries, continuation resumes and jobs enqueued from a job never reach SQS.
#
# The warning names the adapter and the environment file. It reads the adapter without connecting, so no backend is
# contacted. With the adapter set to Shoryuken it does not show, and `check -R` still prints `Configuration OK` and
# exits 0. The worker runs in every case.

setup_sqs

def write_adapter_warning_app(dir, queue)
  FileUtils.mkdir_p(File.join(dir, 'config', 'environments'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'workers'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_job/railtie'

    module AdapterWarningApp
      class Application < Rails::Application
        config.root = '#{dir}'
        config.logger = Logger.new(nil)
        config.secret_key_base = 'adapter-warning-app'
        config.active_job.queue_adapter = :shoryuken
      end
    end
  RUBY

  File.write(File.join(dir, 'config', 'environment.rb'), <<~RUBY)
    require_relative 'application'

    Rails.application.initialize!
  RUBY

  File.write(File.join(dir, 'config', 'environments', 'production.rb'), <<~RUBY)
    Rails.application.configure do
      config.eager_load = true
      config.active_job.queue_adapter = ENV.fetch('AJ_ADAPTER', 'shoryuken').to_sym
    end
  RUBY

  File.write(File.join(dir, 'config', 'shoryuken.yml'), <<~YAML)
    concurrency: 1
    queues:
      - #{queue}
  YAML

  File.write(File.join(dir, 'app', 'workers', 'adapter_warning_worker.rb'), <<~RUBY)
    $stdout.sync = true

    class AdapterWarningWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, body)
        puts "worker ran: \#{body}"
      end
    end
  RUBY
end

def run_adapter_warning_app(dir, queue, env)
  Shoryuken::Client.queues(queue).send_message(message_body: 'job')

  env = { 'RUBYOPT' => '-rbundler/setup', 'RAILS_ENV' => 'production' }.merge(env)

  status, output = run_shoryuken_until('-R', '-C', 'config/shoryuken.yml', env: env, chdir: dir) do |log, _pid|
    log.include?('worker ran')
  end

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'worker ran: job')

  output
end

with_queue_and_dir do |queue, dir|
  write_adapter_warning_app(dir, queue)

  output = run_adapter_warning_app(dir, queue, 'AJ_ADAPTER' => 'async')
  assert_includes(
    output,
    'WARN: Active Job uses ActiveJob::QueueAdapters::AsyncAdapter, not the Shoryuken adapter: retry_on retries, ' \
    'continuation resumes and jobs enqueued from jobs will not go to SQS. ' \
    'Set config.active_job.queue_adapter = :shoryuken in config/application.rb and check ' \
    'config/environments/production.rb for an override; a new Rails 8 app sets :solid_queue in ' \
    'config/environments/production.rb'
  )

  output = run_adapter_warning_app(dir, queue, 'AJ_ADAPTER' => 'shoryuken')
  refute(output.include?('not the Shoryuken adapter'), "the Shoryuken adapter must not warn: #{output}")

  status, output = run_shoryuken_command_until_exit(
    'check', '-R', '-C', 'config/shoryuken.yml',
    env: { 'RUBYOPT' => '-rbundler/setup', 'RAILS_ENV' => 'production', 'AJ_ADAPTER' => 'async' }, chdir: dir
  )
  assert(status.success?, "check -R must exit 0 despite the warning, got #{status.inspect}: #{output}")
  assert_includes(output, 'not the Shoryuken adapter')
  assert_includes(output, 'Configuration OK')
end
