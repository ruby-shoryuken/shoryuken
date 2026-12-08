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

    context 'when the worker raises' do
      let(:handled) { [] }

      before do
        allow_any_instance_of(TestWorker).to receive(:perform).and_raise('failed')
        Shoryuken.exception_handlers = [->(error, _queue, _sqs_msg) { handled << error.message }]
      end

      it 'passes the error to the exception handlers and raises it' do
        expect { subject.process }.to raise_error('failed')
        expect(handled).to eq(['failed'])
      end

      it 'raises the error without the exception handlers when a killed fiber executor cancels the job' do
        allow(Shoryuken::Helpers::FiberExecutor).to receive(:killed?).and_return(true)

        expect { subject.process }.to raise_error('failed')
        expect(handled).to be_empty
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
        Shoryuken.worker_registry.clear # unregister TestWorker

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
