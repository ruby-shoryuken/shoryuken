# frozen_string_literal: true

RSpec.describe Shoryuken do
  describe '.healthy?' do
    before do
      allow(Shoryuken::Runner).to receive(:instance).and_return(double(:instance, healthy?: :some_result))
    end

    it 'delegates to the runner instance' do
      expect(described_class.healthy?).to eq(:some_result)
    end
  end

  describe '.enable_reloading?' do
    it 'returns false by default' do
      expect(Shoryuken.enable_reloading?).to be(false)
    end

    it 'returns true when the writer sets the option' do
      Shoryuken.enable_reloading = true

      expect(Shoryuken.enable_reloading?).to be(true)
    end

    it 'has no plain reader' do
      expect { Shoryuken.enable_reloading }.to raise_error(NoMethodError)
    end
  end
end
