# frozen_string_literal: true

# This spec tests the boot warning of `shoryuken start -R` and
# `shoryuken check -R` in a Rails app with ActiveRecord when the total
# concurrency of all groups is larger than the ActiveRecord connection
# pool. A new Rails 8.1 app has a pool of 5 and Shoryuken a default
# concurrency of 25, so jobs that wait longer than the checkout timeout
# (5 s by default) for a free connection fail with
# ActiveRecord::ConnectionTimeoutError.
#
# The warning names both numbers and `max_connections`. It reads the pool
# size from config/database.yml without connecting, so no database file is
# created. With a pool as large as the total concurrency, without
# ActiveRecord or without config/database.yml, it does not show. The worker
# still runs in every case. `check -R` logs the warning and still reports a
# valid configuration: it is not returned as a problem.

setup_sqs

def write_database_pool_app(dir, default_queue, group_queue)
  FileUtils.mkdir_p(File.join(dir, 'config', 'environments'))
  FileUtils.mkdir_p(File.join(dir, 'app', 'workers'))

  File.write(File.join(dir, 'config', 'application.rb'), <<~RUBY)
    require 'rails'
    require 'active_record/railtie' if ENV['WITH_ACTIVE_RECORD']

    module DatabasePoolApp
      class Application < Rails::Application
        config.root = '#{dir}'
        config.logger = Logger.new(nil)
        config.secret_key_base = 'database-pool-app'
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
    end
  RUBY

  File.write(File.join(dir, 'config', 'database.yml'), <<~YAML)
    production:
      adapter: sqlite3
      database: db/production.sqlite3
      max_connections: <%= ENV.fetch('DB_MAX_CONNECTIONS') %>
  YAML

  File.write(File.join(dir, 'config', 'shoryuken.yml'), <<~YAML)
    concurrency: 3
    queues:
      - #{default_queue}
    groups:
      other:
        concurrency: 4
        queues:
          - #{group_queue}
  YAML

  File.write(File.join(dir, 'app', 'workers', 'database_pool_worker.rb'), <<~RUBY)
    $stdout.sync = true

    class DatabasePoolWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{default_queue}', auto_delete: true

      def perform(_sqs_msg, body)
        puts "worker ran: \#{body}"
      end
    end

    class DatabasePoolGroupWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{group_queue}', auto_delete: true

      def perform(_sqs_msg, body)
        puts "group worker ran: \#{body}"
      end
    end
  RUBY
end

def run_database_pool_app(dir, queue, env)
  Shoryuken::Client.queues(queue).send_message(message_body: 'job')

  env = { 'RUBYOPT' => '-rbundler/setup', 'RAILS_ENV' => 'production' }.merge(env)

  status, output = run_shoryuken_until('-R', '-C', 'config/shoryuken.yml', env: env, chdir: dir) do |log, _pid|
    log.include?('worker ran')
  end

  assert(status.success?, "shoryuken must exit cleanly, got #{status.inspect}: #{output}")
  assert_includes(output, 'worker ran: job')

  output
end

def run_database_pool_check(dir, env)
  env = { 'RUBYOPT' => '-rbundler/setup', 'RAILS_ENV' => 'production' }.merge(env)

  run_shoryuken_command_until_exit('check', '-R', '-C', 'config/shoryuken.yml', env: env, chdir: dir)
end

with_queue_and_dir do |default_queue, dir|
  with_queue_and_dir do |group_queue, _|
    write_database_pool_app(dir, default_queue, group_queue)

    output = run_database_pool_app(
      dir, default_queue, 'WITH_ACTIVE_RECORD' => '1', 'DB_MAX_CONNECTIONS' => '5'
    )
    assert_includes(
      output,
      'WARN: Total concurrency 7 is larger than the ActiveRecord connection pool size 5, ' \
      'so jobs that use the database can fail with ActiveRecord::ConnectionTimeoutError. ' \
      'Set max_connections (pool before Rails 8.1) in config/database.yml to at least 7'
    )
    refute(
      File.exist?(File.join(dir, 'db', 'production.sqlite3')),
      'the check must read the pool size without connecting to the database'
    )

    output = run_database_pool_app(
      dir, default_queue, 'WITH_ACTIVE_RECORD' => '1', 'DB_MAX_CONNECTIONS' => '7'
    )
    refute(output.include?('connection pool'), "a pool of 7 fits a total concurrency of 7: #{output}")

    status, output = run_database_pool_check(
      dir, 'WITH_ACTIVE_RECORD' => '1', 'DB_MAX_CONNECTIONS' => '5'
    )
    assert(status.success?, "a too small pool must not fail check, got #{status.inspect}: #{output}")
    assert_includes(output, 'Configuration OK')
    assert_includes(
      output,
      'WARN: Total concurrency 7 is larger than the ActiveRecord connection pool size 5, ' \
      'so jobs that use the database can fail with ActiveRecord::ConnectionTimeoutError. ' \
      'Set max_connections (pool before Rails 8.1) in config/database.yml to at least 7'
    )
    refute(
      File.exist?(File.join(dir, 'db', 'production.sqlite3')),
      'check must read the pool size without connecting to the database'
    )

    status, output = run_database_pool_check(
      dir, 'WITH_ACTIVE_RECORD' => '1', 'DB_MAX_CONNECTIONS' => '7'
    )
    assert(status.success?, "check must exit cleanly, got #{status.inspect}: #{output}")
    refute(output.include?('connection pool'), "a pool of 7 fits a total concurrency of 7: #{output}")

    output = run_database_pool_app(dir, default_queue, 'DB_MAX_CONNECTIONS' => '1')
    refute(output.include?('connection pool'), "without ActiveRecord there is no pool to check: #{output}")

    FileUtils.rm(File.join(dir, 'config', 'database.yml'))
    output = run_database_pool_app(dir, default_queue, 'WITH_ACTIVE_RECORD' => '1')
    refute(output.include?('connection pool'), "without a database configuration there is no pool: #{output}")
  end
end
