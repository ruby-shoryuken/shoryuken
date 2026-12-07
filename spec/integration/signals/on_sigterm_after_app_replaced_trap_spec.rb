# frozen_string_literal: true

# This spec tests that TERM still runs Shoryuken's shutdown when a file loaded
# with -r replaced the INT and TERM handlers while it was required, as
# aws-advanced-ruby-driver-wrapper 1.1.0 did with `trap('TERM') { exit(0) }`.
#
# The runner traps the signals again once the application has loaded and logs
# a warning that names where the replaced handler was defined. After TERM the
# process logs the shutdown, exits with status 0 without waiting for the busy
# worker, and the killed worker's message is visible again right after the
# exit, long before the queue's visibility timeout.
#
# The application's handler used to stay in place: TERM exited at once without
# releasing the message, which stayed in flight for the whole visibility
# timeout.

def write_busy_worker(dir, queue, started, finished, replaced)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    %w[INT TERM].each do |sig|
      trap(sig) do
        File.write('#{replaced}', sig)
        exit(0)
      end
    end

    class ReplacedTrapWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{started}', '')
        sleep 60
        File.write('#{finished}', '')
      end
    end
  RUBY
  boot_file
end

setup_sqs

with_queue_and_dir(attributes: { 'VisibilityTimeout' => '60' }) do |queue, dir|
  started = File.join(dir, 'started')
  finished = File.join(dir, 'finished')
  replaced = File.join(dir, 'replaced')
  boot_file = write_busy_worker(dir, queue, started, finished, replaced)

  Shoryuken::Client.queues(queue).send_message(message_body: 'in flight')

  status, output = run_shoryuken_until('-q', queue, '-t', '2', '-r', boot_file, signal: 'TERM') do
    File.exist?(started)
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  %w[INT TERM].each do |sig|
    assert_includes(
      output,
      "#{sig} handler was replaced while loading the application (by #{boot_file}:2); Shoryuken restored its own",
      "got: #{output}"
    )
  end
  assert_includes(output, 'Received TERM, will shutdown', "got: #{output}")
  refute(File.exist?(replaced), 'the application\'s handler must not run')
  refute(File.exist?(finished), 'the busy worker must be killed, not awaited')

  queue_url = Shoryuken::Client.sqs.get_queue_url(queue_name: queue).queue_url
  messages = Shoryuken::Client.sqs.receive_message(queue_url: queue_url, wait_time_seconds: 5).messages
  assert_equal(['in flight'], messages.map(&:body), 'the killed worker\'s message must be visible again at once')
end
