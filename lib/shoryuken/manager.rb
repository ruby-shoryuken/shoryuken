# frozen_string_literal: true

module Shoryuken
  # Manages message dispatching and processing for a single processing group.
  # Coordinates between the fetcher, polling strategy, and processor.
  class Manager
    include Util

    # Maximum number of messages to fetch in a single batch request
    BATCH_LIMIT = 10

    # Minimum interval between dispatch cycles
    # @see https://github.com/ruby-shoryuken/shoryuken/issues/348#issuecomment-292847028
    MIN_DISPATCH_INTERVAL = 0.1

    # Codes of a failed visibility change for a message that is no longer in flight: its job deleted it, or its
    # visibility timeout expired. ElasticMQ gives ReceiptHandleIsInvalid, SQS MessageNotInflight or InvalidParameterValue
    NOT_IN_FLIGHT_CODES = %w[ReceiptHandleIsInvalid MessageNotInflight InvalidParameterValue].freeze

    # Sequence numbers for :utilization_update events, shared by every group in this process so that a group
    # keeps one sequence across launchers of the same process
    UTILIZATION_SEQUENCE = Shoryuken::Helpers::AtomicCounter.new(0)

    private_constant :NOT_IN_FLIGHT_CODES, :UTILIZATION_SEQUENCE

    # @return [String] the processing group name
    attr_reader :group

    # Initializes a new Manager for a processing group
    #
    # @param group [String] the processing group name
    # @param fetcher [Shoryuken::Fetcher] the message fetcher
    # @param polling_strategy [Shoryuken::Polling::BaseStrategy] the polling strategy
    # @param concurrency [Integer] the maximum number of concurrent processors
    # @param executor [#post, #running?] the executor for async operations (see {Shoryuken::Options#launcher_executor})
    def initialize(group, fetcher, polling_strategy, concurrency, executor)
      @group                      = group
      @fetcher                    = fetcher
      @polling_strategy           = polling_strategy
      @max_processors             = concurrency
      @executor                   = executor
      @running                    = Shoryuken::Helpers::AtomicBoolean.new(true)
      @stop_new_dispatching       = Shoryuken::Helpers::AtomicBoolean.new(false)
      @quiet                      = Shoryuken::Helpers::AtomicBoolean.new(false)
      @dispatch_started           = Shoryuken::Helpers::AtomicBoolean.new(false)
      @dispatching_release_signal = ::Queue.new
      @in_flight                  = {}.compare_by_identity
      @killed                     = []
      @in_flight_mutex            = Mutex.new
      @processor_freed            = ConditionVariable.new
    end

    # Starts the dispatch loop
    #
    # @return [void]
    def start
      sequence_number = nil
      busy_processors = nil
      @in_flight_mutex.synchronize do
        sequence_number = UTILIZATION_SEQUENCE.increment
        busy_processors = @in_flight.size
      end
      fire_utilization_update_event(sequence_number, busy_processors)
      dispatch_loop
    end

    # Signals the manager to stop dispatching new messages
    #
    # @return [void]
    def stop_new_dispatching
      @stop_new_dispatching.make_true

      # If the dispatch loop never ran (e.g. a stop arrives before the start
      # Future is scheduled, or in an embedded host whose executor is
      # saturated), there is no loop to observe the flag and close the release
      # signal, so await_dispatching_in_progress would block forever. Close it
      # here in that case. Queue#close is idempotent, so a dispatch_loop that
      # does start later and closes it again is harmless.
      @dispatching_release_signal.close unless @dispatch_started.true?
    end

    # Signals the manager to stop dispatching and to start no more workers. Unlike after {#stop_new_dispatching} alone,
    # the messages of a receive still in progress are released, not processed.
    #
    # @return [void]
    def quiet
      @quiet.make_true
      stop_new_dispatching
    end

    # Waits for any in-progress dispatching to complete
    #
    # @return [void]
    def await_dispatching_in_progress
      # There might still be a dispatching on-going, as the response from SQS could take some time
      # We don't want to stop the process before processing incoming messages, as they would stay "in-flight" for some
      # time on SQS
      # We use a queue, as the dispatch_loop is running on another thread, and this is a efficient way of communicating
      # between threads.
      # The dispatch loop closes the queue when it observes the stop flag; pop on a closed queue
      # returns immediately, so this stays safe when stop is requested more than once
      # (e.g. a second Launcher#stop while the first is still waiting).
      @dispatching_release_signal.pop
    end

    # Checks if the manager is still running
    #
    # @return [Boolean] true if the manager is running
    def running?
      @running.true? && @executor.running?
    end

    # Checks if the manager stopped because of a fatal dispatch error
    #
    # @return [Boolean] true if a fatal dispatch error stopped the manager
    def failed?
      @running.false?
    end

    # Returns the count of busy processors
    #
    # @return [Integer] the number of busy processors
    def busy
      @in_flight_mutex.synchronize { @in_flight.size }
    end

    # Returns the messages its workers are processing now, so a shutdown can release them if it kills those workers
    #
    # @return [Array<Shoryuken::Message>] the messages, batches flattened
    def in_flight_messages
      @in_flight_mutex.synchronize { @in_flight.keys }.flatten
    end

    # Returns the messages whose workers stopped before their job finished, i.e. were killed. A message whose job
    # finished, even with an error, is not in it: the job deleted it or set its visibility itself
    #
    # @return [Array<Shoryuken::Message>] the messages, batches flattened
    def killed_messages
      @in_flight_mutex.synchronize { @killed.dup }.flatten
    end

    # Makes messages visible again, so another consumer can receive them at once instead of after the visibility timeout.
    # Sends one batch request per queue and up to 10 messages. A failed release is logged, not raised, so it cannot break
    # dispatch or shutdown
    #
    # @param sqs_msg [Shoryuken::Message, Array<Shoryuken::Message>] the message or messages
    # @return [void]
    def release(sqs_msg)
      (sqs_msg.is_a?(Array) ? sqs_msg : [sqs_msg]).group_by(&:queue_url).each do |queue_url, messages|
        messages.each_slice(BATCH_LIMIT) { |batch| release_batch(queue_url, batch) }
      end
    end

    private

    # Makes up to 10 messages of one queue visible again with a single request, logging each message it fails to release.
    # A message no longer in flight is logged at debug level: there is nothing to release, e.g. a killed job deleted it
    #
    # @param queue_url [String] the URL of the queue the messages belong to
    # @param messages [Array<Shoryuken::Message>] up to 10 messages of that queue
    # @return [void]
    def release_batch(queue_url, messages)
      entries = messages.map.with_index do |message, index|
        { id: index.to_s, receipt_handle: message.data.receipt_handle, visibility_timeout: 0 }
      end

      response = messages.first.client.change_message_visibility_batch(queue_url: queue_url, entries: entries)

      response.failed.each do |failure|
        message_id = messages[failure.id.to_i].message_id

        if NOT_IN_FLIGHT_CODES.include?(failure.code)
          logger.debug { "Message #{message_id} is no longer in flight, not released: #{failure.code}: #{failure.message}" }
        else
          logger.error { "Failed to release message #{message_id}: #{failure.code}: #{failure.message}" }
        end
      end
    rescue => e
      logger.error { "Failed to release #{messages.size} messages of #{queue_url}: #{e.message}" }
    end

    # The main dispatch loop
    #
    # @return [void]
    def dispatch_loop
      # Mark that the loop has run at least once so stop_new_dispatching knows
      # it can rely on the loop to close the release signal (and otherwise
      # closes it itself to avoid a deadlock).
      @dispatch_started.make_true

      if @stop_new_dispatching.true? || !running?
        # Close (instead of push) so every pending and future
        # await_dispatching_in_progress call returns, not just the first one
        @dispatching_release_signal.close
        return
      end

      @executor.post { dispatch }
    rescue StandardError => e
      # The dispatch chain ends here, so release waiters. A rejected post means
      # the executor was shut down between the running? check and the post
      # (e.g. a hard stop racing the dispatch loop); anything else (e.g.
      # ThreadError if the OS thread limit is hit) is unexpected and re-raised
      @dispatching_release_signal.close
      raise unless rejected_execution?(e)
    end

    # Dispatches messages from a queue
    #
    # @return [void]
    def dispatch
      return unless running?

      if ready <= 0
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + MIN_DISPATCH_INTERVAL
        return unless wait_for_free_processors(1, deadline)
      end

      return sleep(MIN_DISPATCH_INTERVAL) if (queue = @polling_strategy.next_queue).nil?

      wait_for_free_processors(processors_per_receive(queue), deadline) if deadline

      # A receive now could only return messages to release
      return if @quiet.true?

      fire_event(:dispatch, false, queue_name: queue.name)

      logger.debug { "Ready: #{ready}, Busy: #{busy}, Active Queues: #{@polling_strategy.active_queues}" }

      batched_queue?(queue) ? dispatch_batch(queue) : dispatch_single_messages(queue)
    rescue => e
      handle_dispatch_error(e)
    ensure
      dispatch_loop
    end

    # Returns the count of ready processors
    #
    # @return [Integer] the number of available processors
    def ready
      @max_processors - busy
    end

    # Waits until the given number of processors are free or the deadline passes, so freed processors get messages
    # at once without a receive request for each of them
    #
    # @param wanted [Integer] the number of free processors to wait for
    # @param deadline [Float] the monotonic clock time to stop waiting at
    # @return [Boolean] true when that many processors are free
    def wait_for_free_processors(wanted, deadline)
      @in_flight_mutex.synchronize do
        while @max_processors - @in_flight.size < wanted
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if remaining <= 0

          @processor_freed.wait(@in_flight_mutex, remaining)
        end

        true
      end
    end

    # Returns how many processors one receive from a queue can keep busy
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @return [Integer] 1 for a batched queue or when the queue lookup fails, otherwise the number of messages one
    #   receive can return
    def processors_per_receive(queue)
      batched_queue?(queue) ? 1 : @fetcher.receive_limit(queue, @max_processors)
    rescue => e
      # The fetch that follows retries the same lookup, so a transient error must not stop the manager here
      logger.debug { "Receive limit lookup failed for #{queue.name}: #{e.message}" }
      1
    end

    # Handles completion of processor work
    #
    # @param queue [String] the queue name
    # @param sqs_msg [Shoryuken::Message, Array<Shoryuken::Message>] the message or batch it processed
    # @param finished [Boolean] false when the worker stopped before the job returned or raised
    # @return [void]
    def processor_done(queue, sqs_msg, finished)
      sequence_number = nil
      busy_processors = nil
      @in_flight_mutex.synchronize do
        @in_flight.delete(sqs_msg)
        @killed << sqs_msg unless finished
        @processor_freed.signal
        sequence_number = UTILIZATION_SEQUENCE.increment
        busy_processors = @in_flight.size
      end
      fire_utilization_update_event(sequence_number, busy_processors)

      client_queue = Shoryuken::Client.queues(queue)
      return unless client_queue.fifo?
      return unless @polling_strategy.respond_to?(:message_processed)

      @polling_strategy.message_processed(queue)
    rescue => e
      # Swallow (but log) failures from the SQS lookups or the strategy callback:
      # the message was already removed from the in-flight list above and the caller's ensure
      # must not run completion twice
      logger.error { "Processor completion failed for #{queue}: #{e.message}" }
      logger.debug { e.backtrace.join("\n") } unless e.backtrace.nil?
    end

    # Assigns a message to a processor
    #
    # @param queue_name [String] the queue name
    # @param sqs_msg [Aws::SQS::Types::Message, Array<Aws::SQS::Types::Message>] the message or batch
    # @return [Boolean] true when a worker got the message, false when it did not start and the caller must release it
    def assign(queue_name, sqs_msg)
      return false if @quiet.true? || !running?

      logger.debug { "Assigning #{sqs_msg.message_id}" }

      sequence_number = nil
      busy_processors = nil
      @in_flight_mutex.synchronize do
        @in_flight[sqs_msg] = true
        sequence_number = UTILIZATION_SEQUENCE.increment
        busy_processors = @in_flight.size
      end
      fire_utilization_update_event(sequence_number, busy_processors)

      # Completion runs in an ensure so it executes exactly once whether
      # processing succeeds or raises. The previous `.then { processor_done }
      # .rescue { processor_done }` chain ran completion twice when
      # processor_done itself raised, double decrementing the busy counter
      # and silently breaking the concurrency limit
      @executor.post do
        original_priority = Thread.current.priority
        # Thread#kill runs only the ensure, so the flag stays unset for a killed worker
        finished = false
        begin
          Thread.current.priority = Shoryuken.thread_priority
          Processor.process(queue_name, sqs_msg)
          finished = true
        rescue Exception
          finished = true
          raise
        ensure
          Thread.current.priority = original_priority
          processor_done(queue_name, sqs_msg, finished)
        end
      rescue Exception
        # Processor.process already passed the error to the exception handlers. A custom
        # launcher_executor may not guard its threads against it
        nil
      end

      true
    rescue StandardError => e
      raise unless rejected_execution?(e)

      # The executor was shut down (or a bounded custom launcher_executor is
      # saturated) between the running? check above and the post. The posted
      # block - and therefore processor_done - never ran, so remove the
      # in-flight entry here. Leaking it would permanently shrink `ready`
      # (@max_processors - busy) until dispatch stalls and the group stops
      # processing. The message was never processed, so we must not run the
      # FIFO message_processed callback - remove it directly instead.
      sequence_number = nil
      busy_processors = nil
      @in_flight_mutex.synchronize do
        @in_flight.delete(sqs_msg)
        sequence_number = UTILIZATION_SEQUENCE.increment
        busy_processors = @in_flight.size
      end
      fire_utilization_update_event(sequence_number, busy_processors)
      false
    end

    # Checks if an error raised by the executor's post means it rejected the block. Besides Shoryuken's own error, accepts
    # concurrent-ruby's when that gem is loaded, so its executors still work as a launcher_executor
    #
    # @param error [StandardError] the error raised by post
    # @return [Boolean] true if the executor rejected the block
    def rejected_execution?(error)
      return true if error.is_a?(Shoryuken::Errors::RejectedExecutionError)

      defined?(::Concurrent::RejectedExecutionError) ? error.is_a?(::Concurrent::RejectedExecutionError) : false
    end

    # Dispatches a batch of messages from a queue
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @return [void]
    def dispatch_batch(queue)
      batch = @fetcher.fetch(queue, BATCH_LIMIT)
      @polling_strategy.messages_found(queue.name, batch.size)
      return if batch.empty?

      release(batch) unless assign(queue.name, patch_batch!(batch))
    end

    # Dispatches individual messages from a queue. The messages no worker got are released together, so a stopping
    # manager sends one release request per receive, not one per message
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @return [void]
    def dispatch_single_messages(queue)
      messages = @fetcher.fetch(queue, ready)
      @polling_strategy.messages_found(queue.name, messages.size)

      unassigned = nil
      messages.each { |message| (unassigned ||= []) << message unless assign(queue.name, message) }
    ensure
      release(unassigned) if unassigned
    end

    # Checks if a queue uses batch message processing
    #
    # @param queue [Shoryuken::Polling::QueueConfiguration] the queue configuration
    # @return [Boolean] true if the queue is configured for batch processing
    def batched_queue?(queue)
      Shoryuken.worker_registry.batch_receive_messages?(queue.name)
    end

    # Patches a batch array with a message_id method
    #
    # @param sqs_msgs [Array<Aws::SQS::Types::Message>] the batch of messages
    # @return [Array<Aws::SQS::Types::Message>] the patched batch
    def patch_batch!(sqs_msgs)
      sqs_msgs.instance_eval do
        def message_id
          "batch-with-#{size}-messages"
        end
      end

      sqs_msgs
    end

    # Handles errors during dispatch
    #
    # @param error [Exception] the exception that occurred
    # @return [void]
    def handle_dispatch_error(error)
      logger.error { "Manager failed: #{error.message}" }
      logger.error { error.backtrace.join("\n") } unless error.backtrace.nil?

      # Stop this manager first so Launcher#healthy? surfaces the failure to
      # whoever is supervising us (the CLI Runner, or an embedding application).
      @running.make_false

      # In server (CLI) mode the Runner traps USR1 and turns it into a graceful
      # shutdown of the whole process. Launcher#failed? makes it exit non-zero,
      # so a process supervisor restarts us.
      # When embedded (no Runner), USR1 keeps its default disposition and would
      # terminate the host process - and any in-flight workers - so we must not
      # send it. The stopped manager above is enough for Launcher#healthy? to
      # report the failure to the embedding application.
      Process.kill('USR1', Process.pid) if Shoryuken.server?
    end

    # Fires a utilization update event for this group.
    #
    # The sequence number and the busy count are taken together under @in_flight_mutex whenever the count
    # changes, so within a group a higher sequence_number means a newer busy_processors even when the events
    # fire out of order: a listener can keep the event with the highest sequence_number it sees for a group
    # and drop the ones with a lower number, which then always ends at the group's real busy count. The
    # numbers are unique and increasing per process and shared by all groups; numbers taken in different
    # processes are not comparable.
    #
    # @param sequence_number [Integer] the number taken with the busy count
    # @param busy_processors [Integer] the group's busy count at that moment
    # @return [void]
    def fire_utilization_update_event(sequence_number, busy_processors)
      fire_event(
        :utilization_update, false, {
          group: @group,
          max_processors: @max_processors,
          busy_processors: busy_processors,
          sequence_number: sequence_number
        }
      )
    end
  end
end
