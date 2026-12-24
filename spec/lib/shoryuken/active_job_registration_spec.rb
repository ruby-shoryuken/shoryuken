# frozen_string_literal: true

require 'active_job'
require 'tmpdir'

RSpec.describe Shoryuken::ActiveJobRegistration do
  describe '.background_send_adapters' do
    let(:background) { double('background adapter', wait_for_pending_sends: true) }
    let(:job_background) { double('job background adapter', wait_for_pending_sends: true) }

    it 'returns each adapter that can wait for its sends once, of every job class' do
      stub_const('ActiveJob::Base', Class.new)
      jobs = [background, job_background, double('other adapter')].map { |adapter| double('job', queue_adapter: adapter) }
      allow(ActiveJob::Base).to receive_messages(queue_adapter: background, descendants: jobs)

      expect(described_class.background_send_adapters).to eq([background, job_background])
    end

    it 'does not load Active Job' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'base.rb')
        File.write(path, "raise 'loaded'")
        stub_const('ActiveJob', Module.new)
        ActiveJob.autoload(:Base, path)

        expect(described_class.background_send_adapters).to eq([])
      end
    end

    it 'returns nothing without Active Job' do
      hide_const('ActiveJob')

      expect(described_class.background_send_adapters).to eq([])
    end
  end
end
