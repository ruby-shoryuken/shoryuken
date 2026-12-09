# frozen_string_literal: true

RSpec.describe Shoryuken::Worker do
  let(:sqs_queue) { double 'SQS Queue' }
  let(:queue)     { 'default' }

  before do
    allow(Shoryuken::Client).to receive(:queues).with(queue).and_return(sqs_queue)
  end

  describe '.shoryuken_options' do
    it 'registers a worker' do
      expect(Shoryuken.worker_registry.workers('default')).to eq([TestWorker])
    end

    it 'accepts a block as a queue' do
      $queue_prefix = 'production'

      class NewTestWorker
        include Shoryuken::Worker

        shoryuken_options queue: -> { "#{$queue_prefix}_default" }
      end

      expect(Shoryuken.worker_registry.workers('production_default')).to eq([NewTestWorker])
      expect(NewTestWorker.get_shoryuken_options['queue']).to eq 'production_default'
    end

    it 'does not change the original hash' do
      class TestWorker
        include Shoryuken::Worker

        OPT = { queue: :default }.freeze

        shoryuken_options OPT
      end

      expect(TestWorker::OPT['queue']).to eq(nil)
      expect(TestWorker.get_shoryuken_options['queue']).to eq('default')
      expect(TestWorker::OPT[:queue]).to eq(:default)
    end

    it 'accepts an array as a queue' do
      class WorkerMultipleQueues
        include Shoryuken::Worker

        shoryuken_options queue: %w[queue1 queue2 queue3]
      end

      expect(Shoryuken.worker_registry.workers('queue1')).to eq([WorkerMultipleQueues])
      expect(Shoryuken.worker_registry.workers('queue2')).to eq([WorkerMultipleQueues])
      expect(Shoryuken.worker_registry.workers('queue3')).to eq([WorkerMultipleQueues])
    end

    it 'is possible to configure the global defaults' do
      queue = SecureRandom.uuid
      Shoryuken.default_worker_options['queue'] = queue

      class GlobalDefaultsTestWorker
        include Shoryuken::Worker

        shoryuken_options auto_delete: true
      end

      expect(GlobalDefaultsTestWorker.get_shoryuken_options['queue']).to eq queue
      expect(GlobalDefaultsTestWorker.get_shoryuken_options['auto_delete']).to eq true
      expect(GlobalDefaultsTestWorker.get_shoryuken_options['batch']).to eq false
    end

    context 'when the default worker options use Symbol keys' do
      before { @original_defaults = Shoryuken.default_worker_options.dup }

      after { Shoryuken.default_worker_options = @original_defaults }

      it 'applies Symbol keys set through the writer' do
        Shoryuken.default_worker_options = { auto_delete: true }
        worker = stub_const('SymbolDefaultsSetterWorker', Class.new { include Shoryuken::Worker })

        worker.shoryuken_options(queue: 'symbol_defaults_setter_queue')

        expect(worker.get_shoryuken_options['auto_delete']).to be(true)
        expect(worker.auto_delete?).to be(true)
      end

      it 'applies a Symbol key written into the returned Hash' do
        Shoryuken.default_worker_options[:auto_delete] = true
        worker = stub_const('SymbolDefaultsWrittenWorker', Class.new { include Shoryuken::Worker })

        worker.shoryuken_options(queue: 'symbol_defaults_written_queue')

        expect(worker.get_shoryuken_options['auto_delete']).to be(true)
        expect(worker.auto_delete?).to be(true)
      end

      it 'applies Symbol keys to a worker that sets no options of its own' do
        Shoryuken.default_worker_options = { queue: 'symbol_defaults_plain_queue', auto_delete: true }
        worker = stub_const('SymbolDefaultsPlainWorker', Class.new { include Shoryuken::Worker })

        expect(worker.get_shoryuken_options['queue']).to eq('symbol_defaults_plain_queue')
        expect(worker.auto_delete?).to be(true)
      end
    end

    context 'when the default worker options change after a worker read them' do
      before { @original_defaults = Shoryuken.default_worker_options.dup }

      after { Shoryuken.default_worker_options = @original_defaults }

      it 'applies a value write to a String key for a worker without its own options' do
        worker = stub_const('LiveStringDefaultsWorker', Class.new { include Shoryuken::Worker })
        expect(worker.get_shoryuken_options['batch']).to be(false)

        Shoryuken.default_worker_options['batch'] = true

        expect(worker.get_shoryuken_options['batch']).to be(true)
      end

      it 'applies a Symbol key added to the defaults after the first read' do
        worker = stub_const('LateSymbolDefaultsWorker', Class.new { include Shoryuken::Worker })
        expect(worker.auto_delete?).to be(false)

        Shoryuken.default_worker_options[:auto_delete] = true

        expect(worker.auto_delete?).to be(true)
      end

      it 'applies a String value write when the defaults also hold a Symbol key' do
        Shoryuken.default_worker_options[:auto_visibility_timeout] = true
        worker = stub_const('MixedDefaultsWorker', Class.new { include Shoryuken::Worker })
        expect(worker.get_shoryuken_options['batch']).to be(false)

        Shoryuken.default_worker_options['batch'] = true

        expect(worker.get_shoryuken_options['batch']).to be(true)
      end

      it 'applies a Symbol value write after the first read' do
        Shoryuken.default_worker_options = { auto_delete: true }
        worker = stub_const('SymbolWriteDefaultsWorker', Class.new { include Shoryuken::Worker })
        expect(worker.auto_delete?).to be(true)

        Shoryuken.default_worker_options[:auto_delete] = false

        expect(worker.auto_delete?).to be(false)
      end

      it 'applies a write inside an Array value of the defaults' do
        Shoryuken.default_worker_options = { retry_intervals: [1, 2], auto_delete: true }
        worker = stub_const('ArrayValueDefaultsWorker', Class.new { include Shoryuken::Worker })
        expect(worker.get_shoryuken_options['retry_intervals']).to eq([1, 2])

        Shoryuken.default_worker_options[:retry_intervals] << 3

        expect(worker.get_shoryuken_options['retry_intervals']).to eq([1, 2, 3])
      end

      it 'applies the Symbol key when the defaults hold both key types for one option' do
        Shoryuken.default_worker_options = { 'auto_delete' => false }
        worker = stub_const('TwinKeyDefaultsWorker', Class.new { include Shoryuken::Worker })

        Shoryuken.default_worker_options[:auto_delete] = true

        # the shipped defaults hold String twins for the common options; the Symbol write must
        # win or `default_worker_options[:auto_delete] = true` would stay ignored
        expect(worker.auto_delete?).to be(true)

        # consequence of the same precedence, maintainer confirmation requested
        Shoryuken.default_worker_options['auto_delete'] = false
        expect(worker.auto_delete?).to be(true)
      end

      it 'applies Symbol keys when a same-size Hash replaces the defaults after the first read' do
        worker = stub_const('ReplacedDefaultsWorker', Class.new { include Shoryuken::Worker })
        expect(worker.get_shoryuken_options['batch']).to be(false)

        Shoryuken.default_worker_options = Shoryuken.default_worker_options.to_h do |key, value|
          [key.to_sym, key == 'batch' ? true : value]
        end

        expect(worker.get_shoryuken_options['batch']).to be(true)
      end
    end

    it 'accepts a symbol as a queue and converts to string' do
      class SymbolQueueTestWorker
        include Shoryuken::Worker

        shoryuken_options queue: :default
      end

      expect(SymbolQueueTestWorker.get_shoryuken_options['queue']).to eq 'default'
    end

    it 'accepts an array that contains symbols as a queue and converts to string' do
      class WorkerMultipleSymbolQueues
        include Shoryuken::Worker

        shoryuken_options queue: %i[symbol_queue1 symbol_queue2 symbol_queue3]
      end

      expect(Shoryuken.worker_registry.workers('symbol_queue1')).to eq([WorkerMultipleSymbolQueues])
      expect(Shoryuken.worker_registry.workers('symbol_queue2')).to eq([WorkerMultipleSymbolQueues])
      expect(Shoryuken.worker_registry.workers('symbol_queue3')).to eq([WorkerMultipleSymbolQueues])
    end

    it 'preserves parent class options' do
      class ParentWorker
        include Shoryuken::Worker

        shoryuken_options queue: 'myqueue', auto_delete: false
      end

      class ChildWorker < ParentWorker
        shoryuken_options auto_delete: true
      end

      expect(ParentWorker.get_shoryuken_options['queue']).to eq('myqueue')
      expect(ChildWorker.get_shoryuken_options['queue']).to eq('myqueue')
      expect(ParentWorker.get_shoryuken_options['auto_delete']).to eq(false)
      expect(ChildWorker.get_shoryuken_options['auto_delete']).to eq(true)
    end

    it 'keeps the options of a worker with a prepended module and of its subclass' do
      module PrependedWorkerExtension; end

      class PrependedParentWorker
        include Shoryuken::Worker
        prepend PrependedWorkerExtension

        shoryuken_options queue: 'prepended_queue', auto_delete: true
      end

      class PrependedChildWorker < PrependedParentWorker
        shoryuken_options queue: 'prepended_child_queue'
      end

      expect(PrependedParentWorker.get_shoryuken_options['queue']).to eq('prepended_queue')
      expect(PrependedChildWorker.get_shoryuken_options['queue']).to eq('prepended_child_queue')
      expect(PrependedChildWorker.get_shoryuken_options['auto_delete']).to eq(true)
      expect(PrependedParentWorker.new.shoryuken_options_hash['queue']).to eq('prepended_queue')
      expect(PrependedChildWorker.new.shoryuken_options_hash['queue']).to eq('prepended_child_queue')
      expect(Shoryuken.worker_registry.workers('prepended_queue')).to eq([PrependedParentWorker])
      expect(Shoryuken.worker_registry.workers('prepended_child_queue')).to eq([PrependedChildWorker])
    end

    it 'keeps options set on the singleton class of an instance to that instance' do
      worker = TestWorker.new
      other_worker = TestWorker.new

      worker.singleton_class.shoryuken_options_hash = { 'queue' => 'instance_queue' }

      expect(worker.shoryuken_options_hash['queue']).to eq('instance_queue')
      expect(other_worker.shoryuken_options_hash['queue']).to eq('default')
      expect(TestWorker.get_shoryuken_options['queue']).to eq('default')
    end

    it 'accepts every known worker option' do
      expect do
        Class.new do
          include Shoryuken::Worker

          shoryuken_options(
            queue: 'known_options', delete: false, auto_delete: true, auto_visibility_timeout: true,
            retry_intervals: [1, 5], batch: false, body_parser: :json,
            non_retryable_exceptions: [ArgumentError]
          )
        end
      end.not_to raise_error
    end

    it 'raises on an unknown option, naming the worker and the key' do
      worker = stub_const('TypoTestWorker', Class.new { include Shoryuken::Worker })

      expect { worker.shoryuken_options(queue: 'typo_queue', auto_delte: true) }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /TypoTestWorker\.auto_delte/)

      expect(Shoryuken.worker_registry.workers('typo_queue')).to be_empty
    end

    it 'raises on an unsupported body_parser, naming the worker' do
      worker = stub_const('ParserTestWorker', Class.new { include Shoryuken::Worker })

      expect { worker.shoryuken_options(queue: 'parser_queue', body_parser: :JSON) }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /ParserTestWorker\.body_parser/)

      expect(Shoryuken.worker_registry.workers('parser_queue')).to be_empty
    end

    it 'raises on an unsupported body_parser from the default worker options' do
      allow(Shoryuken).to receive(:default_worker_options)
        .and_return('queue' => 'default', 'body_parser' => 'json')
      worker = stub_const('DefaultParserTestWorker', Class.new { include Shoryuken::Worker })

      expect { worker.shoryuken_options(queue: 'default_parser_queue') }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /DefaultParserTestWorker\.body_parser/)
    end
  end

  describe '.server_middleware' do
    let(:fake_middleware_class) do
      Class.new do
        def call(*_args)
          yield
        end
      end
    end

    before { fake_middleware_class }

    context 'no middleware is defined in the worker' do
      it 'returns the list of global middlewares' do
        expect(TestWorker.server_middleware).to satisfy do |chain|
          chain.exists?(Shoryuken::Middleware::Server::Timing)
        end

        expect(TestWorker.server_middleware).to satisfy do |chain|
          chain.exists?(Shoryuken::Middleware::Server::AutoDelete)
        end
      end
    end

    context 'the worker clears the middleware chain' do
      before do
        class NewTestWorker2
          include Shoryuken::Worker

          server_middleware(&:clear)
        end
      end

      it 'returns an empty list' do
        expect(NewTestWorker2.server_middleware.entries).to be_empty
      end

      it 'does not affect the global middleware chain' do
        expect(Shoryuken.server_middleware.entries).not_to be_empty
      end
    end

    context 'the worker modifies the chain' do
      let(:new_test_worker3_class) do
        ref = fake_middleware_class

        Class.new do
          include Shoryuken::Worker

          server_middleware do |chain|
            chain.remove Shoryuken::Middleware::Server::Timing
            chain.insert_before Shoryuken::Middleware::Server::AutoDelete, ref
          end
        end
      end

      it 'returns the combined global and worker middlewares' do
        expect(new_test_worker3_class.server_middleware).not_to satisfy do |chain|
          chain.exists?(Shoryuken::Middleware::Server::Timing)
        end

        expect(new_test_worker3_class.server_middleware).to satisfy do |chain|
          chain.exists?(fake_middleware_class)
        end

        expect(new_test_worker3_class.server_middleware).to satisfy do |chain|
          chain.exists?(Shoryuken::Middleware::Server::AutoDelete)
        end
      end

      it 'does not affect the global middleware chain' do
        expect(Shoryuken.server_middleware).to satisfy do |chain|
          chain.exists?(Shoryuken::Middleware::Server::Timing)
        end

        expect(Shoryuken.server_middleware).to satisfy do |chain|
          chain.exists?(Shoryuken::Middleware::Server::AutoDelete)
        end

        expect(Shoryuken.server_middleware).not_to satisfy do |chain|
          chain.exists?(fake_middleware_class)
        end
      end
    end
  end
end
