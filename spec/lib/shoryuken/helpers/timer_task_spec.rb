# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Shoryuken::Helpers::TimerTask do
  let(:execution_interval) { 0.1 }
  let!(:timer_task) do
    described_class.new(execution_interval: execution_interval) do
      @execution_count = (@execution_count || 0) + 1
    end
  end

  describe '#initialize' do
    it 'creates a timer task with the specified interval' do
      timer = described_class.new(execution_interval: 5) {}
      expect(timer).to be_a(described_class)
    end

    it 'requires a block' do
      expect { described_class.new(execution_interval: 5) }.to raise_error(ArgumentError, 'A block must be provided')
    end

    it 'requires a positive execution_interval' do
      message = 'execution_interval must be positive'
      expect { described_class.new(execution_interval: 0) {} }.to raise_error(ArgumentError, message)
      expect { described_class.new(execution_interval: -1) {} }.to raise_error(ArgumentError, message)
    end

    it 'accepts string numbers as execution_interval' do
      first_run = nil
      timer = described_class.new(execution_interval: '0.1') { first_run ||= Time.now }
      started = Time.now
      timer.execute
      sleep(0.2)
      timer.kill

      expect(first_run - started).to be_between(0.1, 0.15)
    end

    it 'raises ArgumentError for non-numeric execution_interval' do
      expect { described_class.new(execution_interval: 'invalid') {} }.to raise_error(ArgumentError)
      expect { described_class.new(execution_interval: nil) {} }.to raise_error(TypeError)
      expect { described_class.new(execution_interval: {}) {} }.to raise_error(TypeError)
    end

    it 'runs the task passed as a proc' do
      calls = []
      task_proc = proc { calls << :called }
      timer = described_class.new(execution_interval: 0.01, &task_proc)
      timer.execute
      sleep(0.05)
      timer.kill

      expect(calls).to include(:called)
    end

    it 'stores the execution interval' do
      timer = described_class.new(execution_interval: 5) {}
      expect(timer.instance_variable_get(:@execution_interval)).to eq(5)
    end

    it 'does not start until executed' do
      task_called = false
      threads_before = Thread.list
      timer = described_class.new(execution_interval: 0.01) { task_called = true }
      sleep(0.05)

      expect(Thread.list - threads_before).to be_empty
      expect(task_called).to be false

      timer.execute
      sleep(0.05)

      expect(timer.kill).to be true
      expect(task_called).to be true
    end
  end

  describe '#execute' do
    it 'returns self for method chaining' do
      result = timer_task.execute
      expect(result).to eq(timer_task)
      timer_task.kill
    end

    it 'marks the timer as running so a second execute starts no thread' do
      timer_task.execute
      threads_before = Thread.list
      timer_task.execute

      expect(Thread.list - threads_before).to be_empty
      timer_task.kill
    end

    it 'runs the task in a new thread' do
      task_threads = []
      timer = described_class.new(execution_interval: 0.01) { task_threads << Thread.current }
      timer.execute
      sleep(0.05)
      timer.kill

      expect(task_threads).not_to be_empty
      expect(task_threads).not_to include(Thread.current)
    end

    it 'does not start multiple times' do
      task_threads = []
      timer = described_class.new(execution_interval: 0.01) { task_threads << Thread.current }
      timer.execute
      timer.execute
      sleep(0.05)
      timer.kill

      expect(task_threads.uniq.size).to eq(1)
    end

    it 'does not execute if already killed' do
      task_called = false
      timer = described_class.new(execution_interval: 0.01) { task_called = true }
      timer.kill
      threads_before = Thread.list
      result = timer.execute
      new_threads = Thread.list - threads_before
      sleep(0.05)

      expect(result).to eq(timer)
      expect(new_threads).to be_empty
      expect(task_called).to be false
    end
  end

  describe '#kill' do
    it 'returns true when successfully killed' do
      timer_task.execute
      expect(timer_task.kill).to be true
    end

    it 'returns false when already killed' do
      timer_task.execute
      timer_task.kill
      expect(timer_task.kill).to be false
    end

    it 'prevents a later execute from restarting the task' do
      task_called = false
      timer = described_class.new(execution_interval: 0.01) { task_called = true }
      timer.execute
      timer.kill
      task_called = false
      threads_before = Thread.list
      timer.execute
      sleep(0.05)

      expect(Thread.list - threads_before).to be_empty
      expect(task_called).to be false
    end

    it 'stops the timer thread while it waits for the next run' do
      threads_before = Thread.list
      timer = described_class.new(execution_interval: 10) {}
      timer.execute
      timer_threads = Thread.list - threads_before
      Thread.pass until timer_threads.first.status == 'sleep' || !timer_threads.first.alive?
      timer.kill

      expect(timer_threads.size).to eq(1)
      expect(timer_threads.first.join(1)).to eq(timer_threads.first)
    end

    it 'is safe to call multiple times' do
      timer_task.execute
      expect { timer_task.kill }.not_to raise_error
      expect { timer_task.kill }.not_to raise_error
    end

    it 'handles case when thread is nil' do
      timer = described_class.new(execution_interval: 1) {}
      result = nil
      expect { result = timer.kill }.not_to raise_error
      expect(result).to be true
    end
  end

  describe 'execution behavior' do
    it 'executes the task at the specified interval' do
      execution_count = 0
      timer = described_class.new(execution_interval: 0.05) do
        execution_count += 1
      end

      timer.execute
      sleep(0.15) # Should allow for ~3 executions
      timer.kill

      expect(execution_count).to be >= 2
      expect(execution_count).to be <= 4 # Allow some timing variance
    end

    it 'calls the task block correctly' do
      task_called = false
      timer = described_class.new(execution_interval: 0.05) do
        task_called = true
      end

      timer.execute
      sleep(0.1)
      timer.kill

      expect(task_called).to be true
    end

    it 'handles exceptions in the task gracefully' do
      error_count = 0
      timer = described_class.new(execution_interval: 0.05) do
        error_count += 1
        raise StandardError, 'Test error'
      end

      # Capture stderr to check for error messages
      original_stderr = $stderr
      captured_stderr = StringIO.new
      $stderr = captured_stderr

      # Mock warn method to prevent warning gem from raising exceptions
      # but still capture the output
      allow_any_instance_of(Object).to receive(:warn) do |*args|
        captured_stderr.puts(*args)
      end

      timer.execute
      # The first stubbed #warn is slow on JRuby, so a fixed window can miss the
      # second tick; the deadline only bounds the wait.
      deadline = Time.now + 1
      sleep(0.01) while error_count < 2 && Time.now < deadline
      timer.kill

      error_output = captured_stderr.string
      $stderr = original_stderr

      expect(error_count).to be >= 2
      expect(error_output).to include('Test error')
    end

    it 'continues execution after exceptions' do
      execution_count = 0
      timer = described_class.new(execution_interval: 0.05) do
        execution_count += 1
        raise StandardError, 'Test error' if execution_count == 1
      end

      # Mock warn method to prevent warning gem from raising exceptions
      allow_any_instance_of(Object).to receive(:warn)

      timer.execute
      # The first stubbed #warn is slow on JRuby, so a fixed window can miss the
      # second tick; the deadline only bounds the wait.
      deadline = Time.now + 1
      sleep(0.01) while execution_count < 2 && Time.now < deadline
      timer.kill

      expect(execution_count).to be >= 2 # Should continue after first error
    end

    it 'stops execution when killed' do
      execution_count = 0
      timer = described_class.new(execution_interval: 0.05) do
        execution_count += 1
      end

      timer.execute
      sleep(0.1)
      initial_count = execution_count
      timer.kill
      sleep(0.1)
      final_count = execution_count

      expect(final_count).to eq(initial_count)
    end

    it 'respects the execution interval' do
      execution_times = []
      timer = described_class.new(execution_interval: 0.1) do
        execution_times << Time.now
      end

      timer.execute
      sleep(0.35) # Allow for ~3 executions
      timer.kill

      expect(execution_times.length).to be >= 2
      if execution_times.length >= 2
        interval = execution_times[1] - execution_times[0]
        expect(interval).to be_within(0.05).of(0.1)
      end
    end
  end

  describe 'thread safety' do
    it 'can be safely accessed from multiple threads' do
      timer = described_class.new(execution_interval: 0.1) {}

      threads = 10.times.map do
        Thread.new do
          timer.execute
          sleep(0.01)
          timer.kill
        end
      end

      threads.each(&:join)
      # Timer should be stopped after all threads complete
      expect(timer.kill).to be false
    end

    it 'handles concurrent execute calls safely' do
      timer = described_class.new(execution_interval: 0.1) {}
      threads_before = Thread.list

      threads = 5.times.map do
        Thread.new { timer.execute }
      end

      threads.each(&:join)

      expect((Thread.list - threads_before).size).to eq(1)
      timer.kill
    end

    it(
      'starts one timer thread when a second execute runs between the running check and its set',
      skip: RUBY_ENGINE == 'jruby' && 'JRuby fires no TracePoint :line events without --debug; --debug hangs this spec'
    ) do
      timer = described_class.new(execution_interval: 0.1) {}
      source = described_class.instance_method(:execute).source_location.first
      set_line = File.readlines(source).index { |line| line.strip == '@running = true' } + 1
      release = Queue.new
      parked = false

      # Park the first caller after it passed `return self if @running || @killed`, before it sets @running
      trace = TracePoint.new(:line) do |tp|
        next if parked || tp.path != source || tp.lineno != set_line

        parked = true
        release.pop
      end

      threads_before = Thread.list
      trace.enable
      begin
        first = Thread.new { timer.execute }
        Thread.pass until first.stop?
        expect(parked).to be(true)
        second = Thread.new { timer.execute }
        # Without the lock the second caller also passes the check and starts its own timer thread
        Thread.pass until second.stop?
      ensure
        release << true
        trace.disable
      end
      [first, second].each(&:join)

      expect((Thread.list - threads_before).size).to eq(1)
      timer.kill
    end

    it 'handles concurrent kill calls safely' do
      timer = described_class.new(execution_interval: 0.1) {}
      timer.execute

      threads = 5.times.map do
        Thread.new { timer.kill }
      end

      results = threads.map(&:value)

      # Only one kill should return true, others should return false
      true_count = results.count(true)
      false_count = results.count(false)

      expect(true_count).to eq(1)
      expect(false_count).to eq(4)
    end
  end

  describe 'thread priority' do
    it 'does not inherit a lowered priority from the creating thread' do
      observed = ::Queue.new

      # Shoryuken starts the visibility-extension timer from a worker thread
      # whose priority is lowered to Shoryuken.thread_priority (default -1).
      # The timer thread must not inherit that lowered priority, otherwise a
      # delayed extension under load can miss the visibility timeout and let the
      # message be redelivered (double processed).
      creator = Thread.new do
        Thread.current.priority = -1
        timer = described_class.new(execution_interval: 0.05) do
          observed << Thread.current.priority
        end
        timer.execute
        sleep(0.15)
        timer.kill
      end
      creator.join

      expect(observed.pop).to eq(0)
    end
  end

  describe '#kill while the task runs' do
    def wait_until(deadline = Time.now + 1)
      Thread.pass until yield || Time.now > deadline
    end

    it 'does not interrupt a run in progress and returns after it' do
      release = ::Queue.new
      started = ::Queue.new
      runs = 0
      reached_end = false
      timer_thread = nil

      timer = described_class.new(execution_interval: 0.01) do
        runs += 1
        timer_thread = Thread.current
        started << true
        release.pop
        reached_end = true
      end
      timer.execute
      expect(started.pop(timeout: 1)).to be(true)

      killer = Thread.new { timer.kill }
      wait_until { killer.status == 'sleep' || !killer.alive? }
      expect(killer).to be_alive

      release << true
      expect(killer.join(1)).to eq(killer)
      expect(killer.value).to be(true)
      # The block ran to its end before #kill returned
      expect(reached_end).to be(true)
      expect(timer_thread.join(1)).to eq(timer_thread)
      expect(runs).to eq(1)
    end

    it 'releases every concurrent caller once the run ends' do
      release = ::Queue.new
      started = ::Queue.new

      timer = described_class.new(execution_interval: 0.01) do
        started << true
        release.pop
      end
      timer.execute
      expect(started.pop(timeout: 1)).to be(true)

      killers = 3.times.map { Thread.new { timer.kill } }
      wait_until { killers.all? { |killer| killer.status == 'sleep' || !killer.alive? } }
      expect(killers).to all(be_alive)

      release << true
      killers.each { |killer| expect(killer.join(1)).to eq(killer) }
      results = killers.map(&:value)
      expect(results.count(true)).to eq(1)
      expect(results.count(false)).to eq(2)
    end

    it 'stops an idle timer at once without a run' do
      ran = false
      threads_before = Thread.list
      timer = described_class.new(execution_interval: 3600) { ran = true }
      timer.execute
      timer_threads = Thread.list - threads_before
      expect(timer_threads.size).to eq(1)

      killer = Thread.new { timer.kill }
      expect(killer.join(1)).to eq(killer)
      expect(killer.value).to be(true)
      expect(timer_threads.first.join(1)).to eq(timer_threads.first)
      expect(ran).to be(false)
    end

    it 'returns when called from the block' do
      results = ::Queue.new
      runs = 0
      timer = nil
      threads_before = Thread.list

      timer = described_class.new(execution_interval: 0.01) do
        runs += 1
        results << timer.kill
      end
      timer.execute
      timer_thread = (Thread.list - threads_before).first

      expect(results.pop(timeout: 1)).to be(true)
      expect(timer_thread.join(1)).to eq(timer_thread)
      expect(runs).to eq(1)
    end

    it 'returns when the run in progress raises' do
      release = ::Queue.new
      started = ::Queue.new

      timer = described_class.new(execution_interval: 0.01) do
        started << true
        release.pop
        raise StandardError, 'boom'
      end
      allow(timer).to receive(:warn)
      timer.execute
      expect(started.pop(timeout: 1)).to be(true)

      killer = Thread.new { timer.kill }
      wait_until { killer.status == 'sleep' || !killer.alive? }
      expect(killer).to be_alive

      release << true
      expect(killer.join(1)).to eq(killer)
      expect(killer.value).to be(true)
    end

    it 'returns without raising when the run in progress ends the timer thread with an error' do
      release = ::Queue.new
      started = ::Queue.new

      timer = described_class.new(execution_interval: 0.01) do
        Thread.current.report_on_exception = false
        started << true
        release.pop
        raise NotImplementedError, 'boom'
      end
      timer.execute
      expect(started.pop(timeout: 1)).to be(true)

      killer = Thread.new { timer.kill }
      wait_until { killer.status == 'sleep' || !killer.alive? }
      expect(killer).to be_alive

      # A waiting #kill must not re-raise the error that ends the timer thread:
      # the caller is a worker ending its job, and a raise there would fail a
      # good job and skip its delete.
      release << true
      expect(killer.join(1)).to eq(killer)
      expect(killer.value).to be(true)
    end

    it 'returns after an error ended the timer thread' do
      started = ::Queue.new
      threads_before = Thread.list

      timer = described_class.new(execution_interval: 0.01) do
        Thread.current.report_on_exception = false
        started << true
        raise NotImplementedError, 'boom'
      end
      timer.execute
      timer_thread = (Thread.list - threads_before).first
      expect(started.pop(timeout: 1)).to be(true)
      # No join: it would re-raise the error that ended the thread
      wait_until { !timer_thread.alive? }
      expect(timer_thread).not_to be_alive

      # The wake-up of #kill must tolerate the thread already being gone: a dead
      # thread raises on Thread#wakeup, and #kill runs in a job's ensure.
      expect(timer.kill).to be(true)
    end

    it 'does not wake a block that is running' do
      started = ::Queue.new
      ran_for = nil

      timer = described_class.new(execution_interval: 0.01) do
        started << true
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep(0.3)
        ran_for = Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
      end
      timer.execute
      expect(started.pop(timeout: 1)).to be(true)

      # A #kill that lands during the run waits for it, so it must not also wake
      # the block: a wake-up would end its sleep early, and a task call is never
      # cut off. The block is held here with sleep, the way the SDK holds one.
      killer = Thread.new { timer.kill }
      expect(killer.join(2)).to eq(killer)
      expect(killer.value).to be(true)
      expect(ran_for).to be_within(0.05).of(0.3)
    end

    it 'sleeps on after a wake-up that was not a stop' do
      threads_before = Thread.list
      runs = 0

      timer = described_class.new(execution_interval: 30) { runs += 1 }
      timer.execute
      timer_thread = (Thread.list - threads_before).first
      wait_until { timer_thread.status == 'sleep' }

      # What a wake-up that was not meant as a stop looks like: the thread wakes
      # with @killed not set. The loop checks @killed again before it runs, so the
      # tick still waits for its interval.
      timer_thread.wakeup
      sleep(0.2)
      expect(runs).to eq(0)

      timer.kill
    end
  end
end
