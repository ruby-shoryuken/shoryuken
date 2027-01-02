# frozen_string_literal: true

module Shoryuken
  module Helpers
    # A thread pool that grows on demand and reuses idle threads, removing a thread once it has been idle for 60 seconds.
    # Replaces Concurrent::CachedThreadPool without external dependencies, and meets the executor contract described in
    # {Shoryuken::Options#launcher_executor}.
    class ThreadPool
      # Seconds an idle thread waits for a new block before it exits
      IDLE_TIMEOUT = 60

      private_constant :IDLE_TIMEOUT

      # Initializes a new ThreadPool with no threads
      def initialize
        @mutex = Mutex.new
        @queue = ::Queue.new
        @threads = Set.new
        @idle = 0
        @starting = 0
        @running = true
      end

      # Runs the block on a pool thread, starting a new thread when none is idle. Returns without waiting for the block.
      # An error raised by the block is logged; it does not stop the thread.
      #
      # @yield the block to run
      # @return [true] once the block is accepted
      # @raise [Shoryuken::Errors::RejectedExecutionError] when the pool is shut down
      def post(&block)
        return true unless needs_thread?(block)

        # Started outside the mutex: under a burst of posts, holding it here keeps finished threads from becoming idle,
        # so every post starts yet another thread
        begin
          thread = start_thread([block])
        ensure
          @mutex.synchronize do
            @threads << thread if thread
            @starting -= 1
          end
        end

        true
      end

      # Checks if the pool accepts new blocks
      #
      # @return [Boolean] false once the pool is shut down
      def running?
        @running
      end

      # Stops accepting new blocks. Blocks already posted still run.
      #
      # @return [void]
      def shutdown
        @mutex.synchronize do
          @running = false
          @queue.close
        end
      end

      # Waits for the pool threads to finish after {#shutdown}
      #
      # @param timeout [Numeric, nil] maximum seconds to wait; nil waits indefinitely
      # @return [Boolean] true if all threads finished, false if the timeout elapsed first
      def wait_for_termination(timeout = nil)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout if timeout

        threads.all? do |thread|
          remaining = [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max if deadline
          thread.join(remaining)
        end
      end

      # Shuts the pool down, drops the blocks not yet started and kills the threads running blocks
      #
      # @return [void]
      def kill
        @mutex.synchronize do
          @running = false
          @queue.close
          @queue.clear
        end

        # Killed outside the mutex: Thread#kill can hand the GVL to the killed thread before it returns
        threads.each(&:kill)
      end

      private

      # Hands the block to an idle thread, or reserves the start of a new thread for it
      #
      # @param block [Proc] the posted block
      # @return [Boolean] true if the caller must start a new thread for the block
      # @raise [Shoryuken::Errors::RejectedExecutionError] when the pool is shut down
      def needs_thread?(block)
        @mutex.synchronize do
          raise Errors::RejectedExecutionError, 'The thread pool is shut down' unless @running

          if @idle.positive?
            @idle -= 1
            @queue << block
            false
          else
            @starting += 1
            true
          end
        end
      end

      # Returns the pool threads, including the ones a post accepted before a shutdown is still starting
      #
      # @return [Array<Thread>] the pool threads
      def threads
        loop do
          threads = @mutex.synchronize { @threads.to_a if @starting.zero? }
          return threads if threads

          Thread.pass
        end
      end

      # Starts a pool thread. The block is passed in an Array the thread empties, and from a method without other
      # locals, so an idle thread keeps no reference to a block it already ran (or to what that block captured)
      #
      # @param pending [Array<Proc>] the first block to run
      # @return [Thread] the started thread
      def start_thread(pending)
        Thread.new(pending) { |tasks| work(tasks) }
      end

      # Runs blocks on the current pool thread until the pool shuts down or the thread stays idle for too long
      #
      # @param pending [Array<Proc>] the next block to run
      # @return [void]
      def work(pending)
        until pending.empty?
          run(pending.shift)
          next_task(pending)
        end
      end

      # Runs a block, logging its error
      #
      # @param task [Proc] the block to run
      # @return [void]
      def run(task)
        task.call
      rescue Exception => e
        Shoryuken.logger.error { "Thread pool block failed: #{e.class.name}: #{e.message}" }
        Shoryuken.logger.debug { e.backtrace.join("\n") } unless e.backtrace.nil?
      end

      # Waits for the next posted block and adds it to pending; leaves pending empty when the thread must exit. The mutex
      # is held only with interrupts deferred: a thread killed while it waits for a Mutex can consume the unlock wakeup
      # and leave the other waiters asleep forever.
      #
      # @param pending [Array<Proc>] receives the next block
      # @return [void]
      def next_task(pending)
        Thread.handle_interrupt(Object => :never) { @mutex.synchronize { @idle += 1 } }

        loop do
          task = @queue.pop(timeout: IDLE_TIMEOUT)
          return pending << task if task
          return if @queue.closed?
          return if Thread.handle_interrupt(Object => :never) { @mutex.synchronize { retire_idle_thread } }
        end
      end

      # Removes the current idle thread from the pool unless a posted block has reserved it. Callers must hold the mutex.
      #
      # @return [Boolean] true if the thread was removed and must exit
      def retire_idle_thread
        return false unless @idle.positive?

        @idle -= 1
        @threads.delete(Thread.current)
        true
      end
    end
  end
end
