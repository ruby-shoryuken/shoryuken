# frozen_string_literal: true

# This spec tests that `shoryuken start` eager loads the gem in a bundle without the activejob gem: the gem's
# own Active Job files are the only ones that need Active Job, and start must not load them.
#
# It used to leave the gem's files lazy: at `:startup` most constants under `Shoryuken` were still autoloads.

setup_sqs

refute(Gem.loaded_specs.key?('activejob'), 'the scenario bundle must not include the activejob gem')

with_queue_and_dir do |queue, dir|
  lazy_file = File.join(dir, 'lazy.txt')
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class WithoutActiveJobWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('without activejob worker: performed')
      end
    end

    # Records the constants under mod that are still autoloads, without loading anything
    def lazy_constants(mod, out, path)
      mod.constants(false).sort.each do |name|
        if mod.autoload?(name, false)
          out << "\#{path}::\#{name}"
        else
          value = mod.const_get(name, false)
          if value.is_a?(Module) && value.name&.start_with?("\#{path}::")
            lazy_constants(value, out, "\#{path}::\#{name}")
          end
        end
      end
      out
    end

    Shoryuken.on(:startup) do
      File.write('#{lazy_file}', lazy_constants(Shoryuken, [], 'Shoryuken').join(','))
    end
  RUBY

  Shoryuken::Client.queues(queue).send_message(message_body: 'no activejob')

  status, output = run_shoryuken_until(
    '-q', queue, '-r', boot_file, env: { 'RUBYOPT' => '-rbundler/setup' }
  ) do |log|
    File.exist?(lazy_file) && log.include?('without activejob worker: performed')
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_equal(
    'Shoryuken::ActiveJob',
    File.read(lazy_file),
    'at :startup only Shoryuken::ActiveJob may still be an autoload'
  )
  assert_equal(0, queue_size(queue), 'the message must be processed and deleted')
end
