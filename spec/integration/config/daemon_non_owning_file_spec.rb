# frozen_string_literal: true

# This spec tests that `shoryuken start -d` leaves alone a `File` that does
# not own its descriptor when it reopens the open files after the fork.
#
# The preloaded file leaves such a `File` (as logger's load-time
# `File.new(fd, autoclose: false, path: '')` probe does) on a descriptor
# number it frees, which the signal pipe then takes. The required file drops
# it and runs GC after the daemon forked. The daemon processes a message and
# TERM stops it.

setup_sqs

def processed(record)
  File.exist?(record) ? File.readlines(record, chomp: true) : []
end

with_queue_and_dir do |queue, dir|
  record = File.join(dir, 'processed')
  pidfile = File.join(dir, 'shoryuken.pid')
  logfile = File.join(dir, 'shoryuken.log')
  preload_file = File.join(dir, 'preload.rb')
  boot_file = File.join(dir, 'boot.rb')
  File.write(preload_file, <<~RUBY)
    File.open(__FILE__) { |f| $non_owning_file = File.new(f.fileno, autoclose: false, path: '') }
  RUBY
  File.write(boot_file, <<~RUBY)
    # A reopened File owns its descriptor, so collecting it would close the signal pipe
    $non_owning_file = nil
    GC.start

    class DaemonWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, body)
        File.write('#{record}', "\#{body}\\n", mode: 'a')
      end
    end
  RUBY

  with_shoryuken_daemon(
    pidfile, logfile, '-r', boot_file, '-q', queue,
    env: { 'RUBYOPT' => "#{ENV.fetch('RUBYOPT', '')} -r#{preload_file}" }
  ) do |status, output, pid|
    assert(status.success?, "the launching process must exit cleanly, got #{status.inspect}: #{output}")

    Shoryuken::Client.queues(queue).send_message(message_body: 'daemonized')

    begin
      Timeout.timeout(30) { sleep 0.1 until processed(record).any? }
    rescue Timeout::Error
      raise IntegrationsHelper::TestFailure, "the daemon must process the message, log: #{File.read(logfile)}"
    end

    assert_equal(['daemonized'], processed(record))
    assert(stop_process(pid), "TERM must stop the daemon, log: #{File.read(logfile)}")
    assert_includes(File.read(logfile), 'Received TERM, will shutdown')
  end
end
