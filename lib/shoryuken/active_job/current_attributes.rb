# frozen_string_literal: true

require 'active_support/current_attributes'
require 'active_job'
require 'active_job/callbacks'

module Shoryuken
  # ActiveJob integration module for Shoryuken
  module ActiveJob
    # Middleware to persist Rails CurrentAttributes across job execution.
    #
    # This ensures that request-scoped context (like current user, tenant, locale)
    # automatically flows from the code that enqueues a job to the job's execution.
    #
    # Based on Sidekiq's approach to persisting current attributes, with two deliberate differences. The restore runs in
    # an Active Job `execute` callback, not before it: in a Rails app Active Job wraps every execute in the Rails
    # executor, which clears CurrentAttributes when it starts, so anything restored earlier is gone by the time the job
    # runs. And the loader resets every registered class after each job itself - Sidekiq leaves that to the executor,
    # which plain Active Job without Rails does not have - see the note on {Loading#perform}.
    #
    # @example Setup in initializer
    #   require 'shoryuken/active_job/current_attributes'
    #   Shoryuken::ActiveJob::CurrentAttributes.persist('MyApp::Current')
    #
    # @example Multiple CurrentAttributes classes
    #   Shoryuken::ActiveJob::CurrentAttributes.persist('MyApp::Current', 'MyApp::RequestContext')
    #
    # @see https://api.rubyonrails.org/classes/ActiveSupport/CurrentAttributes.html
    # @see https://github.com/sidekiq/sidekiq/blob/main/lib/sidekiq/middleware/current_attributes.rb
    module CurrentAttributes
      # Fiber-local key handing the job data from {Loading#perform} to the `execute` restore callback: the block that
      # ActiveJob::Callbacks.run_callbacks(:execute) yields receives no job data.
      JOB_DATA_KEY = :shoryuken_current_attributes_job_data
      private_constant :JOB_DATA_KEY

      # Serializer for current attributes using ActiveJob::Arguments.
      # Supports Symbols and GlobalID objects.
      module Serializer
        module_function

        # Serializes attributes hash for SQS message storage
        #
        # @param attrs [Hash] the attributes to serialize
        # @return [Object] the serialized attributes
        def serialize(attrs)
          ::ActiveJob::Arguments.serialize([attrs]).first
        end

        # Deserializes attributes hash from SQS message
        #
        # @param attrs [Object] the serialized attributes
        # @return [Hash] the deserialized attributes
        def deserialize(attrs)
          ::ActiveJob::Arguments.deserialize([attrs]).first
        end
      end

      class << self
        # @return [Hash{String => String}] serialization keys mapped to CurrentAttributes class names
        attr_reader :cattrs

        # Register CurrentAttributes classes to persist across job execution.
        #
        # @param klasses [Array<String, Class>] CurrentAttributes class names or classes
        # @example
        #   Shoryuken::ActiveJob::CurrentAttributes.persist('Current')
        #   Shoryuken::ActiveJob::CurrentAttributes.persist(Current, RequestContext)
        def persist(*klasses)
          @cattrs ||= {}

          klasses.flatten.each do |klass|
            # Key off the running registry size, not the per-call index, so that
            # registering classes across separate persist calls still produces
            # distinct keys (a per-call index restarts at 0 each call and would
            # overwrite earlier registrations).
            key = @cattrs.empty? ? 'cattr' : "cattr_#{@cattrs.size}"
            @cattrs[key] = klass.to_s
          end

          # Prepend the persistence module to the adapter for serialization
          unless ::ActiveJob::QueueAdapters::ShoryukenAdapter.ancestors.include?(Persistence)
            ::ActiveJob::QueueAdapters::ShoryukenAdapter.prepend(Persistence)
          end

          # Prepend the loading module to JobWrapper for deserialization
          unless Shoryuken::ActiveJob::JobWrapper.ancestors.include?(Loading)
            Shoryuken::ActiveJob::JobWrapper.prepend(Loading)
            register_restore_callback
          end
        end

        private

        # Restores the attributes carried by a job, skipping keys the class does not declare.
        #
        # @param hash [Hash] the deserialized job data
        # @return [void]
        def restore(hash)
          cattrs&.each do |key, klass_name|
            next unless hash.key?(key)

            klass = klass_name.constantize

            begin
              # Only declared attributes: other class-level writers (e.g. defaults=) would change the class itself.
              # Keys of attributes removed between enqueue and execute are skipped too.
              declared = Serializer.deserialize(hash[key]).select { |attr_name, _| klass.defaults.key?(attr_name.to_sym) }
              declared.each { |attr_name, value| klass.public_send(:"#{attr_name}=", value) }
            rescue => e
              # Log but don't fail if attributes can't be restored
              Shoryuken.logger.warn("Failed to restore CurrentAttributes #{klass_name}: #{e.message}")
            end
          end
        end

        # Registers the Active Job `execute` callback that restores the attributes a job carries. Appended, never
        # prepended: the Active Job railtie prepends its Rails executor wrap and the restore must run inside it.
        #
        # @return [void]
        def register_restore_callback
          # The callback runs with ActiveJob::Callbacks as its self, so it calls the private method through this object.
          restore = method(:restore)

          ::ActiveJob::Callbacks.singleton_class.set_callback(:execute, :around) do |_, inner|
            # Cleared before restoring: a nested ActiveJob::Base.execute inside the job must not restore again.
            job_data = Thread.current[JOB_DATA_KEY]
            Thread.current[JOB_DATA_KEY] = nil
            restore.call(job_data) if job_data

            inner.call
          end
        end
      end

      # Module prepended to ShoryukenAdapter to serialize CurrentAttributes on enqueue.
      module Persistence
        private

        # Builds the SQS message with CurrentAttributes data
        #
        # @param queue [Shoryuken::Queue] the target queue
        # @param job [ActiveJob::Base] the job being enqueued
        # @return [Hash] the message parameters
        def message(queue, job)
          hash = super

          CurrentAttributes.cattrs&.each do |key, klass_name|
            next if hash[:message_body].key?(key)

            klass = klass_name.constantize
            attrs = klass.attributes
            next if attrs.empty?

            hash[:message_body][key] = Serializer.serialize(attrs)
          end

          hash
        end

        # Copies the registered CurrentAttributes of the current thread
        #
        # @return [Hash{String => Hash}] class names mapped to their attributes
        def current_attributes_snapshot
          CurrentAttributes.cattrs.to_h { |_key, klass_name| [klass_name, klass_name.constantize.attributes.dup] }
        end

        # Sets the CurrentAttributes of a snapshot around the block, restoring the previous values after it
        #
        # @param snapshot [Hash{String => Hash}, nil] attributes from {#current_attributes_snapshot}, nil when the job
        #   was enqueued before {CurrentAttributes.persist} was called
        # @yield the send
        # @return [Object] the block result
        def with_current_attributes(snapshot, &block)
          return yield unless snapshot

          # A proc, not a lambda: CurrentAttributes.set yields the instance to the block
          snapshot
            .reduce(block) { |inner, (klass_name, attrs)| proc { klass_name.constantize.set(attrs, &inner) } }
            .call
        end

        # Computes the FIFO deduplication id of a job body without the CurrentAttributes keys, which #message adds
        # after the id is computed: an id generated for a sent body is then recognised when the job is enqueued again
        #
        # @param body [Hash] the serialized job
        # @return [String] the deduplication id
        def deduplication_id(body)
          cattrs = CurrentAttributes.cattrs
          return super unless cattrs.any? { |key, _| body.key?(key) }

          super(body.except(*cattrs.keys))
        end
      end

      # Module prepended to JobWrapper to hand the job data to the `execute` callback that restores CurrentAttributes
      # and to reset them after the job.
      module Loading
        # Performs the job with the attributes restored by the Active Job `execute` callback
        #
        # @param sqs_msg [Shoryuken::Message] the SQS message
        # @param hash [Hash] the deserialized job data
        # @return [void]
        def perform(sqs_msg, hash)
          Thread.current[JOB_DATA_KEY] = hash
          super
        ensure
          # The callback may never run: another `execute` callback can raise or halt before it.
          Thread.current[JOB_DATA_KEY] = nil
          # Reset every registered CurrentAttributes class after the job - not
          # only the ones whose key was in this message.
          #
          # Why unconditional (and why this differs from Sidekiq): Sidekiq's
          # loader only touches classes present in the job and relies on the
          # Rails executor - which it runs every job inside - to reset all
          # CurrentAttributes between units of work. Shoryuken cannot rely on
          # it: Active Job runs jobs inside that executor only in a Rails app,
          # while plain Active Job without Rails has no executor at all, so
          # nothing else clears CurrentAttributes between jobs there.
          #
          # A blanket reset here is therefore the only thing guaranteeing a clean
          # thread. Resetting only the present keys leaks whenever a value ends up
          # set during a job whose message carried no cattr key - e.g. the worker
          # (or code it calls) writes to Current, on a keyless message (empty
          # context at enqueue, a different producer, or persist configured after
          # the message was queued). CurrentAttributes are thread-local and the
          # pool reuses threads, so that value would surface in the next job.
          #
          # A reset that raises (e.g. in a before_reset callback) may keep this job's values, so they are then set to the
          # defaults of a new instance directly: raising here would fail this job and still leave them to the next one.
          CurrentAttributes.cattrs&.each_value do |klass_name|
            klass = klass_name.constantize

            begin
              klass.reset
            rescue => e
              klass.instance.attributes = klass.new.attributes
              Shoryuken.logger.warn(
                "Failed to reset CurrentAttributes #{klass_name}, set its attributes to the defaults: #{e.message}"
              )
            end
          rescue => e
            Shoryuken.logger.warn("Failed to reset CurrentAttributes #{klass_name}: #{e.message}")
          end
        end
      end
    end
  end
end
