# frozen_string_literal: true

RSpec.describe Shoryuken::Contracts::Base do
  describe '.format_errors' do
    it 'joins the key path and the message of one error' do
      expect(described_class.format_errors({ concurrency: 'is invalid' })).to eq('concurrency is invalid')
    end

    it 'keeps a nested key path on its own line' do
      expect(described_class.format_errors({ 'groups.custom.concurrency': 'is invalid' }))
        .to eq('groups.custom.concurrency is invalid')
    end

    it 'prints one line per error, in order' do
      errors = { concurrency: 'is invalid', delay: 'is too small', 'groups.custom.queues': 'is invalid' }

      expect(described_class.format_errors(errors))
        .to eq("concurrency is invalid\ndelay is too small\ngroups.custom.queues is invalid")
    end
  end
end
