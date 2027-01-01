# frozen_string_literal: true

require 'shared_examples_for_active_job'
require 'active_job/queue_adapters/shoryuken_adapter'
require 'active_support/core_ext/numeric/time'

RSpec.describe ActiveJob::QueueAdapters::ShoryukenAdapter do
  include_examples 'active_job_adapters'

  it 'inherits from AbstractAdapter without Rails' do
    expect(defined?(Rails)).to be_nil
    expect(described_class.superclass).to eq(ActiveJob::QueueAdapters::AbstractAdapter)
  end

  describe '#enqueue_after_transaction_commit?' do
    it 'returns true to support Rails 7.2+ transaction commit behavior' do
      adapter = described_class.new
      expect(adapter.enqueue_after_transaction_commit?).to eq(true)
    end
  end

  describe '#stopping?' do
    it 'accepts the job, which Rails 8.2 passes' do
      launcher = instance_double(Shoryuken::Launcher, stopping?: true)
      allow(Shoryuken::Runner.instance).to receive(:launcher).and_return(launcher)

      expect(described_class.new.stopping?(job)).to be(true)
    end
  end

  describe '.instance' do
    it 'returns the same instance (singleton pattern)' do
      instance1 = described_class.instance
      instance2 = described_class.instance
      expect(instance1).to be(instance2)
    end

    it 'returns a ShoryukenAdapter instance' do
      expect(described_class.instance).to be_a(described_class)
    end
  end
end
