# frozen_string_literal: true

require 'active_job'

RSpec.describe Shoryuken::EnvironmentLoader do
  subject { described_class.new({}) }

  describe '#load' do
    before do
      Shoryuken.groups.clear
      # See issue: https://stackoverflow.com/a/63699568 for stubbing AWS errors
      allow(Shoryuken::Client)
        .to receive(:queues)
        .with('stubbed_queue')
        .and_raise(Aws::SQS::Errors::NonExistentQueue.new(nil, nil))
      allow(subject).to receive(:load_rails)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_workers)
      allow(subject).to receive(:patch_deprecated_workers)
      Shoryuken.options[:groups] = [['custom', { queues: ['stubbed_queue'] }]]
    end

    context 'when SQS reports a missing queue as QueueDoesNotExist' do
      before do
        allow(Shoryuken::Client)
          .to receive(:queues)
          .with('stubbed_queue')
          .and_raise(Aws::SQS::Errors::QueueDoesNotExist.new(nil, nil))
      end

      it 'raises QueueNotFoundError naming the queue' do
        expect { subject.load }.to raise_error(Shoryuken::Errors::QueueNotFoundError, /stubbed_queue do not exist/)
      end
    end

    context 'when Shoryuken::Queue reports a missing queue as QueueNotFoundError' do
      before do
        allow(Shoryuken::Client)
          .to receive(:queues)
          .with('stubbed_queue')
          .and_raise(Shoryuken::Errors::QueueNotFoundError, 'The specified queue stubbed_queue does not exist.')
      end

      it 'raises QueueNotFoundError naming the queue with the create hint' do
        expect { subject.load }.to raise_error(
          Shoryuken::Errors::QueueNotFoundError,
          /stubbed_queue do not exist.\nTry 'shoryuken sqs create QUEUE-NAME'/
        )
      end
    end

    context "when given queues don't exist" do
      specify do
        expect { subject.load }.to raise_error(
          Shoryuken::Errors::QueueNotFoundError,
          <<~MSG
            The specified queue(s) stubbed_queue do not exist.
            Try 'shoryuken sqs create QUEUE-NAME' for creating a queue with default settings.
            It's also possible that you don't have permission to access the specified queues.
          MSG
        )
      end
    end

    it 'validates the options before it parses the queues' do
      Shoryuken.options[:concurrency] = 0

      expect(subject).not_to receive(:parse_queues)
      expect { subject.load }.to raise_error(Shoryuken::Errors::InvalidConfigurationError, /concurrency/)
    end

    context 'when the polling strategy name is unknown' do
      before do
        Shoryuken.options[:polling_strategy] = 'NoSuchStrategy'
        Shoryuken.options[:queues] = ['stubbed_queue']
      end

      after { Shoryuken.options[:polling_strategy] = nil }

      it 'raises after it requires the workers' do
        expect { subject.load }.to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /polling_strategy/)
        expect(subject).to have_received(:require_workers)
      end
    end

    context 'when a group added with add_group in a required file names an unknown polling strategy' do
      before do
        allow(subject).to receive(:require_workers) do
          Shoryuken.add_group('ruby_group', 1, polling_strategy: 'NoSuchStrategy')
        end
      end

      it 'raises naming the group' do
        expect { subject.load }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /groups\.ruby_group\.polling_strategy/)
      end
    end

    context 'when the default group added with add_group in a required file inherits an unknown global polling strategy' do
      before do
        Shoryuken.options[:polling_strategy] = 'NoSuchStrategy'
        allow(subject).to receive(:require_workers) do
          Shoryuken.add_group('default')
          Shoryuken.add_queue('queue1', 1, 'default')
        end
      end

      it 'raises with the global key path' do
        expect { subject.load }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /polling_strategy\W+needs to be/)
      end
    end
  end

  describe '#check' do
    let(:contract) { instance_double(Shoryuken::Contracts::Options, validate!: nil) }

    before do
      Shoryuken.groups.clear
      Shoryuken.options[:groups] = nil
      allow(Shoryuken::Contracts::Options).to receive(:new).and_return(contract)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(Shoryuken).to receive(:active_job?).and_return(false)
      allow(Shoryuken.worker_registry).to receive(:queues).and_return(%w[queue1])
    end

    context 'when every queue has a worker' do
      before { Shoryuken.options[:queues] = ['queue1', ['queue1', 2]] }

      it 'returns no problems' do
        expect(subject.check).to eq([])
      end
    end

    context 'when an option has an invalid value' do
      before do
        Shoryuken.options[:queues] = %w[queue1]
        allow(contract).to receive(:validate!).and_raise(Shoryuken::Errors::InvalidConfigurationError, 'concurrency')
      end

      it 'raises before loading the workers' do
        expect { subject.check }.to raise_error(Shoryuken::Errors::InvalidConfigurationError)
        expect(subject).not_to have_received(:require_workers)
      end
    end

    context 'when a group names an unknown polling strategy' do
      before do
        Shoryuken.options[:queues] = %w[queue1]
        Shoryuken.options[:groups] = { custom: { polling_strategy: 'NoSuchStrategy', queues: %w[queue1] } }
      end

      it 'raises after loading the workers' do
        expect { subject.check }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /groups\.custom\.polling_strategy/)
        expect(subject).to have_received(:require_workers)
      end
    end

    context 'when a group added with add_group in a required file names an unknown polling strategy' do
      before do
        allow(subject).to receive(:require_workers) do
          Shoryuken.add_group('custom', 1, polling_strategy: 'NoSuchStrategy')
          Shoryuken.add_queue('queue1', 1, 'custom')
        end
      end

      it 'raises naming the group' do
        expect { subject.check }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /groups\.custom\.polling_strategy/)
      end
    end

    context 'when a group added with add_group in a required file names a defined strategy' do
      before do
        allow(subject).to receive(:require_workers) do
          Shoryuken.add_group('custom', 1, polling_strategy: 'Shoryuken::Polling::StrictPriority')
          Shoryuken.add_queue('queue1', 1, 'custom')
        end
      end

      it 'returns no problems' do
        expect(subject.check).to eq([])
      end
    end

    context 'when the default group added with add_group in a required file inherits an unknown global polling strategy' do
      before do
        Shoryuken.options[:polling_strategy] = 'NoSuchStrategy'
        allow(subject).to receive(:require_workers) do
          Shoryuken.add_group('default')
          Shoryuken.add_queue('queue1', 1, 'default')
        end
      end

      it 'raises with the global key path' do
        expect { subject.check }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /polling_strategy\W+needs to be/)
      end
    end

    context 'when the default group added with add_group has its own strategy and the global one is unknown' do
      before do
        Shoryuken.options[:polling_strategy] = 'NoSuchStrategy'
        allow(subject).to receive(:require_workers) do
          Shoryuken.add_group('default', 1, polling_strategy: 'Shoryuken::Polling::StrictPriority')
          Shoryuken.add_queue('queue1', 1, 'default')
        end
      end

      it 'returns no problems' do
        expect(subject.check).to eq([])
      end
    end

    context 'when a queue has no worker' do
      before { Shoryuken.options[:queues] = %w[queue1 queue2] }

      it 'reports the queue' do
        expect(subject.check).to eq(['No worker supplied for queue2'])
      end

      it 'does not also log it as a warning' do
        expect(Shoryuken.logger).not_to receive(:warn)

        subject.check
      end
    end

    context 'when a queue without a worker is listed more than once' do
      before { Shoryuken.options[:queues] = ['queue1', 'queue2', ['queue2', 2]] }

      it 'reports the queue once' do
        expect(subject.check).to eq(['No worker supplied for queue2'])
      end
    end

    context 'when a queue has no worker but ActiveJob is in use' do
      before do
        Shoryuken.options[:queues] = %w[queue1 queue2]
        allow(Shoryuken).to receive(:active_job?).and_return(true)
      end

      it 'returns no problems' do
        expect(subject.check).to eq([])
      end
    end

    context 'when no queues are configured' do
      before do
        Shoryuken.options[:queues] = []
        allow(subject).to receive(:validate_queues).and_call_original
      end

      it 'reports it' do
        expect(subject.check).to eq(['No queues supplied'])
      end

      it 'does not also log it as a warning' do
        expect(Shoryuken.logger).not_to receive(:warn)

        subject.check
      end
    end

    context 'when a queue does not exist' do
      before do
        Shoryuken.options[:queues] = %w[queue1]
        allow(subject).to receive(:validate_queues).and_call_original
        allow(Shoryuken::Client)
          .to receive(:queues)
          .with('queue1')
          .and_raise(Aws::SQS::Errors::NonExistentQueue.new(nil, nil))
      end

      it 'raises QueueNotFoundError' do
        expect { subject.check }.to raise_error(Shoryuken::Errors::QueueNotFoundError)
      end
    end

    context 'when the options ask to daemonize without a logfile' do
      before do
        Shoryuken.options[:queues] = %w[queue1]
        Shoryuken.options[:daemon] = true
      end

      it 'raises before loading the workers' do
        expect { subject.check }
          .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /You should set a logfile/)
        expect(subject).not_to have_received(:require_workers)
      end
    end

    context 'when the options ask to daemonize with a logfile' do
      before do
        Shoryuken.options[:queues] = %w[queue1]
        Shoryuken.options[:daemon] = true
        Shoryuken.options[:logfile] = '/dev/null'
      end

      it 'returns no problems' do
        expect(subject.check).to eq([])
      end
    end
  end

  describe '#validate_daemon_options' do
    it 'raises when the options ask to daemonize without a logfile' do
      Shoryuken.options[:daemon] = true

      expect { subject.validate_daemon_options }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /You should set a logfile/)
    end

    it 'accepts a daemon with a logfile' do
      Shoryuken.options[:daemon] = true
      Shoryuken.options[:logfile] = '/dev/null'

      expect { subject.validate_daemon_options }.not_to raise_error
    end

    it 'raises when an option has an invalid value' do
      Shoryuken.options[:daemon] = true
      Shoryuken.options[:logfile] = '/dev/null'
      Shoryuken.options[:concurrency] = 0

      expect { subject.validate_daemon_options }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /concurrency/)
    end

    it 'makes a later load validate the option values only once' do
      Shoryuken.options[:daemon] = true
      Shoryuken.options[:logfile] = '/dev/null'
      Shoryuken.options[:concurency] = 1
      allow(subject).to receive(:load_queues_and_workers)
      allow(subject).to receive(:validate_queues)
      allow(subject).to receive(:validate_workers)

      warnings = []
      allow(Shoryuken.logger).to receive(:warn) { |&block| warnings << block.call }

      subject.validate_daemon_options
      subject.load

      expect(warnings.count("Unknown option 'concurency' is ignored; check it for a typo")).to eq(1)
    end
  end

  describe 'worker perform checks' do
    let(:contract) { instance_double(Shoryuken::Contracts::Options, validate!: nil) }
    let(:problems) { subject.check }

    before do
      Shoryuken.groups.clear
      Shoryuken.options[:groups] = nil
      Shoryuken.options[:queues] = %w[queue1]
      allow(Shoryuken::Contracts::Options).to receive(:new).and_return(contract)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(Shoryuken).to receive(:active_job?).and_return(false)
      allow(Shoryuken.worker_registry).to receive(:queues).and_return(%w[queue1])
      allow(Shoryuken.worker_registry).to receive(:workers).with('queue1').and_return([worker_class])
    end

    {
      '(sqs_msg, body)' => proc { |_sqs_msg, _body| },
      '(sqs_msg, body = nil)' => proc { |_sqs_msg, _body = nil| },
      '(*args)' => proc { |*_args| },
      '(sqs_msg, body, extra = nil)' => proc { |_sqs_msg, _body, _extra = nil| },
      '(sqs_msg, body, option: nil)' => proc { |_sqs_msg, _body, option: nil| }
    }.each do |signature, body|
      context "when perform takes #{signature}" do
        let(:worker_class) do
          Class.new do
            include Shoryuken::Worker

            define_method(:perform, &body)
          end
        end

        it 'reports no problem' do
          expect(problems).to eq([])
        end
      end
    end

    {
      '(name)' => [proc { |name| }, 'name'],
      '(sqs_msg, body, extra)' => [proc { |sqs_msg, body, extra| }, 'sqs_msg, body, extra'],
      '(sqs_msg, body, key:)' => [proc { |sqs_msg, body, key:| }, 'sqs_msg, body, key:']
    }.each do |signature, (body, formatted)|
      context "when perform takes #{signature}" do
        let(:worker_class) do
          Class.new do
            include Shoryuken::Worker

            define_method(:perform, &body)
          end
        end

        it 'reports the signature it takes' do
          expect(problems).to eq(
            ["#{worker_class.inspect}#perform must accept (sqs_msg, body); it takes (#{formatted})"]
          )
        end
      end
    end

    context 'when perform takes every kind of parameter' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body = nil, *rest, key:, option: nil, **opts, &block); end
        end
      end

      it 'formats each kind' do
        expect(problems).to eq(
          [
            "#{worker_class.inspect}#perform must accept (sqs_msg, body); it takes " \
            '(sqs_msg, body = ..., *rest, key:, option: ..., **opts, &block)'
          ]
        )
      end
    end

    shared_examples 'it formats the parameters as written' do |formatted|
      it "reports it takes (#{formatted})" do
        expect(problems).to eq(
          ["#{worker_class.inspect}#perform must accept (sqs_msg, body); it takes (#{formatted})"]
        )
      end
    end

    context 'when perform takes (sqs_msg, body, *, key:)' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body, *, key:); end
        end
      end

      it_behaves_like 'it formats the parameters as written', 'sqs_msg, body, *, key:'
    end

    context 'when perform takes (sqs_msg, body, extra, **)' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body, extra, **); end
        end
      end

      it_behaves_like 'it formats the parameters as written', 'sqs_msg, body, extra, **'
    end

    context 'when perform takes (sqs_msg, body, extra, &)' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body, extra, &); end
        end
      end

      it_behaves_like 'it formats the parameters as written', 'sqs_msg, body, extra, &'
    end

    context 'when perform takes (sqs_msg, body, extra, ...)' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body, extra, ...); end
        end
      end

      it_behaves_like 'it formats the parameters as written', 'sqs_msg, body, extra, ...'
    end

    context 'when perform takes (sqs_msg, **nil)' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, **nil); end
        end
      end

      it_behaves_like 'it formats the parameters as written', 'sqs_msg, **nil'
    end

    context 'when perform is protected' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          protected

          def perform(_sqs_msg, _body); end
        end
      end

      it 'reports it missing' do
        expect(problems).to eq(["#{worker_class.inspect} must define perform(sqs_msg, body)"])
      end
    end

    context 'when the worker has no perform' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def preform(_sqs_msg, _body); end
        end
      end

      it 'reports it missing' do
        expect(problems).to eq(["#{worker_class.inspect} must define perform(sqs_msg, body)"])
      end
    end

    context 'when perform is private' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          private

          def perform(_sqs_msg, _body); end
        end
      end

      it 'reports it missing' do
        expect(problems).to eq(["#{worker_class.inspect} must define perform(sqs_msg, body)"])
      end
    end

    context 'when a batch worker has the wrong perform' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          shoryuken_options queue: 'batch_perform_check', batch: true

          def perform(_sqs_msgs); end
        end
      end

      it 'names the batch signature' do
        expect(problems).to eq(
          ["#{worker_class.inspect}#perform must accept (sqs_msgs, bodies); it takes (_sqs_msgs)"]
        )
      end
    end

    context 'when the worker is the ActiveJob wrapper' do
      let(:worker_class) { Shoryuken::ActiveJob::JobWrapper }

      it 'reports no problem' do
        expect(problems).to eq([])
      end
    end

    context 'when the worker is registered for several configured queues' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_name); end
        end
      end

      before do
        Shoryuken.options[:queues] = %w[queue1 queue2]
        allow(Shoryuken.worker_registry).to receive(:queues).and_return(%w[queue1 queue2])
        allow(Shoryuken.worker_registry).to receive(:workers).with('queue2').and_return([worker_class])
      end

      it 'reports it once' do
        expect(problems.size).to eq(1)
      end
    end

    context 'when a queue has a wrong worker registered before a valid one' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_name); end
        end
      end
      let(:valid_worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_sqs_msg, _body); end
        end
      end
      let(:registry) { Shoryuken::DefaultWorkerRegistry.new }

      before do
        registry.register_worker('queue1', worker_class)
        registry.register_worker('queue1', valid_worker_class)
        allow(Shoryuken).to receive(:worker_registry).and_return(registry)
      end

      it 'reports the wrong one' do
        expect(problems).to eq(
          ["#{worker_class.inspect}#perform must accept (sqs_msg, body); it takes (_name)"]
        )
      end
    end

    context 'when a queue has an abstract base worker and its subclass' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker
        end
      end
      let(:subclass) do
        Class.new(worker_class) do
          def perform(_sqs_msg, _body); end
        end
      end
      let(:registry) { Shoryuken::DefaultWorkerRegistry.new }

      before do
        registry.register_worker('queue1', worker_class)
        registry.register_worker('queue1', subclass)
        allow(Shoryuken).to receive(:worker_registry).and_return(registry)
      end

      it 'reports no problem' do
        expect(problems).to eq([])
      end

      context 'when the base worker is the fallback worker' do
        before { registry.register_worker('queue1', worker_class) }

        it 'reports it missing' do
          expect(problems).to eq(["#{worker_class.inspect} must define perform(sqs_msg, body)"])
        end
      end
    end

    context 'when a queue has an abstract base worker whose subclass uses another queue' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker
        end
      end
      let(:subclass) do
        Class.new(worker_class) do
          def perform(_sqs_msg, _body); end
        end
      end
      let(:valid_worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_sqs_msg, _body); end
        end
      end
      let(:registry) { Shoryuken::DefaultWorkerRegistry.new }

      before do
        Shoryuken.options[:queues] = %w[queue1 queue2]
        registry.register_worker('queue1', worker_class)
        registry.register_worker('queue2', subclass)
        registry.register_worker('queue1', valid_worker_class)
        allow(Shoryuken).to receive(:worker_registry).and_return(registry)
      end

      it 'reports no problem' do
        expect(problems).to eq([])
      end
    end

    context 'when a queue has a worker without perform and without a subclass before a valid one' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def preform(_sqs_msg, _body); end
        end
      end
      let(:valid_worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_sqs_msg, _body); end
        end
      end
      let(:registry) { Shoryuken::DefaultWorkerRegistry.new }

      before do
        registry.register_worker('queue1', worker_class)
        registry.register_worker('queue1', valid_worker_class)
        allow(Shoryuken).to receive(:worker_registry).and_return(registry)
      end

      it 'reports it missing' do
        expect(problems).to eq(["#{worker_class.inspect} must define perform(sqs_msg, body)"])
      end
    end

    context 'when a queue has a base worker with a wrong perform and its subclass' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_name); end
        end
      end
      let(:subclass) do
        Class.new(worker_class) do
          def perform(_sqs_msg, _body); end
        end
      end
      let(:registry) { Shoryuken::DefaultWorkerRegistry.new }

      before do
        registry.register_worker('queue1', worker_class)
        registry.register_worker('queue1', subclass)
        allow(Shoryuken).to receive(:worker_registry).and_return(registry)
      end

      it 'reports the base worker' do
        expect(problems).to eq(
          ["#{worker_class.inspect}#perform must accept (sqs_msg, body); it takes (_name)"]
        )
      end
    end

    context 'when loading for start' do
      let(:worker_class) do
        Class.new do
          include Shoryuken::Worker

          def perform(_name); end
        end
      end

      before do
        allow(subject).to receive(:validate_workers).and_call_original
      end

      it 'logs the problem as a warning and does not raise' do
        expect(Shoryuken.logger).to receive(:warn) do |&block|
          expect(block.call).to eq(
            "#{worker_class.inspect}#perform must accept (sqs_msg, body); it takes (_name)"
          )
        end

        subject.load
      end
    end
  end

  describe 'default worker option key checks' do
    let(:contract) { instance_double(Shoryuken::Contracts::Options, validate!: nil) }
    let(:worker_class) do
      Class.new do
        include Shoryuken::Worker

        def perform(_sqs_msg, _body); end
      end
    end

    before do
      Shoryuken.groups.clear
      Shoryuken.options[:groups] = nil
      Shoryuken.options[:queues] = %w[queue1]
      allow(Shoryuken::Contracts::Options).to receive(:new).and_return(contract)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(Shoryuken).to receive(:active_job?).and_return(false)
      allow(Shoryuken.worker_registry).to receive(:queues).and_return(%w[queue1])
      allow(Shoryuken.worker_registry).to receive(:workers).with('queue1').and_return([worker_class])
    end

    context 'when a Symbol key is set with default_worker_options=' do
      before { Shoryuken.default_worker_options = { 'queue' => 'default', auto_delete: true } }

      it 'fails check naming the key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          "Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key"
        )
      end
    end

    context 'when a Symbol key is written into the defaults' do
      before { Shoryuken.default_worker_options[:auto_delete] = true }

      it 'fails check naming the key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          "Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key"
        )
      end
    end

    context 'when the defaults hold two non-String keys' do
      before { Shoryuken.default_worker_options = { auto_delete: true, 1 => 'x' } }

      it 'fails check with one line per key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          "Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key\n" \
          'Shoryuken.default_worker_options.1 is not a known worker option'
        )
      end
    end

    context 'when a mistyped Symbol key is set' do
      before { Shoryuken.default_worker_options = { auto_delte: true } }

      it 'fails check with the unknown-key message instead of naming an unknown String key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          'Shoryuken.default_worker_options.auto_delte is not a known worker option'
        )
      end
    end

    context 'when an unknown String key is set with default_worker_options=' do
      before { Shoryuken.default_worker_options = { 'queue' => 'default', 'auto_delte' => true } }

      it 'fails check naming the key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          'Shoryuken.default_worker_options.auto_delte is not a known worker option'
        )
      end
    end

    context 'when an unknown String key is written into the defaults' do
      before { Shoryuken.default_worker_options['auto_delte'] = true }

      it 'fails check naming the key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          'Shoryuken.default_worker_options.auto_delte is not a known worker option'
        )
      end
    end

    context 'when the defaults hold a non-String and an unknown String key' do
      before { Shoryuken.default_worker_options = { auto_delete: true, 'auto_delte' => true } }

      it 'fails check with one line per key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          "Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key\n" \
          'Shoryuken.default_worker_options.auto_delte is not a known worker option'
        )
      end
    end

    context 'when the defaults hold two unknown String keys' do
      before { Shoryuken.default_worker_options = { 'auto_delte' => true, 'bady' => 1 } }

      it 'fails check with one line per key' do
        expect { subject.check }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          "Shoryuken.default_worker_options.auto_delte is not a known worker option\n" \
          'Shoryuken.default_worker_options.bady is not a known worker option'
        )
      end
    end

    context 'when the defaults hold only String keys' do
      before { Shoryuken.default_worker_options = { 'queue' => 'default', 'auto_delete' => true } }

      it 'passes check' do
        expect(subject.check).to eq([])
      end
    end

    context 'when the defaults are the shipped ones' do
      it 'passes check' do
        expect(subject.check).to eq([])
      end
    end

    context 'when the defaults hold known keys the shipped ones do not have' do
      before { Shoryuken.default_worker_options = { 'body_parser' => :json, 'non_retryable_exceptions' => [] } }

      it 'passes check' do
        expect(subject.check).to eq([])
      end
    end

    context 'when a Symbol key is set and the environment loads' do
      before { Shoryuken.default_worker_options[:auto_delete] = true }

      it 'fails the load naming the key and logs no warning' do
        expect(Shoryuken.logger).not_to receive(:warn)

        expect { subject.load }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          "Shoryuken.default_worker_options takes String keys only: use 'auto_delete' instead of the Symbol key"
        )
      end
    end

    context 'when an unknown String key is set and the environment loads' do
      before { Shoryuken.default_worker_options['auto_delte'] = true }

      it 'fails the load naming the key and logs no warning' do
        expect(Shoryuken.logger).not_to receive(:warn)

        expect { subject.load }.to raise_error(
          Shoryuken::Errors::InvalidConfigurationError,
          'Shoryuken.default_worker_options.auto_delte is not a known worker option'
        )
      end
    end

    context 'when the environment loads with String keys' do
      before { Shoryuken.default_worker_options = { 'queue' => 'default', 'auto_delete' => true } }

      it 'does not raise' do
        expect { subject.load }.not_to raise_error
      end
    end
  end

  describe 'database pool check' do
    subject { described_class.new(rails: true) }

    let(:connection_pool) { instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool', size: 5) }
    let(:warnings) { [] }

    before do
      Shoryuken.groups.clear
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(subject).to receive(:validate_workers)
      stub_const('ActiveRecord::Base', Class.new)
      allow(ActiveRecord::Base).to receive(:connection_pool).and_return(connection_pool)
      Shoryuken.options[:concurrency] = 3
      Shoryuken.options[:queues] = ['queue1']
      Shoryuken.options[:groups] = [['other', { queues: ['queue2'], concurrency: 4 }]]
      allow(Shoryuken.logger).to receive(:warn) { |&message| warnings << message.call }
    end

    it 'warns when the total concurrency of all groups is larger than the pool' do
      subject.load

      expect(warnings).to include(
        'Total concurrency 7 is larger than the ActiveRecord connection pool size 5, so jobs that use the ' \
          'database can fail with ActiveRecord::ConnectionTimeoutError. Set max_connections (pool before Rails 8.1) ' \
          'in config/database.yml to at least 7, for example through RAILS_MAX_THREADS, or lower the concurrency'
      )
    end

    it 'logs the same warning from check without returning it as a problem' do
      allow(Shoryuken.worker_registry).to receive(:queues).and_return(%w[queue1 queue2])

      expect(subject.check).to eq([])

      expect(warnings).to include(
        'Total concurrency 7 is larger than the ActiveRecord connection pool size 5, so jobs that use the ' \
          'database can fail with ActiveRecord::ConnectionTimeoutError. Set max_connections (pool before Rails 8.1) ' \
          'in config/database.yml to at least 7, for example through RAILS_MAX_THREADS, or lower the concurrency'
      )
    end

    context 'when the pool is as large as the total concurrency' do
      let(:connection_pool) { instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool', size: 7) }

      it 'does not warn' do
        subject.load

        expect(warnings.grep(/connection pool/)).to be_empty
      end
    end

    context 'when Rails is not loaded' do
      subject { described_class.new({}) }

      it 'does not check the pool' do
        expect(ActiveRecord::Base).not_to receive(:connection_pool)

        subject.load
      end

      it 'does not check the pool from check' do
        expect(ActiveRecord::Base).not_to receive(:connection_pool)

        subject.check
      end
    end

    context 'when ActiveRecord is not loaded' do
      before { hide_const('ActiveRecord') }

      it 'does not warn' do
        subject.load

        expect(warnings.grep(/connection pool/)).to be_empty
      end
    end

    context 'when the pool cannot be read' do
      before do
        allow(ActiveRecord::Base).to receive(:connection_pool).and_raise(
          RuntimeError, "Cannot load database configuration:\nNo such file - [\"config/database.yml\"]"
        )
      end

      it 'logs why at debug level and does not warn or raise' do
        debug_messages = []
        allow(Shoryuken.logger).to receive(:debug) { |&message| debug_messages << message.call }

        subject.load

        expect(warnings.grep(/connection pool/)).to be_empty
        expect(debug_messages).to include(
          'Skipped the ActiveRecord connection pool check: RuntimeError: Cannot load database configuration: ' \
          'No such file - ["config/database.yml"]'
        )
      end
    end
  end

  describe '#parse_queues loads default queues' do
    before do
      allow(subject).to receive(:initialize_rails)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(subject).to receive(:validate_workers)
      allow(subject).to receive(:patch_deprecated_workers)
    end

    specify do
      Shoryuken.options[:queues] = ['queue1', ['queue2', 2]]
      subject.load

      expect(Shoryuken.groups['default'][:queues]).to eq(%w[queue1 queue2 queue2])
    end
  end

  describe '#parse_queues includes delay per groups' do
    before do
      allow(subject).to receive(:initialize_rails)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(subject).to receive(:validate_workers)
      allow(subject).to receive(:patch_deprecated_workers)
    end

    specify do
      Shoryuken.options[:queues] = %w[queue1 queue2] # default queues
      Shoryuken.options[:groups] = [['custom', { queues: ['queue3'], delay: 25 }]]
      subject.load

      expect(Shoryuken.groups['default'][:queues]).to eq(%w[queue1 queue2])
      expect(Shoryuken.groups['default'][:delay]).to eq(Shoryuken.options[:delay])
      expect(Shoryuken.groups['custom'][:queues]).to eq(%w[queue3])
      expect(Shoryuken.groups['custom'][:delay]).to eq(25)
    end
  end

  describe '#parse_queues merges a default group written under groups:' do
    before do
      allow(subject).to receive(:initialize_rails)
      allow(subject).to receive(:prefix_active_job_queue_names)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(subject).to receive(:validate_workers)
      allow(subject).to receive(:patch_deprecated_workers)
    end

    specify 'a groups: default: is keyed default and inherits the global polling strategy' do
      Shoryuken.options[:polling_strategy] = 'StrictPriority'
      Shoryuken.options[:groups] = { default: { queues: ['queue1'] } }
      subject.load

      expect(Shoryuken.groups.keys).to eq(['default'])
      expect(Shoryuken.groups['default'][:queues]).to eq(%w[queue1])
      expect(Shoryuken.polling_strategy('default')).to eq Shoryuken::Polling::StrictPriority
    end

    specify 'queues: and groups: default: become one group with the settings written on the group' do
      Shoryuken.options[:concurrency] = 10
      Shoryuken.options[:queues] = ['queue1']
      Shoryuken.options[:groups] = {
        default: { concurrency: 5, polling_strategy: 'StrictPriority', queues: ['queue2'] }
      }
      subject.load

      expect(Shoryuken.groups.keys).to eq(['default'])
      expect(Shoryuken.groups['default'][:concurrency]).to eq(5)
      expect(Shoryuken.groups['default'][:queues]).to eq(%w[queue1 queue2])
      expect(Shoryuken.polling_strategy('default')).to eq Shoryuken::Polling::StrictPriority
    end

    specify 'an invalid global polling strategy fails check when the default group comes from groups:' do
      Shoryuken.options[:polling_strategy] = 'NoSuchStrategy'
      Shoryuken.options[:groups] = { default: { queues: ['queue1'] } }

      expect { subject.check }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /polling_strategy needs to be/)
    end

    specify 'an invalid global polling strategy passes check when the default group has its own strategy' do
      Shoryuken.options[:polling_strategy] = 'NoSuchStrategy'
      Shoryuken.options[:queues] = ['queue1']
      Shoryuken.options[:groups] = { default: { polling_strategy: 'StrictPriority', queues: ['queue2'] } }

      expect { subject.check }.not_to raise_error
    end

    specify 'a default group added before the queues: option keeps its concurrency' do
      Shoryuken.add_group('default', 5)
      Shoryuken.options[:concurrency] = 10
      Shoryuken.options[:queues] = ['queue1']
      subject.load

      expect(Shoryuken.groups['default'][:concurrency]).to eq(5)
      expect(Shoryuken.groups['default'][:queues]).to eq(%w[queue1])
    end
  end

  describe '#prefix_active_job_queue_names' do
    before do
      allow(subject).to receive(:initialize_rails)
      allow(subject).to receive(:require_workers)
      allow(subject).to receive(:validate_queues)
      allow(subject).to receive(:validate_workers)
      allow(subject).to receive(:patch_deprecated_workers)

      ActiveJob::Base.queue_name_prefix    = 'test'
      ActiveJob::Base.queue_name_delimiter = '_'

      allow(Shoryuken).to receive(:active_job?).and_return(true)

      Shoryuken.active_job_queue_name_prefixing = true
    end

    after do
      ActiveJob::Base.queue_name_prefix    = nil
      ActiveJob::Base.queue_name_delimiter = '_'
    end

    specify do
      Shoryuken.options[:queues] = ['queue1', ['queue2', 2]]

      Shoryuken.options[:groups] = {
        'group1' => { queues: %w[group1_queue1 group1_queue2] }
      }

      subject.load

      expect(Shoryuken.groups['default'][:queues]).to eq(%w[test_queue1 test_queue2 test_queue2])
      expect(Shoryuken.groups['group1'][:queues]).to eq(%w[test_group1_queue1 test_group1_queue2])
    end

    it 'does not prefix url-based queues' do
      Shoryuken.options[:queues] = ['https://example.com/test_queue1']
      Shoryuken.options[:groups] = { 'group1' => { queues: ['https://example.com/test_group1_queue1'] } }

      subject.load

      expect(Shoryuken.groups['default'][:queues]).to(eq(['https://example.com/test_queue1']))
      expect(Shoryuken.groups['group1'][:queues]).to(eq(['https://example.com/test_group1_queue1']))
    end

    it 'does not prefix http url-based queues' do
      Shoryuken.options[:queues] = ['http://localhost:9324/000000000000/test_queue1']
      Shoryuken.options[:groups] = { 'group1' => { queues: ['http://localhost:9324/000000000000/test_group1_queue1'] } }

      subject.load

      expect(Shoryuken.groups['default'][:queues]).to(eq(['http://localhost:9324/000000000000/test_queue1']))
      expect(Shoryuken.groups['group1'][:queues]).to(eq(['http://localhost:9324/000000000000/test_group1_queue1']))
    end

    it 'does not prefix url-based queues with an upper-case scheme' do
      Shoryuken.options[:queues] = ['HTTP://localhost:9324/000000000000/test_queue1']

      subject.load

      expect(Shoryuken.groups['default'][:queues]).to(eq(['HTTP://localhost:9324/000000000000/test_queue1']))
    end

    it 'does not prefix arn-based queues' do
      Shoryuken.options[:queues] = ['arn:aws:sqs:fake-region-1:1234:test_queue1']
      Shoryuken.options[:groups] = { 'group1' => { queues: ['arn:aws:sqs:fake-region-1:1234:test_group1_queue1'] } }

      subject.load

      expect(Shoryuken.groups['default'][:queues]).to(eq(['arn:aws:sqs:fake-region-1:1234:test_queue1']))
      expect(Shoryuken.groups['group1'][:queues]).to(eq(['arn:aws:sqs:fake-region-1:1234:test_group1_queue1']))
    end
  end

  describe '#setup_options' do
    let(:cli_queues) { { 'queue1' => 10, 'queue2' => 20 } }
    let(:config_queues) { [['queue1', 8], ['queue2', 4]] }

    context 'when given queues through config and CLI' do
      specify do
        allow_any_instance_of(Shoryuken::EnvironmentLoader)
          .to receive(:config_file_options).and_return({ queues: config_queues })
        Shoryuken::EnvironmentLoader.setup_options(queues: cli_queues)
        expect(Shoryuken.options[:queues]).to eq(cli_queues)
      end
    end

    context 'when given queues through config only' do
      specify do
        allow_any_instance_of(Shoryuken::EnvironmentLoader)
          .to receive(:config_file_options).and_return({ queues: config_queues })
        Shoryuken::EnvironmentLoader.setup_options({})
        expect(Shoryuken.options[:queues]).to eq(config_queues)
      end
    end

    context 'when given queues through CLI only' do
      specify do
        Shoryuken::EnvironmentLoader.setup_options(queues: cli_queues)
        expect(Shoryuken.options[:queues]).to eq(cli_queues)
      end
    end

    context 'when given a logfile' do
      let(:logfile) { Tempfile.new(['shoryuken', '.log']) }

      before do
        @default_logger = Shoryuken.logger
      end

      after do
        Shoryuken.logger = @default_logger
        logfile.close!
      end

      it 'points the logger at the logfile when the logger was read before' do
        # A Rails initializer that logs reads the logger before the logfile is opened
        Shoryuken.logger
        Shoryuken::EnvironmentLoader.setup_options(logfile: logfile.path)
        Shoryuken.logger.info('to the logfile')
        expect(File.read(logfile.path)).to include('to the logfile')
      end

      it 'points the logger at the logfile when a logger was set before' do
        Shoryuken.logger = Logger.new(StringIO.new)
        Shoryuken::EnvironmentLoader.setup_options(logfile: logfile.path)
        Shoryuken.logger.info('to the logfile')
        expect(File.read(logfile.path)).to include('to the logfile')
      end
    end
  end

  describe '.read_config_file' do
    let(:file) { Tempfile.new(['shoryuken', '.yml']) }

    after { file.close! }

    it 'returns the options with symbolized keys, after ERB' do
      file.write("aws:\n  region: <%= 'eu-west-1' %>\n")
      file.flush

      expect(described_class.read_config_file(file.path)).to eq(aws: { region: 'eu-west-1' })
    end

    it 'returns an empty hash for an empty file' do
      expect(described_class.read_config_file(file.path)).to eq({})
    end

    it 'raises when the file does not exist' do
      expect { described_class.read_config_file('missing.yml') }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /missing.yml does not exist/)
    end
  end
end
