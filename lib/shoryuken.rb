# frozen_string_literal: true

require 'aws-sdk-sqs'
require 'erb'
require 'json'
require 'logger'
require 'time'
require 'concurrent'
require 'forwardable'
require 'zeitwerk'
require 'yaml'

# Set up Zeitwerk loader
loader = Zeitwerk::Loader.for_gem
# for_gem roots the loader at the path this file was loaded by; __dir__ resolves symlinks.
loader.ignore("#{File.dirname(__FILE__)}/active_job")
loader.setup

# Shoryuken is a super efficient AWS SQS thread based message processor.
# It provides a simple interface to process SQS messages using Ruby workers.
module Shoryuken
  extend SingleForwardable

  # Returns the global Shoryuken configuration options instance.
  # This is used internally for storing and accessing configuration settings.
  #
  # @return [Shoryuken::Options] The global options instance
  def self.shoryuken_options
    @_shoryuken_options ||= Shoryuken::Options.new
  end

  # Checks if the Shoryuken server is running and healthy. A server is considered healthy when all configured processing
  # groups are running and able to process messages.
  #
  # @return [Boolean] true if the server is healthy
  def self.healthy?
    Shoryuken::Runner.instance.healthy?
  end

  # Guards lazy initialization of the instrumentation monitor so the first concurrent access (dispatch + processor
  # threads) can't create, and lose subscribers across, multiple monitor instances.
  MONITOR_MUTEX = Mutex.new

  # Returns the global instrumentation monitor.
  # Use this to subscribe to Shoryuken lifecycle events.
  #
  # @return [Shoryuken::Instrumentation::Notifications] the monitor instance
  #
  # @example Subscribe to message processing events
  #   Shoryuken.monitor.subscribe('message.processed') do |event|
  #     StatsD.timing('shoryuken.process_time', event.duration * 1000)
  #   end
  #
  # @example Subscribe to all events
  #   Shoryuken.monitor.subscribe do |event|
  #     logger.info("Event: #{event.name}")
  #   end
  def self.monitor
    return @_monitor if @_monitor

    MONITOR_MUTEX.synchronize do
      @_monitor ||= Instrumentation::Notifications.new
    end
  end

  # Resets the monitor instance (useful for testing)
  #
  # @return [void]
  # @api private
  def self.reset_monitor!
    MONITOR_MUTEX.synchronize { @_monitor = nil }
  end

  def_delegators(
    :shoryuken_options,
    :active_job?,
    :add_group,
    :groups,
    :add_queue,
    :ungrouped_queues,
    :thread_priority,
    :thread_priority=,
    :worker_registry,
    :worker_registry=,
    :worker_executor,
    :worker_executor=,
    :launcher_executor,
    :launcher_executor=,
    :polling_strategy,
    :resolve_polling_strategy,
    :start_callback,
    :start_callback=,
    :stop_callback,
    :stop_callback=,
    :active_job_queue_name_prefixing?,
    :active_job_queue_name_prefixing=,
    :active_job_fifo_message_deduplication?,
    :active_job_fifo_message_deduplication=,
    :fifo_message_deduplication?,
    :fifo_message_deduplication=,
    :sqs_client,
    :sqs_client=,
    :sqs_client_receive_message_opts,
    :sqs_client_receive_message_opts=,
    :receive_message_opts_for,
    :receive_message_opts_raw,
    :queue_group,
    :exception_handlers,
    :exception_handlers=,
    :options,
    :logger,
    :logger=,
    :register_worker,
    :configure,
    :configure_server,
    :server?,
    :server_middleware,
    :configure_client,
    :client_middleware,
    :default_worker_options,
    :default_worker_options=,
    :on_start,
    :on_stop,
    :on,
    :cache_visibility_timeout?,
    :cache_visibility_timeout=,
    :reloader,
    :reloader=,
    :enable_reloading,
    :enable_reloading=,
    :delay
  )
end

if Shoryuken.active_job?
  Shoryuken::ActiveJobRegistration.register
elsif defined?(ActiveSupport) || Gem.loaded_specs.key?('activejob')
  # Active Job may load after this gem. Its load hook lives in ActiveSupport, which Active Job itself
  # requires, so registering there covers both require orders. Rails runs before_configuration before the
  # application class body, which may name an adapter constant before ActiveJob::Base loads.
  require 'active_support'
  ActiveSupport.on_load(:active_job) { Shoryuken::ActiveJobRegistration.register }
  ActiveSupport.on_load(:before_configuration) { Shoryuken::ActiveJobRegistration.register if Shoryuken.active_job? }
end
