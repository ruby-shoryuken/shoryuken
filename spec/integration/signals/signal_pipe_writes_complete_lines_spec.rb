# frozen_string_literal: true

# This spec tests that the runner writes each signal name and its newline to the signal pipe in one write.
#
# The signal handlers and the graceful stop thread write to one pipe. The boot file records every write and puts
# call that carries a signal name, so the spec checks the shape of each write, not only the bytes that arrive.
#
# It used to write with `IO#puts`. On JRuby each signal runs on its own thread and `IO#puts` writes the text and
# the newline separately, so two signals that arrive together corrupt each other's line and both are ignored
# (jruby/jruby#3182): a `TTIN` sent as the graceful stop of a `USR1` ended could leave the process hanging.

def write_recorder_boot(dir, queue, records)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    require 'json'

    module SignalPipeRecorder
      NAMES = ['INT', 'TERM', 'USR1', 'TSTP', 'TTIN', 'GRACEFUL_STOP_DONE'].freeze

      class << self
        def record(io, method, args)
          return unless args.any? { |arg| arg.is_a?(String) && NAMES.include?(arg.chomp("\n")) }
          return unless %w[fifo pipe].include?(io.stat.ftype)

          File.open(#{records.inspect}, 'a') { |file| file.puts(JSON.generate([method.to_s, args])) }
        end
      end

      def write(*args)
        SignalPipeRecorder.record(self, :write, args)
        super
      end

      def puts(*args)
        SignalPipeRecorder.record(self, :puts, args)
        super
      end
    end

    IO.prepend(SignalPipeRecorder)

    class SignalPipeWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body); end
    end

    Shoryuken.on(:startup) { Shoryuken.logger.info('lifecycle event: startup') }
  RUBY
  boot_file
end

setup_sqs

with_queue_and_dir do |queue, dir|
  records = File.join(dir, 'signal_pipe_writes.jsonl')
  boot_file = write_recorder_boot(dir, queue, records)

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file, signal: 'USR1') do |log|
    log.include?('lifecycle event: startup')
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_includes(output, 'Received USR1, will soft shutdown', "got: #{output}")

  writes = File.readlines(records, chomp: true).map { |line| JSON.parse(line) }

  %w[USR1 GRACEFUL_STOP_DONE].each do |name|
    shapes = writes.select { |(_method, args)| args.any? { |arg| arg.to_s.chomp("\n") == name } }
    assert_equal([['write', ["#{name}\n"]]], shapes, "the #{name} write must carry the whole line: #{writes}")
  end
end
