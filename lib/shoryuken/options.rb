# frozen_string_literal: true

module Shoryuken
  # Stores and manages all Shoryuken configuration options. This class is used internally to hold settings for workers,
  # queues, middleware, and other runtime configurations.
  class Options
    # Default configuration values for Shoryuken
    DEFAULTS = {
      thread_priority: -1,
      concurrency: 25,
      queues: [],
      aws: {},
      delay: 0.0,
      timeout: 25,
      lifecycle_events: {
        startup: [],
        dispatch: [],
        utilization_update: [],
        quiet: [],
        shutdown: [],
        stopped: []
      }
    }.freeze

    # @return [Boolean] whether to enable ActiveJob queue name prefixing
    # @return [Boolean] whether to cache SQS visibility timeout
    # @return [Hash{String => Hash}] the configured processing groups
    # @return [Proc] the code reloader proc for development environments
    # @return [Boolean] whether code reloading is enabled
    # @return [Proc, nil] callback to execute when server starts
    # @return [Proc, nil] callback to execute when server stops
    # @return [Class] the executor class for running workers
    # @return [Shoryuken::WorkerRegistry] the registry for worker classes
    # @return [Array<#call>] handlers for processing exceptions
    attr_accessor(
      :active_job_queue_name_prefixing, :active_job_fifo_message_deduplication,
      :fifo_message_deduplication,
      :cache_visibility_timeout,
      :groups, :reloader, :enable_reloading,
      :start_callback, :stop_callback, :worker_executor, :worker_registry,
      :exception_handlers
    )

    # Executor the launcher runs the dispatch loops and the workers on. When nil, the launcher uses its own
    # `Concurrent::CachedThreadPool`. It does not have to be a concurrent-ruby executor: any object with these
    # methods works:
    # - `post { ... }` runs the block on another thread and returns without waiting for it, or raises
    #   `Concurrent::RejectedExecutionError` when it rejects it. The dispatch loop posts its next cycle from inside the
    #   block, so an executor that runs it in the calling thread overflows the stack
    # - `running?` returns false once the executor is shut down
    # - `shutdown` stops accepting new blocks and lets the posted ones finish
    # - `wait_for_termination(timeout)` waits up to `timeout` seconds (nil: no limit) for the posted blocks to
    #   finish and returns true when they did
    # - `kill` stops the posted blocks that did not finish in time
    #
    # @return [#post, #running?, #shutdown, #wait_for_termination, #kill, nil] the executor used to launch workers
    attr_accessor :launcher_executor

    # @return [Hash] the default options for workers
    # @return [Aws::SQS::Client] the SQS client instance
    attr_writer :default_worker_options, :sqs_client

    # The options passed to SQS receive_message calls, keyed by queue or group name
    #
    # @return [ReceiveMessageOpts] the options
    attr_reader :sqs_client_receive_message_opts

    # Initializes a new Options instance with default values
    def initialize
      self.groups = {}
      self.worker_registry = DefaultWorkerRegistry.new
      self.exception_handlers = [DefaultExceptionHandler]
      self.active_job_queue_name_prefixing = false
      self.active_job_fifo_message_deduplication = true
      self.fifo_message_deduplication = true
      self.worker_executor = Worker::DefaultExecutor
      self.cache_visibility_timeout = false
      self.reloader = proc { |&block| block.call }
      self.enable_reloading ||= false
      # this is needed for keeping backward compatibility
      @sqs_client_receive_message_opts ||= ReceiveMessageOpts.new
    end

    # Checks if ActiveJob is available
    #
    # @return [Boolean] true if ActiveJob is defined
    def active_job?
      defined?(::ActiveJob)
    end

    # Adds a processing group with the specified concurrency and delay
    #
    # A group that already exists keeps its values, except for the ones this call passes explicitly.
    #
    # @param group [String, Symbol] the name of the group; the Symbol :default names the same group as 'default'
    # @param concurrency [Integer, nil] the number of concurrent workers for the group
    # @param delay [Float, nil] the number of seconds to pause a queue after an empty receive
    # @param polling_strategy [Class, String, nil] the polling strategy class for the group
    # @return [Hash] the group configuration
    # @raise [Errors::InvalidPollingStrategyError] if polling_strategy is not a Class, String, or nil
    def add_group(group, concurrency = nil, delay: nil, polling_strategy: nil)
      unless polling_strategy.nil? || polling_strategy.is_a?(Class) || polling_strategy.is_a?(String)
        raise Errors::InvalidPollingStrategyError, "#{polling_strategy} is not a valid polling_strategy"
      end

      group = group_name(group)
      @queue_group_index = nil

      group_options = groups[group] ||= {
        concurrency: options[:concurrency],
        delay: options[:delay],
        polling_strategy: nil,
        queues: []
      }
      # the `queues:` option creates the default group with the global values before the `groups:` option
      # is parsed: a value written on the group itself wins over them
      group_options[:concurrency] = concurrency if concurrency
      group_options[:delay] = delay if delay
      group_options[:polling_strategy] = polling_strategy if polling_strategy
      group_options
    end

    # Adds a queue to a processing group with the specified weight
    #
    # @param queue [String] the name of the queue
    # @param weight [Integer] the weight (priority) of the queue
    # @param group [String, Symbol] the name of the group to add the queue to
    # @return [void]
    def add_queue(queue, weight, group)
      group = group_name(group)
      weight.times do
        groups[group][:queues] << queue
      end
      @queue_group_index = nil
    end

    # Returns all queues from all groups
    #
    # @return [Array<String>] flat array of all queue names
    def ungrouped_queues
      groups.values.flat_map { |options| options[:queues] }
    end

    # Returns the polling strategy class for a group
    #
    # @param group [String, Symbol] the name of the group
    # @return [Class] the polling strategy class to use
    def polling_strategy(group)
      group = group_name(group)
      resolve_polling_strategy(
        groups[group].to_h[:polling_strategy] ||
        (group == 'default' ? options : options[:groups].to_h[group]).to_h[:polling_strategy]
      )
    end

    # Resolves a polling strategy setting to its class
    #
    # @param strategy [Class, String, nil] a strategy class, a built-in or constant name, or nil for the default
    # @return [Class] the polling strategy class
    # @raise [Errors::InvalidPollingStrategyError] if a String names no constant, or the value or the named
    #   constant is not a polling strategy
    def resolve_polling_strategy(strategy)
      case strategy
      when 'WeightedRoundRobin', nil # Default case
        Polling::WeightedRoundRobin
      when 'StrictPriority'
        Polling::StrictPriority
      when String
        begin
          const = Object.const_get(strategy)
        rescue NameError
          raise Errors::InvalidPollingStrategyError, "#{strategy} is not a valid polling_strategy"
        end

        polling_strategy!(const)
      else
        polling_strategy!(strategy)
      end
    end

    # Returns the polling delay for a group
    #
    # @param group [String, Symbol] the name of the group
    # @return [Float] the delay in seconds
    def delay(group)
      groups[group_name(group)].to_h.fetch(:delay, options[:delay]).to_f
    end

    # Returns the SQS client, initializing a default one from {#aws_options} if needed
    #
    # @return [Aws::SQS::Client] the SQS client
    def sqs_client
      @sqs_client ||= Aws::SQS::Client.new(aws_options)
    end

    # Returns the options the default SQS client is built with: options[:aws] when it is set or a config file was
    # loaded, else the aws section of config/shoryuken.yml. A default file that cannot be read is skipped with a warning
    #
    # @api private
    # @return [Hash] the options for Aws::SQS::Client.new
    def aws_options
      return options[:aws] if options[:config_file] || !options[:aws].to_h.empty?

      path = default_config_file
      return {} unless File.file?(path)

      aws = EnvironmentLoader.read_config_file(path)[:aws]
      return aws if aws.is_a?(Hash)

      logger.warn("The aws section of #{path} is not a mapping, ignoring it") unless aws.nil?
      {}
    rescue StandardError, SyntaxError => e
      logger.warn("Could not read the aws section of #{path}, ignoring it: #{e.class}: #{e.message.lines.first&.chomp}")
      {}
    end

    # Sets the SQS client receive message options for the default group
    #
    # @param sqs_client_receive_message_opts [Hash] the options hash
    # @return [Hash] the options hash
    def sqs_client_receive_message_opts=(sqs_client_receive_message_opts)
      @sqs_client_receive_message_opts['default'] = sqs_client_receive_message_opts
    end

    # Returns the receive message options that apply to a queue: its own options, else the options of its group
    #
    # @api private
    # @param queue [String] the queue name
    # @param group [String, Symbol, nil] the group the queue is fetched by
    # @return [Hash] a copy of the options, empty when none are set
    def receive_message_opts_for(queue, group)
      receive_message_opts_raw(queue, group).to_h.dup
    end

    # Returns the receive message options that apply to a queue: its own options, else the options of the
    # given group. Does not copy the result. Reads with fetch so the container's :default alias, which answers
    # user reads of a missing key, never sits on this path.
    #
    # @api private
    # @param queue [String] the queue name
    # @param group [String, Symbol, nil] the group whose options apply when the queue has none
    # @return [Hash, nil] the options, nil when neither the queue nor the group has any
    def receive_message_opts_raw(queue, group)
      opts = sqs_client_receive_message_opts
      opts.fetch(queue, nil) || opts.fetch(group, nil)
    end

    # Returns the name of the group a queue belongs to. The queue to group index is built once and reused:
    # this runs once per message and groups are fixed after boot.
    #
    # @api private
    # @param queue [String] the queue name
    # @return [String, nil] the name of the group the queue belongs to
    def queue_group(queue)
      index = @queue_group_index ||= build_queue_group_index
      name = index[queue]
      return name if name.nil? || groups.key?(name)

      @queue_group_index = build_queue_group_index
      @queue_group_index[queue]
    end

    # Returns the global options hash
    #
    # @return [Hash] the options hash
    def options
      # A deep copy, as handlers and queues are appended to the nested defaults
      @options ||= Marshal.load(Marshal.dump(DEFAULTS))
    end

    # Returns the logger instance
    #
    # Reads {Shoryuken::Logging.logger} on every call: a logger set with {Shoryuken::Logging.logger=} after this
    # was read takes effect too
    #
    # @return [Logger] the logger
    def logger
      Shoryuken::Logging.logger
    end

    # Sets the logger instance
    #
    # @param logger [Logger, nil] the logger to use, or nil for a null logger
    # @return [Logger] the logger instance
    def logger=(logger)
      Shoryuken::Logging.logger = logger
    end

    # Returns the thread priority option
    #
    # Reads {#options} on every call: a config file read after a Ruby write replaces the value, as it does for
    # every other option key
    #
    # @return [Integer] the thread priority
    def thread_priority
      options[:thread_priority]
    end

    # Sets the thread priority option
    #
    # @param value [Integer] the thread priority value
    # @return [Integer] the thread priority
    def thread_priority=(value)
      options[:thread_priority] = value
    end

    # Registers a worker class with the worker registry
    #
    # @param args [Array] arguments to pass to the registry
    # @return [void]
    def register_worker(*args)
      worker_registry.register_worker(*args)
    end

    # Yields self in every process, the Shoryuken server included, for configuration that both the server and the
    # processes that only send messages need, such as client middleware for jobs that send messages
    #
    # @yield [Shoryuken::Options] the options instance
    # @return [void]
    # @example
    #   Shoryuken.configure do |config|
    #     config.client_middleware do |chain|
    #       chain.add MyClientMiddleware
    #     end
    #   end
    def configure
      yield self
    end

    # Yields self if running as a server for server-specific configuration
    #
    # @yield [Shoryuken::Options] the options instance
    # @return [void]
    def configure_server
      yield self if server?
    end

    # Returns the server middleware chain
    #
    # @yield [Shoryuken::Middleware::Chain] the middleware chain for configuration
    # @return [Shoryuken::Middleware::Chain] the server middleware chain
    def server_middleware
      @_server_chain ||= default_server_middleware
      yield @_server_chain if block_given?
      @_server_chain
    end

    # Yields self unless running as a server for client-specific configuration. Client middleware added here does not
    # run when a job sends a message from the server: add it in {#configure} or with a top-level {#client_middleware}
    # block for every process
    #
    # @yield [Shoryuken::Options] the options instance
    # @return [void]
    def configure_client
      yield self unless server?
    end

    # Returns the client middleware chain
    #
    # @yield [Shoryuken::Middleware::Chain] the middleware chain for configuration
    # @return [Shoryuken::Middleware::Chain] the client middleware chain
    def client_middleware
      @_client_chain ||= default_client_middleware
      yield @_client_chain if block_given?
      @_client_chain
    end

    # Returns the default worker options hash. Workers read them with String keys, so `shoryuken check` and
    # `shoryuken start` fail on any other key or on a key that is not a worker option
    #
    # @return [Hash{String => Object}] the default worker options
    def default_worker_options
      @default_worker_options ||= {
        'queue' => 'default',
        'delete' => false,
        'auto_delete' => false,
        'auto_visibility_timeout' => false,
        'retry_intervals' => nil,
        'batch' => false
      }
    end

    # Registers a callback to run when the server starts
    #
    # @param block [Proc] the block to execute on start
    # @return [void]
    # @yield the block to execute on start
    def on_start(&block)
      self.start_callback = block
    end

    # Registers a callback to run when the server stops
    #
    # @param block [Proc] the block to execute on stop
    # @return [void]
    # @yield the block to execute on stop
    def on_stop(&block)
      self.stop_callback = block
    end

    # Registers a block to run at a point in the Shoryuken lifecycle.
    #
    # @param event [Symbol] the lifecycle event (:startup, :dispatch, :utilization_update, :quiet, :shutdown, or :stopped)
    # @param block [Proc] the block to execute for the event
    # @return [void]
    # @raise [Errors::InvalidEventError] if event is not a Symbol or not a valid event name
    # @yield the block to execute for the event
    # @example
    #   Shoryuken.configure_server do |config|
    #     config.on(:shutdown) do
    #       puts "Goodbye cruel world!"
    #     end
    #   end
    def on(event, &block)
      raise Errors::InvalidEventError, "Symbols only please: #{event}" unless event.is_a?(Symbol)
      raise Errors::InvalidEventError, "Invalid event name: #{event}" unless options[:lifecycle_events].key?(event)

      options[:lifecycle_events][event] << block
    end

    # Checks if running as a server (CLI mode)
    #
    # @return [Boolean] true if Shoryuken::CLI is defined
    def server?
      defined?(Shoryuken::CLI)
    end

    # Checks if visibility timeout caching is enabled
    #
    # @return [Boolean] true if caching is enabled
    def cache_visibility_timeout?
      @cache_visibility_timeout
    end

    # Checks if ActiveJob queue name prefixing is enabled
    #
    # @return [Boolean] true if prefixing is enabled
    def active_job_queue_name_prefixing?
      @active_job_queue_name_prefixing
    end

    # Checks if the ActiveJob adapter should auto-generate a content-based message_deduplication_id for FIFO queues. When
    # disabled, distinct enqueues of the same job class and arguments are no longer silently deduplicated.
    #
    # @return [Boolean] true if FIFO deduplication id generation is enabled
    def active_job_fifo_message_deduplication?
      @active_job_fifo_message_deduplication
    end

    # Checks whether Shoryuken auto-generates a content-based message_deduplication_id for raw FIFO sends
    # (Worker.perform_async, Queue#send_message / #send_messages). When disabled, distinct sends of an identical body are no
    # longer silently deduplicated by SQS - you must then provide a message_deduplication_id yourself or enable
    # ContentBasedDeduplication on the queue.
    #
    # ActiveJob enqueues are primarily controlled by #active_job_fifo_message_deduplication?. When that is enabled the
    # adapter sets a content-based message_deduplication_id itself (from the body minus job_id/enqueued_at) before the raw
    # send, so this flag is a no-op for them. When it is disabled the adapter omits the id and this flag governs the
    # fallback: left enabled (the default) each enqueue still gets a hash of the full serialized body - which includes the
    # per-enqueue job_id, so distinct enqueues are NOT deduplicated - while disabling it drops the id entirely (then
    # requiring an explicit id or the queue's ContentBasedDeduplication).
    #
    # @return [Boolean] true if FIFO deduplication id generation is enabled
    def fifo_message_deduplication?
      @fifo_message_deduplication
    end

    # Checks if code reloading is enabled
    #
    # @return [Boolean] true if code reloading is enabled
    def enable_reloading?
      @enable_reloading
    end

    private

    # Returns the name a group is keyed by: a YAML `groups: default:` arrives as the Symbol :default after key
    # symbolization, but it is the same group as the String 'default' that `queues:` and {#add_group} use
    #
    # @param group [String, Symbol] the group name as written
    # @return [String] the name of the group in {#groups}
    def group_name(group)
      group == :default ? 'default' : group
    end

    # Returns the value when it can run as a polling strategy, raising when it cannot
    #
    # @param value [Object] a strategy class or any other value
    # @return [Class] the strategy class
    # @raise [Errors::InvalidPollingStrategyError] unless the value is a polling strategy class
    def polling_strategy!(value)
      return value if polling_strategy_class?(value)

      raise Errors::InvalidPollingStrategyError, "#{value} is not a valid polling_strategy"
    end

    # Checks whether a value is a class Shoryuken can run as a polling strategy: the launcher builds it with
    # new(queues, delay) and the manager calls #next_queue and #messages_found on it. #active_queues is not
    # required: only debug logging reads it, so requiring it would reject strategies that run today. A class
    # that forwards unknown methods (method_missing) or builds itself with its own new answers or builds what
    # Shoryuken cannot inspect statically, and runs on main, so it stays valid.
    #
    # @param value [Object] the value to check
    # @return [Boolean] true when the value is a polling strategy class
    def polling_strategy_class?(value)
      return false unless value.is_a?(Class)
      return false unless strategy_methods?(value)

      strategy_buildable?(value)
    end

    # Checks whether the class answers the two manager methods itself or through method_missing
    #
    # @param value [Class] the class to check
    # @return [Boolean] true when both methods are defined or unknown methods are forwarded
    def strategy_methods?(value)
      return true if value.instance_method(:method_missing).owner != BasicObject

      value.method_defined?(:next_queue) && value.method_defined?(:messages_found)
    end

    # Checks whether new(queues, delay) can build the class: a class with its own new decides; else initialize
    # must take the two positional arguments the launcher passes and no required keyword
    #
    # @param value [Class] the class to check
    # @return [Boolean] true when two positional arguments build the class
    def strategy_buildable?(value)
      return true if value.method(:new).owner != Class

      params = value.instance_method(:initialize).parameters
      return false if params.any? { |kind, _name| kind == :keyreq }

      required = params.count { |kind, _name| kind == :req }
      return false if required > 2
      return true if params.any? { |kind, _name| kind == :rest }

      required + params.count { |kind, _name| kind == :opt } >= 2
    end

    # Builds the queue to group index from the current groups
    #
    # @return [Hash{String => String}] the group name of each queued queue
    def build_queue_group_index
      groups.each_with_object({}) do |(group, options), index|
        options[:queues].each { |queue| index[queue] ||= group }
      end
    end

    # Returns the path of config/shoryuken.yml under the Rails root when Rails is loaded, else under the current
    # directory
    #
    # @return [String] the path, which may not exist
    def default_config_file
      root = ::Rails.root if defined?(::Rails) && ::Rails.respond_to?(:root)

      File.join((root || Dir.pwd).to_s, 'config', 'shoryuken.yml')
    end

    # Creates the default server middleware chain
    #
    # @return [Shoryuken::Middleware::Chain] the default middleware chain
    def default_server_middleware
      Middleware::Chain.new do |m|
        m.add Middleware::Server::Timing
        m.add Middleware::Server::NonRetryableException
        m.add Middleware::Server::ExponentialBackoffRetry
        m.add Middleware::Server::AutoDelete
        m.add Middleware::Server::AutoExtendVisibility
        if defined?(::ActiveRecord::Base)
          require 'shoryuken/middleware/server/active_record'
          m.add Middleware::Server::ActiveRecord
        end
      end
    end

    # Creates the default client middleware chain
    #
    # @return [Shoryuken::Middleware::Chain] an empty middleware chain
    def default_client_middleware
      Middleware::Chain.new
    end
  end
end
