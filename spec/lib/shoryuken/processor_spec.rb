# frozen_string_literal: true

RSpec.describe Shoryuken::Processor do
  let(:manager)   { double Shoryuken::Manager }
  let(:sqs_queue) { double Shoryuken::Queue, visibility_timeout: 30 }
  let(:queue)     { 'default' }

  let(:sqs_msg) do
    double(
      Shoryuken::Message,
      queue_url: queue,
      body: 'test',
      message_attributes: {},
      message_id: SecureRandom.uuid,
      receipt_handle: SecureRandom.uuid
    )
  end

  before do
    allow(manager).to receive(:async).and_return(manager)
    allow(manager).to receive(:real_thread)
    allow(Shoryuken::Client).to receive(:queues).with(queue).and_return(sqs_queue)
  end

  subject { described_class.new(queue, sqs_msg) }

  describe '#process' do
    it 'sets log context' do
      expect(Shoryuken::Logging).to receive(:with_context).with("TestWorker/#{queue}/#{sqs_msg.message_id}")

      allow_any_instance_of(TestWorker).to receive(:perform)
      allow(sqs_msg).to receive(:body)

      subject.process
    end

    context 'instrumentation' do
      before do
        Shoryuken.reset_monitor!
      end

      after do
        Shoryuken.reset_monitor!
      end

      it 'publishes message.processed event on success' do
        events = []
        Shoryuken.monitor.subscribe('message.processed') { |e| events << e }

        allow_any_instance_of(TestWorker).to receive(:perform)

        subject.process

        expect(events.size).to eq(1)
        expect(events.first[:queue]).to eq(queue)
        expect(events.first[:message_id]).to eq(sqs_msg.message_id)
        expect(events.first[:worker]).to eq('TestWorker')
        expect(events.first.duration).to be_a(Float)
      end

      it 'includes exception info in message.processed event on error (ActiveSupport-compatible)' do
        events = []
        Shoryuken.monitor.subscribe('message.processed') { |e| events << e }

        allow_any_instance_of(TestWorker).to receive(:perform).and_raise(StandardError, 'test error')

        expect { subject.process }.to raise_error(StandardError, 'test error')

        expect(events.size).to eq(1)
        expect(events.first[:queue]).to eq(queue)
        expect(events.first[:message_id]).to eq(sqs_msg.message_id)
        expect(events.first[:exception]).to eq(['StandardError', 'test error'])
        expect(events.first[:exception_object]).to be_a(StandardError)
        expect(events.first[:exception_object].message).to eq('test error')
      end

      it 'publishes error.occurred event on error (Karafka-style)' do
        error_events = []
        Shoryuken.monitor.subscribe('error.occurred') { |e| error_events << e }

        allow_any_instance_of(TestWorker).to receive(:perform).and_raise(StandardError, 'test error')

        expect { subject.process }.to raise_error(StandardError, 'test error')

        expect(error_events.size).to eq(1)
        expect(error_events.first[:type]).to eq('message.processed')
        expect(error_events.first[:queue]).to eq(queue)
        expect(error_events.first[:error]).to be_a(StandardError)
        expect(error_events.first[:error_class]).to eq('StandardError')
        expect(error_events.first[:error_message]).to eq('test error')
      end
    end

    context 'when custom middleware' do
      let(:queue) { 'worker_called_middleware' }

      class WorkerCalledMiddleware
        def call(worker, queue, sqs_msg, _body)
          # called is defined with `allow(...).to receive(...)`
          worker.called(sqs_msg, queue)
          yield
        end
      end

      before do
        stub_const(
          'WorkerCalledMiddlewareWorker',
          Class.new do
            include Shoryuken::Worker

            shoryuken_options queue: 'worker_called_middleware'

            def perform(sqs_msg, body); end
          end
        )
      end

      context 'server' do
        before do
          allow_any_instance_of(Shoryuken::Options).to receive(:server?).and_return(true)

          Shoryuken.configure_server do |config|
            config.server_middleware do |chain|
              chain.add WorkerCalledMiddleware
            end
          end
        end

        after do
          Shoryuken.configure_server do |config|
            config.server_middleware do |chain|
              chain.remove WorkerCalledMiddleware
            end
          end
        end

        it 'invokes middleware' do
          expect_any_instance_of(WorkerCalledMiddlewareWorker).to receive(:perform).with(sqs_msg, sqs_msg.body)
          expect_any_instance_of(WorkerCalledMiddlewareWorker).to receive(:called).with(sqs_msg, queue)

          subject.process
        end
      end

      context 'client' do
        before do
          allow_any_instance_of(Shoryuken::Options).to receive(:server?).and_return(false)

          Shoryuken.configure_server do |config|
            config.server_middleware do |chain|
              chain.add WorkerCalledMiddleware
            end
          end
        end

        after do
          Shoryuken.configure_server do |config|
            config.server_middleware do |chain|
              chain.remove WorkerCalledMiddleware
            end
          end
        end

        it "doesn't invoke middleware" do
          expect_any_instance_of(WorkerCalledMiddlewareWorker).to receive(:perform).with(sqs_msg, sqs_msg.body)
          expect_any_instance_of(WorkerCalledMiddlewareWorker).to_not receive(:called).with(sqs_msg, queue)

          subject.process
        end
      end
    end

    it 'performs with delete' do
      TestWorker.get_shoryuken_options['auto_delete'] = true

      expect_any_instance_of(TestWorker).to receive(:perform).with(sqs_msg, sqs_msg.body)

      expect(sqs_queue).to receive(:delete_messages).with(entries: [{ id: '0', receipt_handle: sqs_msg.receipt_handle }])

      subject.process
    end

    context 'when the worker leaves a Fiber scheduler set' do
      let(:scheduler) do
        Class.new do
          def block(*); end
          def unblock(*); end
          def kernel_sleep(*); end
          def io_wait(*); end
          def fiber_interrupt(*); end
          def close; end
        end.new
      end

      it 'sets back the previous scheduler and logs a warning' do
        allow_any_instance_of(TestWorker).to receive(:perform) { Fiber.set_scheduler(scheduler) }
        allow(sqs_queue).to receive(:delete_messages)

        expect(Shoryuken.logger).to receive(:warn) do |&block|
          expect(block.call).to eq(
            "A job on #{queue} left a Fiber scheduler set; Shoryuken set back the previous one after the job"
          )
        end

        subject.process

        expect(Fiber.scheduler).to be_nil
      end

      it 'sets back the previous scheduler when the worker raises' do
        allow_any_instance_of(TestWorker).to receive(:perform) do
          Fiber.set_scheduler(scheduler)
          raise 'failed'
        end
        allow(Shoryuken.logger).to receive(:warn)

        expect { subject.process }.to raise_error('failed')
        expect(Fiber.scheduler).to be_nil
      end
    end

    context 'when an exception handler raises' do
      let(:failing_handler) { ->(_error, _queue, _sqs_msg) { raise ArgumentError, 'notifier down' } }
      let(:handled) { [] }
      let(:recording_handler) { ->(error, handler_queue, _sqs_msg) { handled << [error.message, handler_queue] } }

      before do
        allow_any_instance_of(TestWorker).to receive(:perform).and_raise(RuntimeError, 'job failed')
        Shoryuken.exception_handlers = [failing_handler, recording_handler]
      end

      it 'calls the next handlers and re-raises the job error' do
        allow(Shoryuken.logger).to receive(:error)

        expect { subject.process }.to raise_error(RuntimeError, 'job failed')
        expect(handled).to eq([['job failed', queue]])
      end

      it 'logs the handler failure' do
        messages = []
        allow(Shoryuken.logger).to receive(:error) { |&block| messages << block.call }

        expect { subject.process }.to raise_error(RuntimeError, 'job failed')
        expect(messages).to eq(["Exception handler #{failing_handler.inspect} failed: ArgumentError: notifier down"])
      end

      it 'logs a handler object by its class name, not its state' do
        stub_const(
          'WebhookNotifier',
          Class.new do
            def initialize(url)
              @url = url
            end

            def call(*)
              raise IOError, 'webhook down'
            end
          end
        )
        Shoryuken.exception_handlers = [WebhookNotifier.new('https://hooks.example.com/SECRET'), recording_handler]
        messages = []
        allow(Shoryuken.logger).to receive(:error) { |&block| messages << block.call }

        expect { subject.process }.to raise_error(RuntimeError, 'job failed')
        expect(messages).to eq(['Exception handler WebhookNotifier failed: IOError: webhook down'])
        expect(handled).to eq([['job failed', queue]])
      end

      it 'logs a handler object of an anonymous class by its class' do
        handler_class = Class.new do
          def call(*)
            raise IOError, 'webhook down'
          end
        end
        Shoryuken.exception_handlers = [handler_class.new]
        messages = []
        allow(Shoryuken.logger).to receive(:error) { |&block| messages << block.call }

        expect { subject.process }.to raise_error(RuntimeError, 'job failed')
        expect(messages).to eq(["Exception handler #{handler_class} failed: IOError: webhook down"])
        expect(handler_class.to_s).to start_with('#<Class:0x')
      end

      it 'logs a handler module by its name' do
        stub_const('FailingNotifier', Module.new)
        FailingNotifier.define_singleton_method(:call) { |*| raise IOError, 'notifier down' }
        Shoryuken.exception_handlers = [FailingNotifier]
        messages = []
        allow(Shoryuken.logger).to receive(:error) { |&block| messages << block.call }

        expect { subject.process }.to raise_error(RuntimeError, 'job failed')
        expect(messages).to eq(['Exception handler FailingNotifier failed: IOError: notifier down'])
      end
    end

    context 'when an exception handler raises a non-StandardError' do
      before do
        allow_any_instance_of(TestWorker).to receive(:perform).and_raise(RuntimeError, 'job failed')
        Shoryuken.exception_handlers = [->(_error, _queue, _sqs_msg) { raise Interrupt }]
      end

      it 'lets it propagate' do
        expect { subject.process }.to raise_error(Interrupt)
      end
    end

    it 'does not warn when the worker leaves no Fiber scheduler set' do
      allow_any_instance_of(TestWorker).to receive(:perform)
      allow(sqs_queue).to receive(:delete_messages)

      expect(Shoryuken.logger).not_to receive(:warn)

      subject.process
    end

    it 'performs without delete' do
      TestWorker.get_shoryuken_options['auto_delete'] = false

      expect_any_instance_of(TestWorker).to receive(:perform).with(sqs_msg, sqs_msg.body)

      expect(sqs_queue).to_not receive(:delete_messages)

      subject.process
    end

    context 'when shoryuken_class header' do
      let(:sqs_msg) do
        double(
          Shoryuken::Message,
          queue_url: queue,
          body: 'test',
          message_attributes: {
            'shoryuken_class' => {
              string_value: TestWorker.to_s,
              data_type: 'String'
            }
          },
          message_id: SecureRandom.uuid,
          receipt_handle: SecureRandom.uuid
        )
      end

      it 'performs without delete' do
        Shoryuken.worker_registry.clear
        Shoryuken.register_worker('another-queue', TestWorker)

        expect_any_instance_of(TestWorker).to receive(:perform).with(sqs_msg, sqs_msg.body)

        expect(sqs_queue).to_not receive(:delete_messages)

        subject.process
      end
    end

    context 'when the body parser returns a value' do
      [nil, false, 'parsed'].each do |parsed|
        it "parses the body once when it is #{parsed.inspect}" do
          calls = 0
          TestWorker.get_shoryuken_options['body_parser'] = proc do
            calls += 1
            parsed
          end

          expect_any_instance_of(TestWorker).to receive(:perform).with(sqs_msg, parsed)

          subject.process

          expect(calls).to eq(1)
        end
      end
    end

    context 'when specifying a reloader' do
      before do
        Shoryuken.reloader = proc do |_|
          TestWorker.new.called
        end
      end

      after do
        Shoryuken.reloader = proc { |&block| block.call }
      end

      context 'when reloader is enabled' do
        before do
          Shoryuken.enable_reloading = true
        end

        it 'wraps execution in reloader' do
          expect_any_instance_of(TestWorker).to receive(:called)
          expect_any_instance_of(TestWorker).to_not receive(:perform)

          subject.process
        end

        after do
          Shoryuken.enable_reloading = false
        end
      end

      context 'when reloader is disabled' do
        it 'does not wrap execution in reloader' do
          expect_any_instance_of(TestWorker).to_not receive(:called)
          expect_any_instance_of(TestWorker).to receive(:perform).with(sqs_msg, sqs_msg.body)

          subject.process
        end
      end
    end
  end
end
