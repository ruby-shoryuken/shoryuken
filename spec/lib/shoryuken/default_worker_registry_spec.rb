# frozen_string_literal: true

require 'shoryuken/active_job/job_wrapper'

class RegistryTestWorker
  include Shoryuken::Worker

  shoryuken_options queue: 'registry-test'

  def perform(sqs_msg, body); end
end

class RegistryUnregisteredWorker
  include Shoryuken::Worker

  def perform(sqs_msg, body); end
end

class RegistrySubclassWorker < RegistryTestWorker
end

class RegistryPlainClass
  def initialize
    raise 'RegistryPlainClass was instantiated'
  end
end

RSpec.describe Shoryuken::DefaultWorkerRegistry do
  subject do
    Shoryuken.worker_registry
  end

  before do
    subject.register_worker 'registry-test', RegistryTestWorker
  end

  describe 'a registry containing workers is cleared' do
    it 'removes all registrations' do
      queue = 'some-other-queue'

      registry = described_class.new

      worker_class = Class.new do
        include Shoryuken::Worker

        shoryuken_options queue: queue

        def perform(sqs_msg, body); end
      end

      registry.register_worker(queue, worker_class)

      expect(registry.workers(queue)).to eq([worker_class])

      registry.clear

      expect(registry.workers(queue)).to eq([])
    end

    it 'stops dispatching to the removed workers from the message attributes' do
      registry = described_class.new
      message = double(
        Shoryuken::Message,
        message_attributes: { 'shoryuken_class' => { string_value: 'RegistryTestWorker', data_type: 'String' } }
      )

      registry.register_worker('registry-test', RegistryTestWorker)
      registry.clear
      registry.register_worker('default', TestWorker)

      expect(registry.fetch_worker('default', message)).to be_instance_of(TestWorker)
    end
  end

  describe 'a queue with several workers' do
    let(:registry) { described_class.new }
    let(:first_worker_class) { Class.new { include Shoryuken::Worker } }
    let(:second_worker_class) { Class.new { include Shoryuken::Worker } }

    it 'returns every worker class, the last registered one last' do
      registry.register_worker('queue', first_worker_class)
      registry.register_worker('queue', second_worker_class)
      registry.register_worker('queue', first_worker_class)

      expect(registry.workers('queue')).to eq([second_worker_class, first_worker_class])
    end

    it 'keeps a class redefined by a code reload only once' do
      reloaded_worker_class = Class.new { include Shoryuken::Worker }
      allow(first_worker_class).to receive(:name).and_return('ReloadedWorker')
      allow(reloaded_worker_class).to receive(:name).and_return('ReloadedWorker')

      registry.register_worker('queue', first_worker_class)
      registry.register_worker('queue', second_worker_class)
      registry.register_worker('queue', reloaded_worker_class)

      expect(registry.workers('queue')).to eq([second_worker_class, reloaded_worker_class])
    end
  end

  describe 'a registry with workers is handling messages' do
    def build_message(_queue, explicit_worker = nil)
      attributes = {}

      attributes['shoryuken_class'] = { string_value: explicit_worker.to_s, data_type: 'String' } if explicit_worker

      double(
        Shoryuken::Message,
        body: 'test',
        message_attributes: attributes,
        message_id: SecureRandom.uuid
      )
    end

    context 'a batch of messages is being processed' do
      it 'returns an instance of the worker registered for that queue' do
        batch = [build_message('default', RegistryTestWorker)]
        expect(subject.fetch_worker('default', batch)).to be_instance_of(TestWorker)
      end
    end

    context 'a single message is being processed' do
      context 'a worker class name is included in the message attributes' do
        it 'returns an instance of that worker' do
          message = build_message('default', RegistryTestWorker)
          expect(subject.fetch_worker('default', message)).to be_instance_of(RegistryTestWorker)
        end
      end

      context 'the worker class is registered for another queue' do
        it 'returns an instance of that worker' do
          message = build_message('default', RegistryTestWorker)
          expect(subject.fetch_worker('another-queue', message)).to be_instance_of(RegistryTestWorker)
        end
      end

      context 'the worker class was redefined by a code reload' do
        it 'returns an instance of the reloaded class' do
          stub_const('RegistryTestWorker', Class.new { include Shoryuken::Worker })
          message = build_message('default', 'RegistryTestWorker')

          expect(subject.fetch_worker('default', message)).to be_instance_of(RegistryTestWorker)
        end
      end

      context 'the worker class is not registered for any queue' do
        it 'returns an instance of the worker registered for that queue' do
          message = build_message('default', RegistryUnregisteredWorker)
          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)
        end

        it 'logs a warning naming both classes' do
          allow(Shoryuken.logger).to receive(:warn).and_call_original
          message = build_message('default', RegistryUnregisteredWorker)

          subject.fetch_worker('default', message)

          expect(Shoryuken.logger).to have_received(:warn) do |&block|
            expect(block.call).to eq(
              'RegistryUnregisteredWorker from the shoryuken_class message attribute is not a worker registered ' \
              'for a queue, using TestWorker registered for default'
            )
          end
        end

        it 'escapes control characters from the class name in the warning' do
          allow(Shoryuken.logger).to receive(:warn).and_call_original
          message = build_message('default', "Ghost\nsecond\e")

          subject.fetch_worker('default', message)

          expect(Shoryuken.logger).to have_received(:warn) do |&block|
            expect(block.call).to eq(
              'Ghost\\nsecond\\e from the shoryuken_class message attribute is not a worker registered ' \
              'for a queue, using TestWorker registered for default'
            )
          end
        end

        it 'returns nil and logs a warning when no worker is registered for that queue' do
          allow(Shoryuken.logger).to receive(:warn).and_call_original
          message = build_message('other', RegistryUnregisteredWorker)

          expect(subject.fetch_worker('other', message)).to be_nil
          expect(Shoryuken.logger).to have_received(:warn) do |&block|
            expect(block.call).to eq(
              'RegistryUnregisteredWorker from the shoryuken_class message attribute is not a worker registered ' \
              'for a queue, and no worker is registered for other'
            )
          end
        end
      end

      context 'the worker class is a subclass that inherits the queue of a registered worker' do
        it 'returns an instance of the worker registered for that queue' do
          message = build_message('registry-test', RegistrySubclassWorker)
          expect(subject.fetch_worker('registry-test', message)).to be_instance_of(RegistryTestWorker)
        end
      end

      context 'the class is not a worker' do
        it 'returns an instance of the worker registered for that queue without instantiating the class' do
          message = build_message('default', RegistryPlainClass)
          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)
        end

        it 'returns an instance of the worker registered for that queue when the class is registered' do
          subject.register_worker('plain-queue', RegistryPlainClass)
          message = build_message('default', RegistryPlainClass)

          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)
        end
      end

      context 'the constant is not a class' do
        it 'returns an instance of the worker registered for that queue' do
          message = build_message('default', 'Shoryuken::VERSION')
          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)
        end
      end

      context 'the constant does not exist' do
        it 'returns an instance of the worker registered for that queue' do
          message = build_message('default', 'RegistryMissingWorker')
          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)
        end
      end

      context 'the worker class is the Active Job wrapper' do
        let(:message) { build_message('default', Shoryuken::ActiveJob::JobWrapper) }

        it 'returns a wrapper instance when it is registered for that queue' do
          subject.register_worker('default', Shoryuken::ActiveJob::JobWrapper)
          expect(subject.fetch_worker('default', message)).to be_instance_of(Shoryuken::ActiveJob::JobWrapper)
        end

        it 'returns a wrapper instance when no worker is registered for that queue' do
          expect(subject.fetch_worker('jobs', message)).to be_instance_of(Shoryuken::ActiveJob::JobWrapper)
        end

        it 'returns an instance of the worker registered for that queue when it is registered for another queue' do
          subject.register_worker('jobs', Shoryuken::ActiveJob::JobWrapper)
          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)
        end

        it 'logs a warning that it is not registered for that queue' do
          allow(Shoryuken.logger).to receive(:warn).and_call_original
          subject.register_worker('jobs', Shoryuken::ActiveJob::JobWrapper)

          subject.fetch_worker('default', message)

          expect(Shoryuken.logger).to have_received(:warn) do |&block|
            expect(block.call).to eq(
              'Shoryuken::ActiveJob::JobWrapper from the shoryuken_class message attribute is not registered for ' \
              'default, using TestWorker registered for default'
            )
          end
        end
      end

      context 'a worker class name is not included in the message attributes' do
        it 'returns an instance of the worker registered for that queue' do
          message = build_message('default')
          expect(subject.fetch_worker('default', message)).to be_instance_of(TestWorker)

          message = build_message('registry-test')
          expect(subject.fetch_worker('registry-test', message)).to be_instance_of(RegistryTestWorker)
        end
      end
    end
  end
end
