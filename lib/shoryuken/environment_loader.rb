# frozen_string_literal: true

module Shoryuken
  # Loads and configures the Shoryuken environment from configuration files
  # and command line options. Handles Rails integration and queue setup.
  class EnvironmentLoader
    # What Method#parameters returns for a method that takes only `...`
    FORWARDING_PARAMETERS = [%i[rest *], %i[keyrest **], %i[block &]].freeze

    private_constant :FORWARDING_PARAMETERS

    # @return [Hash] the configuration options
    attr_reader :options

    class << self
      # Sets up a new EnvironmentLoader with the given options
      #
      # @param options [Hash] configuration options
      # @option options [String] :config_file path to the configuration file
      # @option options [Boolean] :rails whether to initialize Rails
      # @option options [String] :logfile path to the log file
      # @option options [Boolean] :verbose whether to enable verbose logging
      # @option options [String] :require path to require workers from
      # @option options [Integer] :concurrency number of concurrent workers
      # @return [Shoryuken::EnvironmentLoader] the configured instance
      def setup_options(options)
        instance = new(options)
        instance.setup_options
        instance
      end

      # Reads and parses a configuration file
      #
      # @param path [String, Pathname] path to the configuration file
      # @return [Hash] the parsed options, with symbolized keys
      # @raise [Errors::InvalidConfigurationError] if the file does not exist
      def read_config_file(path)
        raise Errors::InvalidConfigurationError, "The supplied config file #{path} does not exist" unless File.exist?(path)

        if (result = YAML.load(ERB.new(IO.read(path)).result))
          Shoryuken::Helpers::HashUtils.deep_symbolize_keys(result)
        else
          {}
        end
      end

      # Loads the environment for Rails console usage
      #
      # @return [void]
      def load_for_rails_console
        instance = setup_options(config_file: Rails.root.join('config', 'shoryuken.yml'))
        instance.load
      end
    end

    # Initializes a new EnvironmentLoader with the given options
    #
    # @param options [Hash] configuration options
    # @option options [String] :config_file path to the configuration file
    # @option options [Boolean] :rails whether to initialize Rails
    # @option options [String] :logfile path to the log file
    # @option options [Boolean] :verbose whether to enable verbose logging
    # @option options [String] :require path to require workers from
    # @option options [Integer] :concurrency number of concurrent workers
    def initialize(options)
      @options = options
    end

    # Sets up configuration options from file and initializes components
    #
    # @return [void]
    def setup_options
      initialize_rails if load_rails?
      initialize_options
      initialize_logger
    end

    # Loads the environment including queues and workers
    #
    # @return [void]
    # @raise [Errors::InvalidConfigurationError] if an option has an invalid value or a default worker option key
    #   is not a String or is not a known worker option
    # @raise [Errors::InvalidPollingStrategyError] if a polling strategy name does not resolve
    def load
      validate_options
      load_queues_and_workers
      validate_polling_strategies
      validate_default_worker_options
      validate_queues
      validate_workers
      validate_database_pool if load_rails?
    end

    # Loads and validates the environment like {#load}, without starting to process, and returns as problems what
    # {#load} only logs as warnings: no queues at all, queues without a worker and workers whose perform cannot take
    # the message and its body. The ActiveRecord connection pool warning of {#load} is logged here too, not returned
    # as a problem, so it does not change the exit status
    #
    # @return [Array<String>] the problems found, empty when the configuration is valid
    # @raise [Shoryuken::Errors::BaseError] when an option has an invalid value, a default worker option key is not
    #   a String or is not a known worker option, a daemon has no logfile or a queue does not exist
    def check
      validate_options
      validate_logfile
      load_queues_and_workers
      validate_polling_strategies
      validate_default_worker_options

      return ['No queues supplied'] if Shoryuken.ungrouped_queues.empty?

      validate_queues
      validate_database_pool if load_rails?

      queues_without_workers.map { |queue| "No worker supplied for #{queue}" } + worker_perform_problems
    end

    # Validates what a daemon can check before it forks: the option values and its logfile
    #
    # @return [void]
    # @raise [Errors::InvalidConfigurationError] when an option has an invalid value or no logfile is set
    def validate_daemon_options
      validate_options
      validate_logfile
    end

    private

    # Validates the option values once, so a daemon that validated them before it forked does not log the unknown key
    # warnings again
    #
    # @return [void]
    # @raise [Errors::InvalidConfigurationError] if an option has an invalid value
    def validate_options
      return if @options_validated

      Contracts::Options.new.validate!(Shoryuken.options)
      @options_validated = true
    end

    # Checks that a daemon has a logfile to write its output to
    #
    # @return [void]
    # @raise [Errors::InvalidConfigurationError] when the options ask to daemonize without a logfile
    def validate_logfile
      return unless Shoryuken.options[:daemon] && Shoryuken.options[:logfile].nil?

      raise Errors::InvalidConfigurationError, "You should set a logfile if you're going to daemonize"
    end

    # Sets up the queues and requires the workers, the part of {#load} that comes before validation
    #
    # @return [void]
    def load_queues_and_workers
      prefix_active_job_queue_names
      parse_queues
      require_workers
    end

    # Checks that each polling strategy name resolves, from the options and from the groups added with {Options#add_group}
    # in Ruby, the global one included when the default group exists without a strategy of its own
    #
    # @return [void]
    # @raise [Errors::InvalidPollingStrategyError] if a polling strategy name does not resolve
    def validate_polling_strategies
      contract = Contracts::PollingStrategies.new
      contract.validate!(Shoryuken.options)
      contract.validate!({ groups: Shoryuken.groups })
    end

    # Merges configuration file options with runtime options
    #
    # @return [void]
    def initialize_options
      Shoryuken.options.merge!(config_file_options)
      Shoryuken.options.merge!(options)
    end

    # Reads and parses the configuration file
    #
    # @return [Hash] the parsed configuration options
    def config_file_options
      return {} unless (path = options[:config_file])

      self.class.read_config_file(path)
    end

    # Initializes the logger with file output and verbosity settings
    #
    # @return [void]
    def initialize_logger
      Shoryuken::Logging.initialize_logger(Shoryuken.options[:logfile]) if Shoryuken.options[:logfile]
      Shoryuken.logger.level = Logger::DEBUG if Shoryuken.options[:verbose]
    end

    # Initializes the Rails environment
    #
    # @return [void]
    def initialize_rails
      # Adapted from: https://github.com/mperham/sidekiq/blob/master/lib/sidekiq/cli.rb

      require 'rails'
      # Painful contortions, see 1791 for discussion
      require File.expand_path('config/application.rb')
      ::Rails::Application.initializer 'shoryuken.set_reloader_hook' do |app|
        Shoryuken.reloader = proc do |&block|
          app.reloader.wrap do
            block.call
          end
        end
      end
      if Shoryuken.active_job?
        require 'active_job/extensions'
        require 'active_job/queue_adapters/shoryuken_adapter'
        require 'active_job/queue_adapters/shoryuken_concurrent_send_adapter'
      end
      require File.expand_path('config/environment.rb')
    end

    # Checks if Rails should be loaded
    #
    # @return [Boolean] true if Rails should be initialized
    def load_rails?
      options[:rails]
    end

    # Prefixes a queue name with ActiveJob queue name prefix
    #
    # @param queue_name [String, Symbol] the queue name to prefix
    # @param weight [Integer] the queue weight
    # @return [Array<String, Integer>] the prefixed queue name and weight
    def prefix_active_job_queue_name(queue_name, weight)
      queue_name = queue_name.to_s if queue_name.is_a?(Symbol)

      return [queue_name, weight] if queue_name.include?('://') || queue_name.start_with?('arn:')

      queue_name_prefix = ::ActiveJob::Base.queue_name_prefix
      queue_name_delimiter = ::ActiveJob::Base.queue_name_delimiter

      # See https://github.com/rails/rails/blob/master/activejob/lib/active_job/queue_name.rb#L27
      name_parts = [queue_name_prefix.presence, queue_name]
      prefixed_queue_name = name_parts.compact.join(queue_name_delimiter)
      [prefixed_queue_name, weight]
    end

    # Prefixes all queue names with ActiveJob prefix if enabled
    #
    # @return [void]
    def prefix_active_job_queue_names
      return unless Shoryuken.active_job?
      return unless Shoryuken.active_job_queue_name_prefixing?

      Shoryuken.options[:queues].to_a.map! do |queue_name, weight|
        prefix_active_job_queue_name(queue_name, weight)
      end

      Shoryuken.options[:groups].to_a.map! do |group, options|
        options[:queues]&.map! do |queue_name, weight|
          prefix_active_job_queue_name(queue_name, weight)
        end

        [group, options]
      end
    end

    # Parses a single queue and adds it to a group
    #
    # @param queue [String] the queue name
    # @param weight [Integer] the queue weight
    # @param group [String] the group name
    # @return [void]
    def parse_queue(queue, weight, group)
      Shoryuken.add_queue(queue, [weight.to_i, 1].max, group)
    end

    # Parses all queues from configuration and adds them to groups
    #
    # @return [void]
    def parse_queues
      if Shoryuken.options[:queues].to_a.any?
        Shoryuken.add_group('default', Shoryuken.options[:concurrency])

        Shoryuken.options[:queues].to_a.each do |queue, weight|
          parse_queue(queue, weight, 'default')
        end
      end

      Shoryuken.options[:groups].to_a.each do |group, options|
        Shoryuken.add_group(
          group, options[:concurrency], delay: options[:delay],
          polling_strategy: options[:polling_strategy]
        )

        options[:queues].to_a.each do |queue, weight|
          parse_queue(queue, weight, group)
        end
      end
    end

    # Requires worker files from the configured path
    #
    # @return [void]
    def require_workers
      required = Shoryuken.options[:require]

      return unless required

      if File.directory?(required)
        Dir[File.join(required, '**', '*.rb')].each(&method(:require))
      else
        require required
      end
    end

    # Validates that all configured queues exist in SQS
    #
    # @return [void]
    # @raise [Errors::QueueNotFoundError] if any queues do not exist
    def validate_queues
      return Shoryuken.logger.warn { 'No queues supplied' } if Shoryuken.ungrouped_queues.empty?

      non_existent_queues = []

      Shoryuken.ungrouped_queues.uniq.each do |queue|
        Shoryuken::Client.queues(queue)
      rescue Errors::QueueNotFoundError,
             Aws::Errors::NoSuchEndpointError,
             Aws::SQS::Errors::NonExistentQueue,
             Aws::SQS::Errors::QueueDoesNotExist
        non_existent_queues << queue
      end

      return if non_existent_queues.none?

      error_msg = <<~MSG
        The specified queue(s) #{non_existent_queues.join(', ')} do not exist.
        Try 'shoryuken sqs create QUEUE-NAME' for creating a queue with default settings.
        It's also possible that you don't have permission to access the specified queues.
      MSG

      error = Errors::QueueNotFoundError.new(error_msg)
      error.wrong_setting = true
      raise error
    end

    # Warns when the worker threads of all groups outnumber the connections of the ActiveRecord pool, as jobs that use
    # the database then wait for a connection and can fail with ActiveRecord::ConnectionTimeoutError. Reads the pool
    # size from the database configuration without connecting. When it cannot read it, it logs why at debug level and
    # skips the check
    #
    # @return [void]
    def validate_database_pool
      return unless defined?(::ActiveRecord::Base)

      pool_size = ::ActiveRecord::Base.connection_pool.size
      concurrency = Shoryuken.groups.values.sum { |group| group[:concurrency] }
      return if concurrency <= pool_size

      Shoryuken.logger.warn do
        "Total concurrency #{concurrency} is larger than the ActiveRecord connection pool size #{pool_size}, " \
          'so jobs that use the database can fail with ActiveRecord::ConnectionTimeoutError. ' \
          "Set max_connections (pool before Rails 8.1) in config/database.yml to at least #{concurrency}, " \
          'for example through RAILS_MAX_THREADS, or lower the concurrency'
      end
    rescue StandardError => e
      Shoryuken.logger.debug do
        "Skipped the ActiveRecord connection pool check: #{e.class}: #{e.message.lines.map(&:strip).join(' ')}"
      end
    end

    # Validates that all queues have registered workers and that each worker's perform takes the message and body
    #
    # @return [void]
    def validate_workers
      queues_without_workers.each do |queue|
        Shoryuken.logger.warn { "No worker supplied for #{queue}" }
      end

      worker_perform_problems.each do |problem|
        Shoryuken.logger.warn { problem }
      end
    end

    # Returns a problem for each worker of the configured queues that has no public perform or whose perform cannot
    # be called with two positional arguments
    #
    # @return [Array<String>] one message per worker with a wrong or missing perform
    def worker_perform_problems
      Shoryuken.ungrouped_queues.uniq
               .flat_map { |queue| checked_workers(Shoryuken.worker_registry.workers(queue)) }
               .uniq
               .filter_map { |worker_class| worker_perform_problem(worker_class) }
    end

    # Validates that the keys of the global default worker options are Strings and known worker options
    #
    # @return [void]
    # @raise [Errors::InvalidConfigurationError] if a key of the default worker options is not a String or is not a
    #   known worker option
    def validate_default_worker_options
      problems = default_worker_options_problems
      return if problems.empty?

      raise Errors::InvalidConfigurationError, problems.join("\n")
    end

    # Returns a problem for each key of the global default worker options that is not a String or is not a worker
    # option Shoryuken reads: workers read these options with String keys, so any other key is ignored. A non-String
    # key whose name is unknown gets the unknown-key message, so no problem suggests a key Shoryuken rejects
    #
    # @return [Array<String>] one message per bad key
    def default_worker_options_problems
      unknown_message = Contracts::Worker.error_messages.fetch('unknown')

      Shoryuken.default_worker_options.filter_map do |key, _|
        next "Shoryuken.default_worker_options.#{key} #{unknown_message}" unless Contracts::Worker.known_key?(key)

        next if key.is_a?(String)

        "Shoryuken.default_worker_options takes String keys only: use '#{key}' instead of the #{key.class.name} key"
      end
    end

    # Drops the abstract base workers of a queue: a class without public perform that has a subclass, unless it is the
    # queue's fallback worker (the last registered one)
    #
    # @param workers [Array<Class>] the worker classes registered for a queue
    # @return [Array<Class>] the worker classes to check
    def checked_workers(workers)
      workers.reject do |worker_class|
        !worker_class.equal?(workers.last) &&
          !worker_class.public_method_defined?(:perform) &&
          worker_class.subclasses.any?
      end
    end

    # Checks the perform method of a worker class
    #
    # @param worker_class [Class] the worker class
    # @return [String, nil] the problem, nil when perform takes two positional arguments
    def worker_perform_problem(worker_class)
      name = worker_class.name || worker_class.inspect
      signature = worker_class.get_shoryuken_options['batch'] ? '(sqs_msgs, bodies)' : '(sqs_msg, body)'

      return "#{name} must define perform#{signature}" unless worker_class.public_method_defined?(:perform)

      parameters = worker_class.instance_method(:perform).parameters
      return if two_positional_arguments?(parameters)

      "#{name}#perform must accept #{signature}; it takes (#{format_parameters(parameters)})"
    end

    # Checks that a method with the given parameters can be called with exactly two positional arguments
    #
    # @param parameters [Array<Array(Symbol, Symbol)>] the result of Method#parameters
    # @return [Boolean] true when at most two positional arguments are required, two are accepted and no keyword
    #   argument is required
    def two_positional_arguments?(parameters)
      types = parameters.map(&:first)
      required = types.count(:req)
      accepted = required + types.count(:opt)

      required <= 2 && (accepted >= 2 || types.include?(:rest)) && !types.include?(:keyreq)
    end

    # Formats method parameters the way they appear in the method definition
    #
    # @param parameters [Array<Array(Symbol, Symbol)>] the result of Method#parameters
    # @return [String] the parameter list without parentheses
    def format_parameters(parameters)
      forwarding = parameters.last(3) == FORWARDING_PARAMETERS
      parameters = parameters[0...-3] if forwarding

      formatted = parameters.map { |type, name| format_parameter(type, name) }
      formatted << '...' if forwarding
      formatted.join(', ')
    end

    # Formats one method parameter the way it appears in the method definition
    #
    # @param type [Symbol] the parameter type from Method#parameters
    # @param name [Symbol, nil] the parameter name, the bare prefix for an anonymous one
    # @return [String] the parameter as written in the definition
    def format_parameter(type, name)
      case type
      when :opt then "#{name} = ..."
      when :rest then name == :* ? '*' : "*#{name}"
      when :keyreq then "#{name}:"
      when :key then "#{name}: ..."
      when :keyrest then name == :** ? '**' : "**#{name}"
      when :nokey then '**nil'
      when :block then name == :& ? '&' : "&#{name}"
      else name.to_s
      end
    end

    # Returns the configured queues that have no registered worker
    #
    # @return [Array<String>] queue names without a worker, always empty when ActiveJob is in use
    def queues_without_workers
      return [] if Shoryuken.active_job?

      (Shoryuken.ungrouped_queues - Shoryuken.worker_registry.queues).uniq
    end
  end
end
