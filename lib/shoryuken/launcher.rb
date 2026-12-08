# frozen_string_literal: true

module Shoryuken
  # Launches and coordinates Shoryuken's message processing managers.
  # Handles the lifecycle of the processing system including startup, shutdown, and health checks.
  class Launcher
    include Util

    # Seconds a shutdown waits for killed workers to stop before it releases their messages
    KILLED_WORKERS_STOP_WAIT_SECONDS = 1

    private_constant :KILLED_WORKERS_STOP_WAIT_SECONDS

    # Initializes a new Launcher with managers for each processing group
    def initialize
      @fiber_executors = []
      @managers = create_managers
      @stopping = false
      @stopped = false
      @stop_lock = ::Mutex.new
    end

    # Indicates whether the launcher is in the process of stopping.
    #
    # This flag is set to true when either {#stop} or {#stop!} is called, and is used by ActiveJob adapters to signal jobs
    # that they should checkpoint and prepare for graceful shutdown.
    #
    # @return [Boolean] true if stopping, false otherwise
    def stopping?
      @stopping
    end

    # Starts the message processing system
    #
    # @return [void]
    def start
      logger.info { 'Starting' }

      start_callback
      start_managers
    end

    # Forces an immediate stop of all processing. Does nothing once a stop has completed. Takes over a graceful stop
    # ({#stop}) that is still running in another thread once it has stopped new dispatching, so that stop no longer
    # waits for the in-progress dispatching.
    #
    # @return [void]
    def stop!
      @stop_lock.synchronize do
        next if @stopping

        @stopping = true
        initiate_stop

        # Don't await here so the timeout below is not delayed
        stop_new_dispatching
      end

      finish_stop
    end

    # Gracefully stops all processing, waiting for in-flight messages. Does nothing once a stop has started.
    #
    # @return [void]
    def stop
      signalled_managers = @stop_lock.synchronize do
        next if @stopping

        @stopping = true
        fire_event(:quiet, true)

        initiate_stop

        stop_new_dispatching
      end
      return unless signalled_managers

      await_dispatching_in_progress(signalled_managers)

      finish_stop
    end

    # Checks if all processing groups are healthy
    #
    # @return [Boolean] true if all groups are running normally
    def healthy?
      Shoryuken.groups.keys.all? do |group|
        manager = @managers.find { |m| m.group == group }
        manager&.running?
      end
    end

    # Checks if any processing group stopped because of a fatal dispatch error
    #
    # @return [Boolean] true if a fatal dispatch error stopped any manager
    def failed?
      @managers.any?(&:failed?)
    end

    private

    # Shuts the executor down, drains the ActiveJob sends and fires the stopped event, once. A second caller waits for
    # the first to finish.
    #
    # @return [void]
    def finish_stop
      @stop_lock.synchronize do
        next if @stopped

        deadline = shutdown_deadline
        shutdown_executor(deadline)

        drain_pending_active_job_sends(deadline)

        fire_event(:stopped)
        @stopped = true
      end
    end

    # Stops all managers from dispatching new messages
    #
    # @return [Array<Shoryuken::Manager>] the managers that were signalled without an error
    def stop_new_dispatching
      @managers.select do |manager|
        shutdown_step(:stop_new_dispatching) do
          manager.stop_new_dispatching
          true
        end
      end
    end

    # Waits for any in-progress dispatching to complete. Only managers that were signalled are awaited: a manager whose
    # stop_new_dispatching raised may never release its waiters, and a rescue cannot unblock that wait.
    #
    # @param managers [Array<Shoryuken::Manager>] the managers to wait for
    # @return [void]
    def await_dispatching_in_progress(managers)
      managers.each do |manager|
        shutdown_step(:await_dispatching_in_progress) { manager.await_dispatching_in_progress }
      end
    end

    # Shuts the executor down, giving in-flight workers up to the configured timeout to finish before force-killing them so
    # the process can exit. Used by both the graceful ({#stop}) and immediate ({#stop!}) shutdowns: a graceful stop still
    # waits for workers, but must not block forever on a hung one. The messages of killed workers that stopped are
    # released, so they come back at once instead of after the visibility timeout. In fiber mode the fiber executors of
    # the groups and the launcher executor share the deadline.
    #
    # @param deadline [Float, nil] monotonic time by which the executors must be done, or nil to wait without a deadline
    # @return [void]
    def shutdown_executor(deadline)
      shutdown_step(:shutdown_executor) do
        @fiber_executors.each(&:shutdown)
        executor.shutdown

        unfinished = @fiber_executors.reject do |fiber_executor|
          fiber_executor.wait_for_termination(remaining_time(deadline))
        end

        timeout = @fiber_executors.empty? ? Shoryuken.options[:timeout] : remaining_time(deadline)
        unfinished << executor unless executor.wait_for_termination(timeout)
        next if unfinished.empty?

        # Taken before the kill: a killed worker's ensure removes its message from the in-flight list
        in_flight = @managers.map { |manager| [manager, manager.in_flight_messages] }
        shutdown_step(:log_killed_workers) { log_killed_workers }
        unfinished.each(&:kill)
        release_killed_workers_messages(in_flight)
      end
    end

    # Returns the seconds left until a shutdown deadline
    #
    # @param deadline [Float, nil] monotonic time of the deadline, or nil when there is none
    # @return [Float, nil] the seconds left, never negative, or nil without a deadline
    def remaining_time(deadline)
      [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max if deadline
    end

    # Warns that the busy workers are about to be killed: a killed job logs neither "completed in" nor "failed in". With
    # no busy worker the executor may still run an idle long poll, which loses nothing, so nothing is logged.
    #
    # @return [void]
    def log_killed_workers
      busy = @managers.sum(&:busy)
      return unless busy.positive?

      logger.warn do
        "Killing #{busy} busy #{busy == 1 ? 'worker' : 'workers'} after the #{Shoryuken.options[:timeout]}s shutdown timeout"
      end
    end

    # Releases the messages of killed workers once those workers stopped. Thread#kill only asks a thread to stop: a
    # worker that masks interrupts or is in a blocking call still runs, so its message stays in flight instead of
    # reaching another consumer while the job runs. A worker removes its message from the in-flight list when it stops.
    # A worker that finished its job after the snapshot is not released: its job deleted the message or set its
    # visibility
    #
    # @param in_flight [Array<Array(Shoryuken::Manager, Array<Shoryuken::Message>)>] each manager with the messages its
    #   workers processed before the kill
    # @return [void]
    def release_killed_workers_messages(in_flight)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + KILLED_WORKERS_STOP_WAIT_SECONDS

      running = still_in_flight(in_flight)
      while running.any?(&:any?) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep 0.01
        running = still_in_flight(in_flight)
      end

      in_flight.zip(running).each do |(manager, messages), running_messages|
        manager.release(messages & manager.killed_messages)
        next if running_messages.empty?

        logger.warn do
          "#{running_messages.size} message(s) of killed workers still running in group #{manager.group} stay in " \
            'flight until their visibility timeout'
        end
      end
    end

    # Returns, per manager, the given messages its workers still process
    #
    # @param in_flight [Array<Array(Shoryuken::Manager, Array<Shoryuken::Message>)>] each manager with its messages
    # @return [Array<Array<Shoryuken::Message>>] the messages still in flight, in the order of the managers
    def still_in_flight(in_flight)
      in_flight.map { |manager, messages| messages & manager.in_flight_messages }
    end

    # Runs a single shutdown step, logging instead of raising its error so that one failing step cannot skip the
    # remaining ones (most importantly the executor shutdown)
    #
    # @param step [Symbol] name of the step, used in the log message
    # @yield the shutdown step to run
    # @return [Object, nil] the block's result, or nil if it raised
    def shutdown_step(step)
      yield
    rescue => e
      logger.error { "Shutdown step '#{step}' failed: #{e.class.name}: #{e.message}" }
      logger.debug { e.backtrace.join("\n") } unless e.backtrace.nil?
      nil
    end

    # Returns the monotonic time by which the executor shutdown and the send drain must both be done, so together they
    # stay within the configured timeout. A nil timeout means no deadline, as for the executor shutdown.
    #
    # @return [Float, nil] the deadline, in monotonic seconds, or nil when no timeout is configured
    def shutdown_deadline
      timeout = Shoryuken.options[:timeout]
      return if timeout.nil?

      Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    end

    # Drains in-flight asynchronous ActiveJob sends, so jobs enqueued just before shutdown (e.g. by a worker) reach SQS
    # instead of being dropped when the process exits. Covers the adapter of every loaded job class that supports
    # draining (i.e. ShoryukenConcurrentSendAdapter), including adapters set on a single job class.
    #
    # @param deadline [Float, nil] monotonic time by which the drain must finish, or nil to wait without a deadline
    # @return [void]
    def drain_pending_active_job_sends(deadline)
      return unless defined?(::ActiveJob::Base)

      shutdown_step(:drain_pending_active_job_sends) do
        adapters = [::ActiveJob::Base, *::ActiveJob::Base.descendants].map(&:queue_adapter).uniq
        adapters.select! { |adapter| adapter.respond_to?(:wait_for_pending_sends) }
        next if adapters.empty?

        logger.info { 'Draining in-flight ActiveJob sends' }

        drained = adapters.map do |adapter|
          adapter.wait_for_pending_sends(remaining_time(deadline))
        end

        logger.warn { 'Timed out draining in-flight ActiveJob sends; some may not have been delivered' } unless drained.all?
      end
    end

    # Returns the executor for running async operations
    #
    # Owns a dedicated executor rather than borrowing Concurrent.global_io_executor: {#stop} and {#stop!} shut down and kill
    # this executor, and destroying the process-global pool would break anything else relying on it (including Shoryuken's
    # own ShoryukenConcurrentSendAdapter) and prevent a fresh launcher from starting in the same process.
    #
    # @return [#post, #running?, #shutdown, #wait_for_termination, #kill] the executor (see {Options#launcher_executor})
    def executor
      @_executor ||= Shoryuken.launcher_executor || Concurrent::CachedThreadPool.new(auto_terminate: true)
    end

    # Starts all managers in parallel futures
    #
    # @return [void]
    def start_managers
      @managers.each do |manager|
        Concurrent::Future.execute { manager.start }
      end
    end

    # Initiates the stop sequence
    #
    # @return [void]
    def initiate_stop
      logger.info { 'Shutting down' }

      stop_callback
    end

    # Executes the start callback and fires startup event
    #
    # @return [void]
    def start_callback
      if (callback = Shoryuken.start_callback)
        logger.debug { 'Calling start_callback' }
        callback.call
      end

      fire_event(:startup)
    end

    # Executes the stop callback and fires shutdown event
    #
    # @return [void]
    def stop_callback
      if (callback = Shoryuken.stop_callback)
        logger.debug { 'Calling stop_callback' }
        shutdown_step(:stop_callback) { callback.call }
      end

      fire_event(:shutdown, true)
    end

    # Creates managers for each configured processing group
    #
    # @return [Array<Shoryuken::Manager>] the created managers
    def create_managers
      Shoryuken.groups.map do |group, options|
        Shoryuken::Manager.new(
          group,
          Shoryuken::Fetcher.new(group),
          Shoryuken.polling_strategy(group).new(options[:queues], Shoryuken.delay(group)),
          options[:concurrency],
          executor,
          processor_executor(options[:concurrency])
        )
      end
    end

    # Returns the executor a group's workers run on: the launcher executor in thread mode, a fiber executor of its own
    # limited to the group's concurrency in fiber mode
    #
    # @param concurrency [Integer] the maximum number of the group's messages that run at once
    # @return [#post] the executor
    # @raise [Errors::InvalidConfigurationError] when the executor mode is unknown or the async gem is missing
    def processor_executor(concurrency)
      case Shoryuken.executor
      when :thread
        executor
      when :fiber
        Shoryuken::Helpers::FiberExecutor.new(concurrency).tap { |fiber_executor| @fiber_executors << fiber_executor }
      else
        raise Errors::InvalidConfigurationError, "executor needs to be :thread or :fiber, got #{Shoryuken.executor.inspect}"
      end
    end
  end
end
