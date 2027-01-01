# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Shoryuken::Logging do
  describe Shoryuken::Logging::Base do
    let(:formatter) { described_class.new }

    describe '#tid' do
      it 'returns a string representing the thread ID' do
        expect(formatter.tid).to be_a(String)
      end

      it 'returns the same value for the same thread' do
        tid1 = formatter.tid
        tid2 = formatter.tid
        expect(tid1).to eq(tid2)
      end

      it 'caches the thread ID in thread-local storage' do
        tid = formatter.tid
        expect(Thread.current['shoryuken_tid']).to eq(tid)
      end
    end

    describe '#context' do
      after do
        Shoryuken::Logging.context_storage[:shoryuken_context] = nil
      end

      it 'returns empty string when no context is set' do
        Shoryuken::Logging.context_storage[:shoryuken_context] = nil
        expect(formatter.context).to eq('')
      end

      it 'returns formatted context when context is set' do
        Shoryuken::Logging.context_storage[:shoryuken_context] = 'test_context'
        expect(formatter.context).to eq(' test_context')
      end
    end
  end

  describe Shoryuken::Logging::Pretty do
    let(:formatter) { described_class.new }
    let(:time) { Time.new(2023, 8, 15, 10, 30, 45, '+00:00') }

    describe '#call' do
      after do
        Shoryuken::Logging.context_storage[:shoryuken_context] = nil
      end

      it 'formats log messages with timestamp' do
        allow(formatter).to receive(:tid).and_return('abc123')
        Shoryuken::Logging.context_storage[:shoryuken_context] = nil

        result = formatter.call('INFO', time, 'program', 'test message')
        expect(result).to eq("2023-08-15T10:30:45Z #{Process.pid} TID-abc123 INFO: test message\n")
      end

      it 'includes context when present' do
        allow(formatter).to receive(:tid).and_return('abc123')
        Shoryuken::Logging.context_storage[:shoryuken_context] = 'worker-1'

        result = formatter.call('ERROR', time, 'program', 'error message')
        expect(result).to eq("2023-08-15T10:30:45Z #{Process.pid} TID-abc123 worker-1 ERROR: error message\n")
      end
    end
  end

  describe Shoryuken::Logging::WithoutTimestamp do
    let(:formatter) { described_class.new }

    describe '#call' do
      after do
        Shoryuken::Logging.context_storage[:shoryuken_context] = nil
      end

      it 'formats log messages without timestamp' do
        allow(formatter).to receive(:tid).and_return('xyz789')
        Shoryuken::Logging.context_storage[:shoryuken_context] = nil

        result = formatter.call('DEBUG', Time.now, 'program', 'debug message')
        expect(result).to eq("pid=#{Process.pid} tid=xyz789 DEBUG: debug message\n")
      end

      it 'includes context when present' do
        allow(formatter).to receive(:tid).and_return('xyz789')
        Shoryuken::Logging.context_storage[:shoryuken_context] = 'queue-processor'

        result = formatter.call('WARN', Time.now, 'program', 'warning message')
        expect(result).to eq("pid=#{Process.pid} tid=xyz789 queue-processor WARN: warning message\n")
      end
    end
  end

  describe '.with_context' do
    after do
      described_class.context_storage[:shoryuken_context] = nil
    end

    it 'sets context for the duration of the block' do
      described_class.with_context('test_context') do
        expect(described_class.current_context).to eq('test_context')
      end
    end

    it 'clears context after the block completes' do
      described_class.with_context('test_context') do
        # context is set
      end
      expect(described_class.current_context).to be_nil
    end

    it 'clears context even when an exception is raised' do
      expect do
        described_class.with_context('test_context') do
          raise StandardError, 'test error'
        end
      end.to raise_error(StandardError, 'test error')

      expect(described_class.current_context).to be_nil
    end

    it 'returns the value of the block' do
      result = described_class.with_context('test_context') do
        'block_result'
      end
      expect(result).to eq('block_result')
    end

    it 'preserves outer context in nested calls' do
      described_class.with_context('outer') do
        expect(described_class.current_context).to eq('outer')

        described_class.with_context('inner') do
          expect(described_class.current_context).to eq('inner')
        end

        expect(described_class.current_context).to eq('outer')
      end
      expect(described_class.current_context).to be_nil
    end

    it 'restores outer context even when inner block raises' do
      described_class.with_context('outer') do
        expect do
          described_class.with_context('inner') do
            raise StandardError, 'inner error'
          end
        end.to raise_error(StandardError, 'inner error')

        expect(described_class.current_context).to eq('outer')
      end
    end
  end

  describe '.current_context' do
    after do
      described_class.context_storage[:shoryuken_context] = nil
    end

    it 'returns nil when no context is set' do
      expect(described_class.current_context).to be_nil
    end

    it 'returns the current context value' do
      described_class.context_storage[:shoryuken_context] = 'test_value'
      expect(described_class.current_context).to eq('test_value')
    end
  end

  describe '.context_storage' do
    it 'returns Fiber for fiber-local storage' do
      expect(described_class.context_storage).to eq(Fiber)
    end
  end

  describe '.initialize_logger' do
    it 'creates a new Logger instance' do
      logger = described_class.initialize_logger
      expect(logger).to be_a(Logger)
    end

    it 'sets default log level to INFO' do
      logger = described_class.initialize_logger
      expect(logger.level).to eq(Logger::INFO)
    end

    it 'uses Pretty formatter by default' do
      logger = described_class.initialize_logger
      expect(logger.formatter).to be_a(Shoryuken::Logging::Pretty)
    end

    it 'accepts custom log target' do
      log_target = StringIO.new
      logger = described_class.initialize_logger(log_target)
      logger.info('custom target message')
      expect(log_target.string).to include('custom target message')
    end
  end

  describe '.logger' do
    before do
      # Start without a logger: spec_helper and other examples leave one set
      described_class.instance_variable_set(:@logger, nil)
    end

    it 'returns a logger instance' do
      expect(described_class.logger).to be_a(Logger)
    end

    it 'memoizes the logger instance' do
      logger1 = described_class.logger
      logger2 = described_class.logger
      expect(logger1).to be(logger2)
    end

    it 'initializes logger if not already set' do
      expect(described_class).to receive(:initialize_logger).and_call_original
      described_class.logger
    end
  end

  describe '.logger=' do
    before do
      @default_logger = described_class.logger
    end

    after do
      described_class.logger = @default_logger
    end

    it 'sets the logger instance' do
      custom_logger = Logger.new('/dev/null')
      described_class.logger = custom_logger
      expect(described_class.logger).to be(custom_logger)
    end

    it 'sets null logger when passed nil' do
      described_class.logger = nil
      logger = described_class.logger
      # The logger should be configured to output to /dev/null
      expect(logger).to be_a(Logger)
    end
  end

  describe 'consistency with Shoryuken.logger' do
    let(:custom_logger) { Logger.new(StringIO.new) }
    let(:other_logger) { Logger.new(StringIO.new) }

    before do
      @default_logger = Shoryuken.logger
    end

    after do
      Shoryuken.logger = @default_logger
    end

    it 'returns a logger set with .logger= after Shoryuken.logger was read' do
      Shoryuken.logger
      described_class.logger = custom_logger
      expect(Shoryuken.logger).to be(custom_logger)
    end

    it 'applies Shoryuken.logger= through .logger' do
      Shoryuken.logger = custom_logger
      expect(described_class.logger).to be(custom_logger)
    end

    it 'applies the logger set last when both setters are used' do
      Shoryuken.logger = other_logger
      described_class.logger = custom_logger
      expect(Shoryuken.logger).to be(custom_logger)
      expect(described_class.logger).to be(custom_logger)

      described_class.logger = other_logger
      Shoryuken.logger = custom_logger
      expect(Shoryuken.logger).to be(custom_logger)
      expect(described_class.logger).to be(custom_logger)
    end

    it 'sets a null logger with Shoryuken.logger = nil' do
      expect(Logger).to receive(:new).with('/dev/null').and_call_original
      Shoryuken.logger = nil
      expect(Shoryuken.logger).to be_a(Logger)
    end
  end

  describe '.sanitize_log_text' do
    it 'returns clean text unchanged' do
      expect(described_class.sanitize_log_text('ActiveJob/TestJob')).to eq('ActiveJob/TestJob')
    end

    it 'returns a clean US-ASCII name as the same object' do
      name = String.new('TestWorker').force_encoding(Encoding::US_ASCII)
      expect(described_class.sanitize_log_text(name)).to be(name)
    end

    it 'escapes newline, carriage return and escape characters' do
      expect(described_class.sanitize_log_text("a\nb\rc\ed")).to eq('a\\nb\\rc\\ed')
    end

    it 'escapes other C0 and DEL control characters' do
      expect(described_class.sanitize_log_text("\x00")).to eq('\\x00')
      expect(described_class.sanitize_log_text("\x01")).to eq('\\x01')
      expect(described_class.sanitize_log_text("\x1F")).to eq('\\x1F')
      expect(described_class.sanitize_log_text("\x7F")).to eq('\\x7F')
    end

    it 'escapes C1 control characters and line separators' do
      expect(described_class.sanitize_log_text("\u0085\u009F\u2028\u2029")).to eq('\\u0085\\u009F\\u2028\\u2029')
    end

    it 'keeps non-ASCII text readable' do
      expect(described_class.sanitize_log_text('Żółw-Job')).to eq('Żółw-Job')
    end

    it 'converts text in another encoding so it stays readable' do
      latin1 = "caf\xe9 introuvable".dup.force_encoding(Encoding::ISO_8859_1)
      expect(described_class.sanitize_log_text(latin1)).to eq('café introuvable')
      shift_jis = "\x93\xfa\x96\x7b\x8c\xea".dup.force_encoding(Encoding::Shift_JIS)
      expect(described_class.sanitize_log_text(shift_jis)).to eq('日本語')
    end

    it 'relabels binary text that holds UTF-8 bytes' do
      expect(described_class.sanitize_log_text('Żółw'.b)).to eq('Żółw')
    end

    it 'relabels US-ASCII text that holds UTF-8 bytes' do
      us_ascii = 'Żółw'.dup.force_encoding(Encoding::US_ASCII)
      expect(described_class.sanitize_log_text(us_ascii)).to eq('Żółw')
    end

    it 'replaces bytes that cannot be converted' do
      shift_jis = "a\xFFb".dup.force_encoding(Encoding::Shift_JIS)
      expect(described_class.sanitize_log_text(shift_jis)).to eq('a?b')
      windows = "a\x81b".dup.force_encoding(Encoding::Windows_1252)
      expect(described_class.sanitize_log_text(windows)).to eq('a?b')
    end

    it 'replaces invalid bytes left by the conversion' do
      cesu8 = "\xEF\xDF\xBD".dup.force_encoding(Encoding::CESU_8)
      # Before 4.1 Ruby drops a byte here and leaves an invalid one; from 4.1 on the rest is a valid character
      expect(described_class.sanitize_log_text(cesu8)).to eq('??').or eq("?\u07FD")
    end

    it 'replaces undecodable bytes when the encoding has no converter' do
      utf7 = "caf\xe9".dup.force_encoding(Encoding::UTF_7)
      expect(described_class.sanitize_log_text(utf7)).to eq('caf?')
    end

    it 'cuts text longer than 200 characters and marks the cut' do
      expect(described_class.sanitize_log_text('x' * 300)).to eq("#{'x' * 200}...")
    end

    it 'does not cut text of exactly 200 characters' do
      expect(described_class.sanitize_log_text('x' * 200)).to eq('x' * 200)
    end

    it 'does not split an escape sequence at the cut' do
      expect(described_class.sanitize_log_text("\e" * 300)).to eq("#{'\\e' * 200}...")
    end

    it 'converts non-String values' do
      expect(described_class.sanitize_log_text(nil)).to eq('')
      expect(described_class.sanitize_log_text(42)).to eq('42')
    end

    it 'replaces invalid UTF-8 bytes instead of raising' do
      expect(described_class.sanitize_log_text("job\xFFname")).to eq('job?name')
    end
  end
end
