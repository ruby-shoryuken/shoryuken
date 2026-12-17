# frozen_string_literal: true

require 'shoryuken/active_job/job_wrapper'

describe 'Shoryuken::Util' do
  subject do
    Class.new do
      extend Shoryuken::Util
    end
  end

  describe '#unparse_queues' do
    it 'returns queues and weights' do
      queues = %w[queue1 queue1 queue2 queue3 queue4 queue4 queue4]

      expect(subject.unparse_queues(queues)).to eq([['queue1', 2], ['queue2', 1], ['queue3', 1], ['queue4', 3]])
    end
  end

  describe '#worker_name' do
    let(:sqs_msg) do
      double Shoryuken::Message, message_id: 'fc754df7-9cc2-4c41-96ca-5996a44b771e', message_attributes: message_attributes
    end

    context 'when has integration with ActiveJob' do
      let(:message_attributes) do
        { 'shoryuken_class' => { string_value: 'Shoryuken::ActiveJob::JobWrapper' } }
      end

      let(:body) do
        { 'job_class' => 'TestJob' }
      end

      it 'returns ActiveJob worker name' do
        expect(subject.worker_name(Shoryuken::ActiveJob::JobWrapper, sqs_msg, body)).to eq 'ActiveJob/TestJob'
      end

      it 'returns the name of the worker that runs instead of the wrapper' do
        expect(subject.worker_name(TestWorker, sqs_msg, body)).to eq 'TestWorker'
      end

      it 'returns the wrapper name when the body is not a Hash' do
        expect(subject.worker_name(Shoryuken::ActiveJob::JobWrapper, sqs_msg, 'x')).to eq 'Shoryuken::ActiveJob::JobWrapper'
      end
    end

    context 'when has not integration with ActiveJob' do
      let(:message_attributes) { {} }

      it 'returns Shoryuken worker name' do
        expect(subject.worker_name(TestWorker, sqs_msg)).to eq 'TestWorker'
      end
    end
  end

  describe '#fire_event' do
    let(:value_holder) { Object.new }
    let(:callback_without_options) { proc { value_holder.value = :without_options } }
    let(:callback_with_options) { proc { |options| value_holder.value = [:with_options, options] } }

    before do
      Shoryuken.reset_monitor!
    end

    after :all do
      Shoryuken.options[:lifecycle_events].delete(:some_event)
      Shoryuken.reset_monitor!
    end

    it 'triggers callbacks that do not accept arguments' do
      Shoryuken.options[:lifecycle_events][:some_event] = [callback_without_options]

      expect(value_holder).to receive(:value=).with(:without_options)
      subject.fire_event(:some_event)
    end

    it 'triggers callbacks that accept an argument' do
      Shoryuken.options[:lifecycle_events][:some_event] = [callback_with_options]

      expect(value_holder).to receive(:value=).with([:with_options, { my_option: :some_option }])
      subject.fire_event(:some_event, false, my_option: :some_option)
    end

    it 'fires handlers in reverse order consistently across repeated reverse firings' do
      order = []
      Shoryuken.options[:lifecycle_events][:some_event] = [
        ->(_) { order << :a },
        ->(_) { order << :b },
        ->(_) { order << :c }
      ]

      # e.g. :shutdown is fired with reverse: true and can fire more than once
      # (stop! while stop is still running); every firing must use the same reversed order.
      subject.fire_event(:some_event, true)
      subject.fire_event(:some_event, true)

      expect(order).to eq(%i[c b a c b a])
    end

    it 'does not mutate the stored handler array when firing in reverse' do
      handlers = [->(_) {}, ->(_) {}]
      original = handlers.dup
      Shoryuken.options[:lifecycle_events][:some_event] = handlers

      subject.fire_event(:some_event, true)

      expect(Shoryuken.options[:lifecycle_events][:some_event]).to eq(original)
    end

    context 'instrumentation' do
      it 'publishes mapped event for known lifecycle events' do
        events = []
        Shoryuken.monitor.subscribe('app.started') { |e| events << e }

        Shoryuken.options[:lifecycle_events][:startup] = []
        subject.fire_event(:startup)

        expect(events.size).to eq(1)
        expect(events.first.name).to eq('app.started')
        expect(events.first[:legacy_event]).to eq(:startup)
      end

      it 'publishes legacy.* event for unknown lifecycle events' do
        events = []
        Shoryuken.monitor.subscribe('legacy.dispatch') { |e| events << e }

        Shoryuken.options[:lifecycle_events][:dispatch] = []
        subject.fire_event(:dispatch)

        expect(events.size).to eq(1)
        expect(events.first.name).to eq('legacy.dispatch')
      end

      it 'includes event_options in the payload' do
        events = []
        Shoryuken.monitor.subscribe('app.stopped') { |e| events << e }

        Shoryuken.options[:lifecycle_events][:stopped] = []
        subject.fire_event(:stopped, false, custom_key: 'custom_value')

        expect(events.first[:custom_key]).to eq('custom_value')
      end
    end
  end
end
