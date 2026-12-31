# frozen_string_literal: true

# This spec tests that the default shutdown timeout gives a busy worker 25 s,
# so a job that finishes within that window completes on TERM instead of being
# killed.
#
# The process starts without -t and without a timeout in the config, so the
# default applies. The worker sleeps past 8 s but well under 25 s. It used to
# be killed at 8 s: the job logged no "completed in: " and its message came
# back to the queue.

setup_sqs

with_queue_and_dir do |queue, dir|
  started = File.join(dir, 'started')
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class SlowWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{started}', '')
        sleep 12
      end
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'slow')

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file, signal: 'TERM') do
    File.exist?(started)
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_includes(output, 'completed in: ', "the worker must finish within the default timeout: #{output}")
  refute(output.include?('Killing'), "no worker may be killed before the default timeout: #{output}")
  assert_equal(0, queue_size(queue), 'the finished job must delete its message')
end
