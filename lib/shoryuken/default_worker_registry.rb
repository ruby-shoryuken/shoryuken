# frozen_string_literal: true

module Shoryuken
  # Default implementation of the worker registry.
  # Stores and retrieves worker classes mapped to queue names.
  class DefaultWorkerRegistry < WorkerRegistry
    # Initializes a new DefaultWorkerRegistry with empty workers hashes
    def initialize
      super
      @workers = Shoryuken::Helpers::AtomicHash.new
      @all_workers = Shoryuken::Helpers::AtomicHash.new
    end

    # Checks if a queue is configured for batch message receiving
    #
    # @param queue [String] the queue name
    # @return [Boolean] true if the queue's worker has batch mode enabled
    def batch_receive_messages?(queue)
      !!(@workers[queue] && @workers[queue].get_shoryuken_options['batch'])
    end

    # Clears all registered workers
    #
    # @return [void]
    def clear
      @workers.clear
      @all_workers.clear
    end

    # Fetches a worker instance for processing a message. The class named in the `shoryuken_class` message attribute
    # is used only when it is a worker registered for a queue; `Shoryuken::ActiveJob::JobWrapper` only when it is
    # registered for this queue or no worker is. Otherwise the worker registered for the queue is used.
    #
    # @param queue [String] the queue name
    # @param message [Shoryuken::Message, Array<Shoryuken::Message>] the message or batch
    # @return [Object, nil] a new worker instance or nil if not found
    def fetch_worker(queue, message)
      class_name = !message.is_a?(Array) &&
                   message.message_attributes &&
                   message.message_attributes['shoryuken_class'] &&
                   message.message_attributes['shoryuken_class'][:string_value]

      worker_class = begin
        Shoryuken::Helpers::StringUtils.constantize(class_name)
      rescue
        nil
      end

      unless dispatchable?(queue, worker_class)
        if class_name
          Shoryuken.logger.warn do
            "#{class_name} from the shoryuken_class message attribute is not a worker registered for a queue, " \
              "using #{@workers[queue].inspect} registered for #{queue}"
          end
        end

        worker_class = @workers[queue]
      end

      worker_class&.new
    end

    # Returns all registered queue names
    #
    # @return [Array<String>] the queue names with registered workers
    def queues
      @workers.keys
    end

    # Registers a worker class for a queue
    #
    # @param queue [String] the queue name
    # @param clazz [Class] the worker class to register
    # @return [Class] the registered worker class
    # @raise [Errors::InvalidWorkerRegistrationError] if another worker is registered for the queue and either is
    #   batchable
    def register_worker(queue, clazz)
      if (worker_class = @workers[queue]) &&
         !same_worker?(worker_class, clazz) &&
         (worker_class.get_shoryuken_options['batch'] == true || clazz.get_shoryuken_options['batch'] == true)
        raise(
          Errors::InvalidWorkerRegistrationError,
          "Could not register #{clazz} for #{queue}, "\
          "because #{worker_class} is already registered for this queue, "\
          "and Shoryuken doesn't support a batchable worker for a queue with multiple workers"
        )
      end

      @all_workers[queue] = @all_workers.fetch(queue, []).reject { |registered| same_worker?(registered, clazz) } + [clazz]
      @workers[queue] = clazz
    end

    # Returns all worker classes for a queue, the last registered one last
    #
    # @param queue [String] the queue name
    # @return [Array<Class>] the registered worker classes, a class redefined by a code reload only once
    def workers(queue)
      @all_workers.fetch(queue, [])
    end

    private

    # Checks if a message on a queue may run a worker class
    #
    # @param queue [String] the queue name
    # @param worker_class [Object] the constant named in the message attributes
    # @return [Boolean] true if the class is a worker registered for a queue, JobWrapper only for this queue or a
    #   queue without workers
    def dispatchable?(queue, worker_class)
      return false unless worker_class.is_a?(Class) && worker_class.include?(Shoryuken::Worker)
      return true if registered?(queue, worker_class)
      return workers(queue).empty? if worker_class.name == 'Shoryuken::ActiveJob::JobWrapper'

      @all_workers.keys.any? { |registered_queue| registered?(registered_queue, worker_class) }
    end

    # Checks if a worker class is registered for a queue
    #
    # @param queue [String] the queue name
    # @param worker_class [Class] the worker class
    # @return [Boolean] true if the class, or a class with its name, is registered for the queue
    def registered?(queue, worker_class)
      workers(queue).any? { |registered| same_worker?(registered, worker_class) }
    end

    # Checks if two worker classes are the same worker, also when a code reload redefined it as a new class
    #
    # @param worker_class [Class] the registered worker class
    # @param clazz [Class] the worker class to register
    # @return [Boolean] true if both are the same class or named classes with the same name
    def same_worker?(worker_class, clazz)
      worker_class == clazz || (!clazz.name.nil? && worker_class.name == clazz.name)
    end
  end
end
