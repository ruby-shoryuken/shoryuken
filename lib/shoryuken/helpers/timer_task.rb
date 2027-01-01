# frozen_string_literal: true

module Shoryuken
  module Helpers
    # A thread-safe timer task implementation.
    # Drop-in replacement for Concurrent::TimerTask without external dependencies.
    class TimerTask
      # Initializes a new TimerTask
      #
      # @param execution_interval [Float] interval in seconds between task executions
      # @param task [Proc] the task to execute on each interval (provided as a block)
      # @return [TimerTask] a new TimerTask instance
      # @raise [ArgumentError] if no block is provided or interval is not positive
      # @yield the task to execute on each interval
      def initialize(execution_interval:, &task)
        raise ArgumentError, 'A block must be provided' unless block_given?

        @execution_interval = Float(execution_interval)
        raise ArgumentError, 'execution_interval must be positive' if @execution_interval <= 0

        @task = task
        @mutex = Mutex.new
        @thread = nil
        @running = false
        @killed = false
        @executing = false
        @stop_signal = ::Queue.new
        @finished = ::Queue.new
      end

      # Starts the timer task execution
      #
      # @return [TimerTask] self for method chaining
      def execute
        @mutex.synchronize do
          return self if @running || @killed

          @running = true
          @thread = Thread.new { run_timer_loop }
        end
        self
      end

      # Stops the timer task. A timer that is waiting for its next run ends at once. A run already in progress is never
      # interrupted: #kill waits for it to finish, so a task call is never cut off. A #kill from inside the task block
      # does not wait for itself.
      #
      # @return [Boolean] true on the first call, false on any later call
      def kill
        first = nil
        wait = false

        @mutex.synchronize do
          first = !@killed
          @killed = true
          @running = false
          wait = @executing && Thread.current != @thread
        end

        # Neither the wake-up nor the wait may hold the mutex: the block being waited
        # for clears @executing under that same mutex, and a #kill caller can be
        # force-killed by the worker pool while it waits.
        #
        # A sentinel wakes a pop that is waiting with a timeout on every engine.
        # Closing the queue does not on JRuby, where an idle timer would then stay
        # parked for a whole interval after #kill instead of stopping at once.
        @stop_signal.push(:stop) if first
        @finished.pop if wait
        first
      end

      private

      # Claims the next tick for execution, or ends the loop when the task was killed
      #
      # @return [Boolean] true when the tick may run, false when the loop must end
      def begin_execution
        @mutex.synchronize do
          return false if @killed

          @executing = true
          true
        end
      end

      # Runs the timer loop in a separate thread
      #
      # @return [void]
      def run_timer_loop
        # The timer thread inherits the priority of the thread that called
        # #execute. Shoryuken runs workers at a lowered priority
        # (Shoryuken.thread_priority, default -1) and starts the
        # auto-visibility-extension timer from inside that worker thread, so the
        # timer would otherwise inherit -1. A latency-sensitive timer must not
        # run below normal priority: under CPU contention a delayed extension can
        # miss the visibility timeout and let the message be redelivered (double
        # processed). Reset to normal priority.
        Thread.current.priority = 0

        loop do
          # The pop returns nil when the interval passes and :stop when #kill woke
          # it, so the @killed check in begin_execution decides, not the return value.
          @stop_signal.pop(timeout: @execution_interval)
          break unless begin_execution

          begin
            @task.call
          rescue => e
            # Log the error but continue running
            # This matches the behavior of Concurrent::TimerTask
            warn "TimerTask execution error: #{e.message}"
            warn e.backtrace.join("\n") if e.backtrace
          ensure
            @mutex.synchronize { @executing = false }
          end
        end
      ensure
        @running = false
        # Closing releases every #kill caller waiting for a run in progress. It
        # must run even when the loop ends through an exception, and it needs no
        # mutex: Queue#close is thread-safe on its own.
        @finished.close
      end
    end
  end
end
