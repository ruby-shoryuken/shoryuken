# frozen_string_literal: true

load File.expand_path('../../bin/integrations', __dir__)

RSpec.describe IntegrationRunner do
  before { allow(Etc).to receive(:nprocessors).and_return(2) }

  describe 'jobs option' do
    it 'runs two specs per CPU without it' do
      runner = described_class.new(%w[-v fifo])

      expect(runner.jobs).to eq(4)
      expect(runner.filters).to eq(%w[fifo])
    end

    it 'keeps a filter that contains -j' do
      runner = described_class.new(%w[worker-jobs])

      expect(runner.jobs).to eq(4)
      expect(runner.filters).to eq(%w[worker-jobs])
    end

    [%w[-j 5], %w[--jobs 5], %w[-j5], %w[-j=5], %w[--jobs=5]].each do |option|
      it "takes the count from #{option.join(' ')}" do
        runner = described_class.new([*option, 'fifo', 'retry'])

        expect(runner.jobs).to eq(5)
        expect(runner.filters).to eq(%w[fifo retry])
      end
    end

    [%w[-j], %w[-j 0], %w[-j fifo], %w[-j0], %w[--jobs=], %w[--jobs=x], %w[-j-1]].each do |option|
      it "exits with status 1 on #{option.join(' ')}" do
        expect do
          expect { described_class.new(option) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
        end.to output("-j needs a positive number of parallel specs\n").to_stderr
      end
    end
  end
end
