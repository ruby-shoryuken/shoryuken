# frozen_string_literal: true

# This spec tests the `Shoryuken.on_start` callback in `shoryuken start`.
#
# Shoryuken keeps one on_start block: a second call replaces the first. The block gets no argument and runs once,
# just before the startup handlers. An error raised by it is not rescued: the startup handlers do not run, the
# process exits with a non-zero status and a message on the queue stays unprocessed.

def write_boot_file(dir, queue, on_start_calls)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class OnStartCallbackWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('on_start worker: performed')
      end
    end

    Shoryuken.on(:startup) { Shoryuken.logger.info('on_start handler: startup') }

    #{on_start_calls}
  RUBY
  boot_file
end

setup_sqs

# --- the second on_start block replaces the first ---

with_queue_and_dir do |queue, dir|
  boot_file = write_boot_file(dir, queue, <<~RUBY)
    Shoryuken.on_start { Shoryuken.logger.info('on_start callback: first') }
    Shoryuken.on_start { |*args| Shoryuken.logger.info("on_start callback: second \#{args.inspect}") }
  RUBY

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) do |log|
    log.include?('on_start handler: startup')
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  refute(output.include?('on_start callback: first'), "the first on_start block must be replaced, got: #{output}")
  assert_equal(
    ['second []'],
    output.scan(/on_start callback: (.+)$/).flatten,
    "the second on_start block must run once, with no argument, got: #{output}"
  )
  assert(
    output.index('on_start callback: second') < output.index('on_start handler: startup'),
    "the on_start block must run before the startup handlers, got: #{output}"
  )
end

# --- a raising on_start block stops the start ---

with_queue_and_dir do |queue, dir|
  # The wait gives managers started before the block the time to poll and process the message
  boot_file = write_boot_file(dir, queue, "Shoryuken.on_start { sleep 2; raise 'on_start failure' }")

  Shoryuken::Client.queues(queue).send_message(message_body: 'on_start')

  status, output = run_shoryuken_until_exit('-q', queue, '-r', boot_file)

  refute(status.success?, "the process must exit with a non-zero status, got #{status.inspect}: #{output}")
  assert_includes(output, 'on_start failure', "the on_start error must reach the output, got: #{output}")
  refute(output.include?('on_start handler: startup'), "the startup handlers must not run, got: #{output}")
  refute(output.include?('on_start worker: performed'), "the worker must not process the message, got: #{output}")
  assert_equal(1, queue_size(queue), 'the message must stay on the queue')
end
