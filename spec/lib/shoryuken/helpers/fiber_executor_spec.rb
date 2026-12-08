# frozen_string_literal: true

require 'async'

RSpec.describe Shoryuken::Helpers::FiberExecutor do
  subject(:executor) { described_class.new(limit) }

  let(:limit) { 2 }

  after do
    executor.shutdown
    executor.wait_for_termination(5)
  end

  describe '#post' do
    it 'runs the block as a task under a Fiber scheduler, not on the calling thread' do
      ran = ::Queue.new

      executor.post { ran << [Fiber.scheduler, Thread.current] }
      scheduler, thread = ran.pop

      expect(scheduler).to be_a(Async::Scheduler)
      expect(thread).not_to eq(Thread.current)
    end

    it 'runs every block on one thread' do
      threads = ::Queue.new

      5.times { executor.post { threads << Thread.current } }

      expect(Array.new(5) { threads.pop }.uniq.size).to eq(1)
    end

    it 'runs no more than limit blocks at once' do
      running = Shoryuken::Helpers::AtomicCounter.new(0)
      peaks = ::Queue.new

      6.times do
        executor.post do
          peaks << running.increment
          sleep(0.05)
          running.decrement
        end
      end
      executor.shutdown
      executor.wait_for_termination(5)

      expect(Array.new(6) { peaks.pop }.max).to eq(limit)
    end

    it 'raises Concurrent::RejectedExecutionError once shut down' do
      executor.shutdown

      expect { executor.post {} }.to raise_error(Concurrent::RejectedExecutionError)
    end

    it 'raises Concurrent::RejectedExecutionError when a shutdown lands after the running check' do
      executor.shutdown
      allow(executor).to receive(:running?).and_return(true)

      expect { executor.post {} }.to raise_error(Concurrent::RejectedExecutionError)
    end
  end

  describe '#wait_for_termination' do
    it 'returns true when nothing was posted' do
      executor.shutdown

      expect(executor.wait_for_termination(1)).to be(true)
    end

    it 'waits for the queued and running blocks after a shutdown' do
      done = Shoryuken::Helpers::AtomicCounter.new(0)

      4.times { executor.post { sleep(0.05) && done.increment } }
      executor.shutdown

      expect(executor.wait_for_termination(5)).to be(true)
      expect(done.value).to eq(4)
    end

    it 'returns false when the blocks do not finish within the timeout' do
      executor.post { sleep(1) }
      executor.shutdown

      expect(executor.wait_for_termination(0.05)).to be(false)
      executor.kill
    end
  end

  describe '#kill' do
    it 'does nothing when nothing was posted' do
      executor.shutdown

      expect { executor.kill }.not_to raise_error
    end
  end

  describe '.killed?' do
    it 'is false outside a killed executor' do
      expect(described_class.killed?).to be(false)
    end

    it 'is false in a task that finishes' do
      flags = ::Queue.new
      executor.post { flags << described_class.killed? }
      executor.shutdown
      executor.wait_for_termination(5)

      expect(flags.pop(timeout: 5)).to be(false)
    end

    it 'is true in a task cancelled by #kill' do
      flags = ::Queue.new
      started = ::Queue.new
      executor.post do
        started << true
        sleep(5)
      ensure
        flags << described_class.killed?
      end
      started.pop(timeout: 5)
      executor.shutdown
      executor.kill

      expect(flags.pop(timeout: 5)).to be(true)
    end
  end

  describe '#running?' do
    it 'is false once shut down' do
      expect { executor.shutdown }.to change(executor, :running?).from(true).to(false)
    end
  end

  context 'when the async gem is missing' do
    before { executor }

    it 'raises an InvalidConfigurationError that names the gem' do
      allow_any_instance_of(described_class).to receive(:require).and_call_original
      allow_any_instance_of(described_class)
        .to receive(:require).with('async').and_raise(LoadError, 'cannot load such file -- async')

      expect { described_class.new(1) }.to raise_error(
        Shoryuken::Errors::InvalidConfigurationError,
        "The fiber executor needs the async gem. Add `gem 'async'` to your Gemfile (cannot load such file -- async)"
      )
    end
  end
end
