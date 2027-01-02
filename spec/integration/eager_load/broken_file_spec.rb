# frozen_string_literal: true

# This spec tests that `shoryuken start` stops with the original error when one of the gem's own files fails to
# load: the process exits with a non-zero status and that error, the startup handlers do not run, and a message
# stays on the queue.
#
# It used to start: the broken file was only autoloaded, and nothing in the start path loaded it.

setup_sqs

with_queue_and_dir do |queue, dir|
  Shoryuken::Client.queues(queue).send_message(message_body: 'broken')

  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class BrokenFileWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body); end
    end

    Shoryuken.on(:startup) { Shoryuken.logger.info('startup handler: ran') }
  RUBY

  Bundler.with_unbundled_env do
    gem_home = File.join(dir, 'gems')
    bin = install_gem(build_gem(dir), gem_home)
    gem_dir = Dir.glob(File.join(gem_home, 'gems', 'shoryuken-*')).first
    File.open(File.join(gem_dir, 'lib', 'shoryuken', 'inline_message.rb'), 'a') do |file|
      file.puts("raise LoadError, 'broken gem file'")
    end

    status, output = run_shoryuken_until_exit('-q', queue, '-r', boot_file, bin: bin, env: installed_gem_env(gem_home))

    refute(status.success?, "start must fail with the broken gem file, got #{status.inspect}: #{output}")
    assert_includes(output, 'broken gem file')
    refute(output.include?('startup handler: ran'), "the startup handlers must not run, got: #{output}")
  end

  assert_equal(1, queue_size(queue), 'the message must stay on the queue')
end
