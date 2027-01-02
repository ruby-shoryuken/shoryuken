# frozen_string_literal: true

RSpec.describe Shoryuken::Options do
  subject { Shoryuken.shoryuken_options }

  describe '.on_stop' do
    specify do
      on_stop = proc {}
      Shoryuken.on_stop(&on_stop)

      expect(Shoryuken.stop_callback).to eq(on_stop)
    end
  end

  describe '.on_start' do
    specify do
      on_start = proc {}
      Shoryuken.on_start(&on_start)

      expect(Shoryuken.start_callback).to eq(on_start)
    end
  end

  describe '.configure' do
    let(:middleware) { Class.new }

    after do
      Shoryuken.configure { |config| config.client_middleware { |chain| chain.remove(middleware) } }
    end

    [true, false].each do |server|
      context "when server? is #{server}" do
        before { allow(Shoryuken.shoryuken_options).to receive(:server?).and_return(server) }

        it 'yields the options, so client middleware added in the block is in the chain' do
          Shoryuken.configure do |config|
            expect(config).to eq(Shoryuken.shoryuken_options)

            config.client_middleware { |chain| chain.add(middleware) }
          end

          expect(Shoryuken.client_middleware.exists?(middleware)).to be(true)
        end
      end
    end
  end

  describe '#on' do
    let(:options) { described_class.new }

    it 'does not leak handlers or queues into the defaults' do
      options.on(:startup) {}
      options.options[:queues] << 'default'

      expect(described_class.new.options[:lifecycle_events]).to all(satisfy { |_event, handlers| handlers.empty? })
      expect(described_class.new.options[:queues]).to be_empty
      expect(described_class::DEFAULTS[:lifecycle_events][:startup]).to be_empty
    end
  end

  describe '#options' do
    it 'defaults the shutdown timeout to 25 seconds' do
      expect(described_class.new.options[:timeout]).to eq(25)
    end
  end

  describe '.add_group adds queues and optional delay' do
    before do
      Shoryuken.groups.clear
      Shoryuken.add_group('group1', 25)
      Shoryuken.add_group('group2', 25)
      Shoryuken.add_group('group3', 25, delay: 5)
    end

    specify do
      subject.add_queue('queue1', 1, 'group1')
      subject.add_queue('queue2', 2, 'group2')
      subject.add_queue('queue3', 1, 'group3')

      expect(subject.groups['group1'][:queues]).to eq(%w[queue1])
      expect(subject.groups['group2'][:queues]).to eq(%w[queue2 queue2])
      expect(subject.groups['group3'][:queues]).to eq(%w[queue3])
      expect(subject.groups['group3'][:delay]).to eq(5)
    end

    it 'returns the group configuration' do
      expect(subject.add_group('group4', 5, delay: 7)).to eq(
        concurrency: 5, delay: 7, polling_strategy: nil, queues: []
      )
      expect(subject.add_group('group4', 9)).to be(subject.groups['group4'])
    end
  end

  describe '.add_group merges a group that already exists' do
    it 'overrides the stored values with the ones it passes' do
      subject.add_group('group1', 5, delay: 6)
      subject.add_group('group1', 9, delay: 8)

      expect(subject.groups['group1'][:concurrency]).to eq(9)
      expect(subject.groups['group1'][:delay]).to eq(8)
    end

    it 'keeps the stored values for the arguments it does not pass' do
      subject.add_group('group1', 5, delay: 6)
      subject.add_group('group1', 9)

      expect(subject.groups['group1'][:concurrency]).to eq(9)
      expect(subject.groups['group1'][:delay]).to eq(6)
    end

    it 'keeps the stored polling_strategy when it passes none' do
      subject.add_group('default', 5, polling_strategy: 'StrictPriority')
      subject.add_group('default')

      expect(subject.groups['default'][:polling_strategy]).to eq('StrictPriority')
    end

    it 'stores the Symbol :default under the String default, as one group' do
      subject.add_group(:default, 5)

      expect(subject.groups.keys).to eq(['default'])
      expect(subject.groups['default'][:concurrency]).to eq(5)
    end

    it 'adds queues of the Symbol :default group to the String one' do
      subject.add_group('default', 5)
      subject.add_queue('queue1', 2, :default)

      expect(subject.groups['default'][:queues]).to eq(%w[queue1 queue1])
      expect(subject.queue_group('queue1')).to eq('default')
    end

    it 'overrides the values of an existing default group with the ones it passes' do
      subject.add_group('default', 25, delay: 6)
      subject.add_group(:default, 5, polling_strategy: 'StrictPriority')

      expect(subject.groups['default'][:concurrency]).to eq(5)
      expect(subject.groups['default'][:delay]).to eq(6)
      expect(subject.groups['default'][:polling_strategy]).to eq('StrictPriority')
    end
  end

  describe '#queue_group' do
    before do
      subject.add_group('group1', 5)
      subject.add_group('group2', 5)
    end

    it 'returns the group of a queue and nil for a queue in no group' do
      subject.add_queue('queue1', 1, 'group1')

      expect(subject.queue_group('queue1')).to eq('group1')
      expect(subject.queue_group('other')).to be_nil
    end

    it 'rebuilds the index when a queue joins a group after it was built' do
      expect(subject.queue_group('queue1')).to be_nil

      subject.add_queue('queue1', 1, 'group1')

      expect(subject.queue_group('queue1')).to eq('group1')
    end

    it 'returns nil after the groups were cleared' do
      subject.add_queue('queue1', 1, 'group1')
      expect(subject.queue_group('queue1')).to eq('group1')

      Shoryuken.groups.clear

      expect(subject.queue_group('queue1')).to be_nil
    end

    it 'returns the first group holding the queue' do
      subject.add_queue('queue1', 1, 'group2')
      subject.add_queue('queue1', 1, 'group1')

      expect(subject.queue_group('queue1')).to eq('group1')
    end
  end

  describe '.add_group with polling_strategy' do
    before do
      Shoryuken.groups.clear
    end

    it 'stores the polling_strategy in the group configuration' do
      Shoryuken.add_group('group1', 25, polling_strategy: Shoryuken::Polling::StrictPriority)

      expect(Shoryuken.groups['group1'][:polling_strategy]).to eq(Shoryuken::Polling::StrictPriority)
    end

    it 'defaults polling_strategy to nil when not provided' do
      Shoryuken.add_group('group1', 25)

      expect(Shoryuken.groups['group1'][:polling_strategy]).to be_nil
    end

    it 'accepts a string polling_strategy' do
      Shoryuken.add_group('group1', 25, polling_strategy: 'StrictPriority')

      expect(Shoryuken.groups['group1'][:polling_strategy]).to eq('StrictPriority')
    end

    it 'raises InvalidPollingStrategyError for invalid polling_strategy type' do
      expect {
        Shoryuken.add_group('group1', 25, polling_strategy: 123)
      }.to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
    end
  end

  describe '.resolve_polling_strategy' do
    it 'resolves nil, the built-in names, a constant name and a Class' do
      expect(Shoryuken.resolve_polling_strategy(nil)).to eq(Shoryuken::Polling::WeightedRoundRobin)
      expect(Shoryuken.resolve_polling_strategy('StrictPriority')).to eq(Shoryuken::Polling::StrictPriority)
      expect(Shoryuken.resolve_polling_strategy('Shoryuken::Polling::StrictPriority'))
        .to eq(Shoryuken::Polling::StrictPriority)
      expect(Shoryuken.resolve_polling_strategy(Shoryuken::Polling::StrictPriority))
        .to eq(Shoryuken::Polling::StrictPriority)
    end

    it 'raises InvalidPollingStrategyError for a name that resolves to no constant' do
      expect { Shoryuken.resolve_polling_strategy('NoSuchStrategy') }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /NoSuchStrategy/)
    end

    it 'raises InvalidPollingStrategyError for a name or class that is not a polling strategy' do
      expect { Shoryuken.resolve_polling_strategy('Kernel') }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /Kernel is not a valid polling_strategy/)
      expect { Shoryuken.resolve_polling_strategy(Kernel) }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /Kernel is not a valid polling_strategy/)
      expect { Shoryuken.resolve_polling_strategy(String) }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /String is not a valid polling_strategy/)
      expect { Shoryuken.resolve_polling_strategy(Shoryuken::Polling::BaseStrategy) }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError, /BaseStrategy/)

      strategy_module = Module.new do
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      expect { Shoryuken.resolve_polling_strategy(strategy_module) }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
    end

    it 'raises InvalidPollingStrategyError for a class missing one of the interface methods' do
      no_next_queue = Class.new do
        def initialize(*); end

        def messages_found(_queue, _messages_found); end
      end
      no_messages_found = Class.new do
        def initialize(*); end

        def next_queue; end
      end

      expect { Shoryuken.resolve_polling_strategy(no_next_queue) }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
      expect { Shoryuken.resolve_polling_strategy(no_messages_found) }
        .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
    end

    it 'accepts a class that implements the strategy interface without inheriting BaseStrategy' do
      duck_strategy = Class.new do
        def initialize(_queues, _delay = nil); end

        def next_queue; end

        def messages_found(_queue, _messages_found); end
      end
      stub_const('DuckPollingStrategy', duck_strategy)

      expect(Shoryuken.resolve_polling_strategy(duck_strategy)).to eq(duck_strategy)
      expect(Shoryuken.resolve_polling_strategy('DuckPollingStrategy')).to eq(duck_strategy)
    end

    it 'accepts a class only when the launcher can build it with new(queues, delay)' do
      two_args = Class.new do
        def initialize(_queues, _delay); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      splat_after_two = Class.new do
        def initialize(_queues, _delay, *rest); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end

      expect(Shoryuken.resolve_polling_strategy(two_args)).to eq(two_args)
      expect(Shoryuken.resolve_polling_strategy(splat_after_two)).to eq(splat_after_two)
    end

    it 'rejects a class the launcher cannot build with new(queues, delay)' do
      one_arg = Class.new do
        def initialize(_queues); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      one_optional = Class.new do
        def initialize(_queues = nil); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      three_args = Class.new do
        def initialize(_queues, _delay, _extra); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      splat_after_three = Class.new do
        def initialize(_queues, _delay, _extra, *rest); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end

      [one_arg, one_optional, three_args, splat_after_three].each do |klass|
        expect { Shoryuken.resolve_polling_strategy(klass) }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
      end
    end

    it 'rejects a class whose initialize keywords the launcher cannot pass' do
      keyword_default = Class.new do
        def initialize(_queues, _opts: {}); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      keyword_rest = Class.new do
        def initialize(_queues, **_kwargs); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      keywords_only = Class.new do
        def initialize(_queues: nil, _delay: nil); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end
      keyword_required = Class.new do
        def initialize(_queues, _delay, _mode:); end
        def next_queue; end
        def messages_found(_queue, _messages_found); end
      end

      [keyword_default, keyword_rest, keywords_only, keyword_required].each do |klass|
        expect { Shoryuken.resolve_polling_strategy(klass) }
          .to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
      end
    end

    it 'accepts a class that forwards unknown methods to a strategy' do
      delegator = Class.new(SimpleDelegator) do
        def initialize(queues, delay)
          super(Shoryuken::Polling::WeightedRoundRobin.new(queues, delay))
        end
      end
      proxy = Class.new do
        def initialize(queues, _delay)
          @inner = Shoryuken::Polling::StrictPriority.new(queues)
        end

        def method_missing(name, *args, &block)
          @inner.public_send(name, *args, &block)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private) || super
        end
      end

      expect(Shoryuken.resolve_polling_strategy(delegator)).to eq(delegator)
      expect(Shoryuken.resolve_polling_strategy(proxy)).to eq(proxy)
      expect(delegator.new(['q'], 1.0).next_queue.name).to eq('q')
    end

    it 'accepts a class that builds its instances with its own new' do
      factory = Class.new do
        class << self
          def new(queues, delay)
            Shoryuken::Polling::WeightedRoundRobin.new(queues, delay)
          end
        end

        def next_queue; end

        def messages_found(_queue, _messages_found); end
      end

      expect(Shoryuken.resolve_polling_strategy(factory)).to eq(factory)
      expect(factory.new(['q'], 1.0).next_queue.name).to eq('q')
    end
  end

  describe '.delay works for each group' do
    specify do
      Shoryuken.add_group('group1', 25)
      Shoryuken.add_group('group2', 25, delay: 5)
      subject.add_queue('queue1', 1, 'group1')
      subject.add_queue('queue2', 2, 'group2')

      expect(subject.delay('group1')).to eq(Shoryuken.options[:delay])
      expect(subject.delay('group2')).to eq(5.0)
    end

    specify 'the Symbol :default group is stored and read as default' do
      subject.add_group(:default, 25, delay: 3)

      expect(subject.delay('default')).to eq(3.0)
    end

    specify 'delay answers under the Symbol name too' do
      subject.add_group(:default, 25, delay: 4)

      expect(subject.delay(:default)).to eq(4.0)
    end
  end

  describe '.ungrouped_queues' do
    before do
      Shoryuken.groups.clear
      Shoryuken.add_group('group1', 25)
      Shoryuken.add_group('group2', 25)
    end

    specify do
      subject.add_queue('queue1', 1, 'group1')
      subject.add_queue('queue2', 2, 'group2')

      expect(subject.ungrouped_queues).to eq(%w[queue1 queue2 queue2])
    end
  end

  describe '#aws_options' do
    let(:options) { described_class.new }
    let(:dir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(dir) }

    def write_config(content)
      FileUtils.mkdir_p(File.join(dir, 'config'))
      File.write(File.join(dir, 'config', 'shoryuken.yml'), content)
    end

    it 'reads the aws section of config/shoryuken.yml in the current directory' do
      write_config("aws:\n  region: <%= 'eu-west-1' %>\nconcurrency: 3\n")

      expect(Dir.chdir(dir) { options.aws_options }).to eq(region: 'eu-west-1')
      expect(options.options[:concurrency]).to eq(25)
    end

    it 'reads config/shoryuken.yml under the Rails root' do
      write_config("aws:\n  region: eu-west-1\n")
      stub_const('Rails', double(root: Pathname.new(dir)))

      expect(options.aws_options).to eq(region: 'eu-west-1')
    end

    it 'falls back to the current directory when Rails has no root yet' do
      write_config("aws:\n  region: eu-west-1\n")
      stub_const('Rails', double(root: nil))

      expect(Dir.chdir(dir) { options.aws_options }).to eq(region: 'eu-west-1')
    end

    it 'falls back to the current directory when Rails does not respond to root' do
      write_config("aws:\n  region: eu-west-1\n")
      stub_const('Rails', Module.new)

      expect(Dir.chdir(dir) { options.aws_options }).to eq(region: 'eu-west-1')
    end

    it 'warns and returns an empty hash when the file cannot be read' do
      allow(options.logger).to receive(:warn)

      write_config("aws:\n  region: <%= Rails.env %>\n")
      expect(Dir.chdir(dir) { options.aws_options }).to eq({})

      write_config("aws: [\n")
      expect(Dir.chdir(dir) { options.aws_options }).to eq({})

      write_config("aws: us-east-1\n")
      expect(Dir.chdir(dir) { options.aws_options }).to eq({})

      write_config("aws:\n  region: <%= 1 + %>\n")
      expect(Dir.chdir(dir) { options.aws_options }).to eq({})

      expect(options.logger).to have_received(:warn).with(/Could not read .*NameError/).once
      expect(options.logger).to have_received(:warn).with(/Could not read .*: SyntaxError/).once
      expect(options.logger).to have_received(:warn).with(/Could not read .*Psych::SyntaxError/).once
      expect(options.logger).to have_received(:warn).with(/aws section of .* is not a mapping/).once
    end

    it 'returns an empty hash without the file or without an aws section' do
      expect(Dir.chdir(dir) { options.aws_options }).to eq({})

      write_config("concurrency: 3\n")

      expect(Dir.chdir(dir) { options.aws_options }).to eq({})
    end

    it 'prefers options[:aws] when it is set' do
      write_config("aws:\n  region: eu-west-1\n")
      options.options[:aws] = { region: 'us-east-1' }

      expect(Dir.chdir(dir) { options.aws_options }).to eq(region: 'us-east-1')
    end

    it 'ignores config/shoryuken.yml once another config file was loaded' do
      write_config("aws:\n  region: eu-west-1\n")
      options.options[:config_file] = 'other.yml'

      expect(Dir.chdir(dir) { options.aws_options }).to eq({})
    end

    it 'builds the default sqs_client from them' do
      write_config("aws:\n  region: eu-west-1\n  stub_responses: true\n")

      expect(Dir.chdir(dir) { options.sqs_client.config.region }).to eq('eu-west-1')
    end
  end

  describe '.sqs_client_receive_message_opts' do
    before do
      Shoryuken.sqs_client_receive_message_opts
    end

    specify do
      Shoryuken.sqs_client_receive_message_opts = { test: 1 }
      expect(Shoryuken.sqs_client_receive_message_opts).to eq('default' => { test: 1 })

      Shoryuken.sqs_client_receive_message_opts['group1'] = { test: 2 }

      expect(Shoryuken.sqs_client_receive_message_opts).to eq(
        'default' => { test: 1 },
        'group1' => { test: 2 }
      )
    end
  end

  describe '.receive_message_opts_for' do
    before do
      Shoryuken.sqs_client_receive_message_opts['group1'] = { wait_time_seconds: 20 }
      Shoryuken.sqs_client_receive_message_opts['queue1'] = { visibility_timeout: 10 }
    end

    it 'returns the options of the queue over those of its group' do
      expect(Shoryuken.receive_message_opts_for('queue1', 'group1')).to eq(visibility_timeout: 10)
    end

    it 'returns the options of the group when the queue has none' do
      expect(Shoryuken.receive_message_opts_for('queue2', 'group1')).to eq(wait_time_seconds: 20)
    end

    it 'returns an empty Hash when neither has options' do
      expect(Shoryuken.receive_message_opts_for('queue2', nil)).to eq({})
    end

    it 'returns a copy, so a change does not leak into the stored options' do
      Shoryuken.receive_message_opts_for('queue1', 'group1')[:max_number_of_messages] = 1

      expect(Shoryuken.sqs_client_receive_message_opts['queue1']).to eq(visibility_timeout: 10)
    end
  end

  describe 'a Symbol :default receive options entry' do
    it 'is stored under the default key, over the entry the global setter wrote' do
      Shoryuken.sqs_client_receive_message_opts = { wait_time_seconds: 1 }

      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }

      expect(Shoryuken.sqs_client_receive_message_opts).to eq('default' => { wait_time_seconds: 2 })
    end

    it 'makes the entry apply to the default group through the plain lookup' do
      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }

      expect(Shoryuken.receive_message_opts_for('queue1', 'default')).to eq(wait_time_seconds: 2)
    end

    it 'prefers the queue entry over the default entry' do
      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }
      Shoryuken.sqs_client_receive_message_opts['queue1'] = { visibility_timeout: 5 }

      expect(Shoryuken.receive_message_opts_for('queue1', 'default')).to eq(visibility_timeout: 5)
    end

    it 'does not apply the default entry to another group' do
      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }

      expect(Shoryuken.receive_message_opts_for('queue1', 'group1')).to eq({})
    end

    it 'is stored under the default key by store too' do
      Shoryuken.sqs_client_receive_message_opts.store(:default, { wait_time_seconds: 2 })

      expect(Shoryuken.sqs_client_receive_message_opts).to eq('default' => { wait_time_seconds: 2 })
    end

    it 'is stored under the default key by merge! too, keeping the other entries' do
      Shoryuken.sqs_client_receive_message_opts['queue1'] = { visibility_timeout: 1 }

      Shoryuken.sqs_client_receive_message_opts.merge!(
        'queue1' => { visibility_timeout: 5 }, default: { wait_time_seconds: 2 }
      )

      expect(Shoryuken.sqs_client_receive_message_opts).to eq(
        'queue1' => { visibility_timeout: 5 }, 'default' => { wait_time_seconds: 2 }
      )
    end

    %i[merge! update].each do |method_name|
      it "is stored under the default key by #{method_name} with several hashes, the last one winning" do
        Shoryuken.sqs_client_receive_message_opts.public_send(
          method_name,
          { default: { wait_time_seconds: 1 }, 'queue1' => { visibility_timeout: 5 } },
          { default: { wait_time_seconds: 2 } }
        )

        expect(Shoryuken.sqs_client_receive_message_opts).to eq(
          'queue1' => { visibility_timeout: 5 }, 'default' => { wait_time_seconds: 2 }
        )
      end

      it "is combined with the stored default entry by the block of #{method_name}" do
        Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 1 }

        Shoryuken.sqs_client_receive_message_opts.public_send(
          method_name,
          { default: { max_number_of_messages: 3 } }
        ) { |_key, old, new| old.merge(new) }

        expect(Shoryuken.sqs_client_receive_message_opts).to eq(
          'default' => { wait_time_seconds: 1, max_number_of_messages: 3 }
        )
      end

      it "is kept by #{method_name} without arguments" do
        Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 1 }

        expect(Shoryuken.sqs_client_receive_message_opts.public_send(method_name)).to eq(
          'default' => { wait_time_seconds: 1 }
        )
      end
    end

    it 'is stored under the default key by update too' do
      Shoryuken.sqs_client_receive_message_opts.update(default: { wait_time_seconds: 2 })

      expect(Shoryuken.sqs_client_receive_message_opts).to eq('default' => { wait_time_seconds: 2 })
    end

    it 'is stored under the default key by replace too, dropping the other entries' do
      Shoryuken.sqs_client_receive_message_opts['queue1'] = { visibility_timeout: 1 }

      Shoryuken.sqs_client_receive_message_opts.replace(default: { wait_time_seconds: 2 })

      expect(Shoryuken.sqs_client_receive_message_opts).to eq('default' => { wait_time_seconds: 2 })
      expect(Shoryuken.sqs_client_receive_message_opts[:default]).to eq(wait_time_seconds: 2)
    end

    it 'loses to a later String default entry in the same replace' do
      Shoryuken.sqs_client_receive_message_opts.replace(
        default: { wait_time_seconds: 2 }, 'default' => { wait_time_seconds: 1 }
      )

      expect(Shoryuken.sqs_client_receive_message_opts).to eq('default' => { wait_time_seconds: 1 })
    end

    it 'answers the default entry when read under the Symbol key' do
      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }

      expect(Shoryuken.sqs_client_receive_message_opts[:default]).to eq(wait_time_seconds: 2)
    end

    it 'answers the Symbol key on a hash that never saw replace' do
      opts = Shoryuken::ReceiveMessageOpts.new
      opts[:default] = { wait_time_seconds: 2 }

      expect(opts[:default]).to eq(wait_time_seconds: 2)
    end

    it 'answers the entry the global setter wrote when read under the Symbol key' do
      Shoryuken.sqs_client_receive_message_opts = { wait_time_seconds: 1 }

      expect(Shoryuken.sqs_client_receive_message_opts[:default]).to eq(wait_time_seconds: 1)
    end

    it 'supports building the entry with the default operator and writing into it' do
      Shoryuken.sqs_client_receive_message_opts[:default] ||= {}
      Shoryuken.sqs_client_receive_message_opts[:default][:wait_time_seconds] = 7

      expect(Shoryuken.receive_message_opts_for('queue1', 'default')).to eq(wait_time_seconds: 7)
    end

    it 'supports merging into the entry read back under the Symbol key' do
      Shoryuken.sqs_client_receive_message_opts[:default] = {}
      Shoryuken.sqs_client_receive_message_opts[:default].merge!(wait_time_seconds: 7)

      expect(Shoryuken.receive_message_opts_for('queue1', 'default')).to eq(wait_time_seconds: 7)
    end

    it 'still answers no options for a name that has none' do
      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }

      expect(Shoryuken.sqs_client_receive_message_opts['queue1']).to be_nil
    end

    it 'loses to a global setter called after it, the last write winning' do
      Shoryuken.sqs_client_receive_message_opts[:default] = { wait_time_seconds: 2 }

      Shoryuken.sqs_client_receive_message_opts = { wait_time_seconds: 1 }

      expect(Shoryuken.receive_message_opts_for('queue1', 'default')).to eq(wait_time_seconds: 1)
    end
  end

  describe '.register_worker' do
    it 'registers a worker' do
      subject.worker_registry.clear
      subject.register_worker('default', TestWorker)
      expect(subject.worker_registry.workers('default')).to eq([TestWorker])
    end

    it 'registers a batchable worker' do
      subject.worker_registry.clear
      TestWorker.get_shoryuken_options['batch'] = true
      subject.register_worker('default', TestWorker)
      expect(subject.worker_registry.workers('default')).to eq([TestWorker])
    end

    it 'allows multiple workers' do
      subject.worker_registry.clear
      subject.register_worker('default', TestWorker)
      expect(subject.worker_registry.workers('default')).to eq([TestWorker])

      test2_worker = stub_const(
        'Test2Worker',
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body); end
        end
      )
      test2_worker.shoryuken_options queue: 'default'

      expect(subject.worker_registry.workers('default')).to eq([TestWorker, test2_worker])
    end

    it 'raises an exception when mixing batchable with non batchable' do
      subject.worker_registry.clear
      TestWorker.get_shoryuken_options['batch'] = true
      subject.register_worker('default', TestWorker)

      batchable_worker = stub_const(
        'BatchableWorker',
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msg, body); end
        end
      )

      expect { batchable_worker.shoryuken_options queue: 'default', batch: true }.to raise_error(
        'Could not register BatchableWorker for default, because TestWorker is already registered for this queue, ' \
        "and Shoryuken doesn't support a batchable worker for a queue with multiple workers"
      )
    end

    it 'registers a batchable worker again for the same queue' do
      subject.worker_registry.clear
      TestWorker.get_shoryuken_options['batch'] = true
      subject.register_worker('default', TestWorker)
      subject.register_worker('default', TestWorker)

      expect(subject.worker_registry.workers('default')).to eq([TestWorker])
    end

    it 'registers a reloaded batchable worker with the same name again for the same queue' do
      subject.worker_registry.clear
      TestWorker.get_shoryuken_options['batch'] = true
      subject.register_worker('default', TestWorker)

      reloaded_worker = stub_const(
        'TestWorker',
        Class.new do
          include Shoryuken::Worker

          def perform(sqs_msgs, bodies); end
        end
      )
      reloaded_worker.shoryuken_options queue: 'default', batch: true

      expect(subject.worker_registry.workers('default')).to eq([reloaded_worker])
    end

    it 'raises when an anonymous worker is registered on a queue with an anonymous batchable worker' do
      subject.worker_registry.clear
      Class.new do
        include Shoryuken::Worker

        shoryuken_options queue: 'default', batch: true
      end

      expect {
        subject.register_worker('default', Class.new { include Shoryuken::Worker })
      }.to raise_error(Shoryuken::Errors::InvalidWorkerRegistrationError)
    end
  end

  describe '.polling_strategy' do
    context 'when not set' do
      specify do
        expect(Shoryuken.polling_strategy('default')).to eq Shoryuken::Polling::WeightedRoundRobin
        expect(Shoryuken.polling_strategy('group1')).to eq Shoryuken::Polling::WeightedRoundRobin
      end
    end

    context 'when set to StrictPriority string' do
      before do
        Shoryuken.options[:polling_strategy] = 'StrictPriority'

        Shoryuken.options[:groups] = {
          'group1' => {
            polling_strategy: 'StrictPriority'
          }
        }
      end

      specify do
        expect(Shoryuken.polling_strategy('default')).to eq Shoryuken::Polling::StrictPriority
        expect(Shoryuken.polling_strategy('group1')).to eq Shoryuken::Polling::StrictPriority
      end
    end

    context 'when set to WeightedRoundRobin string' do
      before do
        Shoryuken.options[:polling_strategy] = 'WeightedRoundRobin'

        Shoryuken.options[:groups] = {
          'group1' => {
            polling_strategy: 'WeightedRoundRobin'
          }
        }
      end

      specify do
        expect(Shoryuken.polling_strategy('default')).to eq Shoryuken::Polling::WeightedRoundRobin
        expect(Shoryuken.polling_strategy('group1')).to eq Shoryuken::Polling::WeightedRoundRobin
      end
    end

    context 'when set to non-existent string' do
      before do
        Shoryuken.options[:polling_strategy] = 'NonExistent1'

        Shoryuken.options[:groups] = {
          'group1' => {
            polling_strategy: 'NonExistent2'
          }
        }
      end

      specify do
        expect { Shoryuken.polling_strategy('default') }.to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
        expect { Shoryuken.polling_strategy('group1') }.to raise_error(Shoryuken::Errors::InvalidPollingStrategyError)
      end
    end

    context 'when set to a class' do
      before do
        constructible = Class.new(Shoryuken::Polling::BaseStrategy) do
          def initialize(*)
            super()
          end
        end

        stub_const('Foo', Class.new(constructible))
        stub_const('Bar', Class.new(constructible))

        Shoryuken.options[:polling_strategy] = Foo

        Shoryuken.options[:groups] = {
          'group1' => {
            polling_strategy: Bar
          }
        }
      end

      specify do
        expect(Shoryuken.polling_strategy('default')).to eq Foo
        expect(Shoryuken.polling_strategy('group1')).to eq Bar
      end
    end

    context 'when set via add_group' do
      before do
        constructible = Class.new(Shoryuken::Polling::BaseStrategy) do
          def initialize(*)
            super()
          end
        end

        stub_const('Baz', constructible)

        Shoryuken.groups.clear
        Shoryuken.add_group('custom_group', 25, polling_strategy: Baz)
      end

      specify do
        expect(Shoryuken.polling_strategy('custom_group')).to eq Baz
      end
    end

    context 'when the default group was added as the Symbol :default' do
      before do
        Shoryuken.groups.clear
        Shoryuken.options[:polling_strategy] = 'StrictPriority'
        Shoryuken.add_group(:default, 25)
      end

      specify 'the group inherits the global strategy' do
        expect(Shoryuken.polling_strategy('default')).to eq Shoryuken::Polling::StrictPriority
      end

      specify 'the group answers under the Symbol name too' do
        expect(Shoryuken.polling_strategy(:default)).to eq Shoryuken::Polling::StrictPriority
      end
    end
  end

  describe '#enable_reloading?' do
    let(:options) { described_class.new }

    it 'returns false by default' do
      expect(options.enable_reloading?).to be(false)
    end

    it 'returns true when the writer sets the option' do
      options.enable_reloading = true

      expect(options.enable_reloading?).to be(true)
    end
  end

  describe '#thread_priority' do
    let(:options) { described_class.new }

    it 'returns -1 by default' do
      expect(options.thread_priority).to eq(-1)
    end

    it 'returns the value the writer set' do
      options.thread_priority = 2

      expect(options.thread_priority).to eq(2)
    end

    it 'returns a value written to the options after a read' do
      options.thread_priority

      options.options[:thread_priority] = 0

      expect(options.thread_priority).to eq(0)
    end

    it 'fails the contract for a value that is not an Integer' do
      options.thread_priority = 'high'

      expect { Shoryuken::Contracts::Options.new.validate!(options.options) }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, 'thread_priority needs to be an Integer')
    end

    it 'fails the contract for nil' do
      options.thread_priority = nil

      expect { Shoryuken::Contracts::Options.new.validate!(options.options) }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, 'thread_priority needs to be an Integer')
    end
  end
end
