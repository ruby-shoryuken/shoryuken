# frozen_string_literal: true

# This spec tests that `shoryuken start` eager loads the gem's own files after the application is loaded and
# before the launcher starts: at `:startup` only `Shoryuken::ActiveJob` is left lazy, the application's own
# Zeitwerk loader keeps its constants lazy, and a message is processed.
#
# It used to leave the gem's files to autoload: a worker thread that autoloaded one while another thread ran a
# plain require could make Zeitwerk raise `NoMethodError` on nil, and at `:startup` most constants under
# `Shoryuken` were still autoloads.

setup_sqs

def write_walk_boot(dir, queue, lazy_file)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class EagerLoadWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        Shoryuken.logger.info('eager load worker: performed')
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

    # A loader for the application's own files: start must eager load only the gem's loader
    probe_loader = Zeitwerk::Loader.new
    probe_loader.push_dir('#{File.join(dir, 'app')}')
    probe_loader.setup

    Shoryuken.on(:startup) do
      lazy = lazy_constants(Shoryuken, [], 'Shoryuken')
      probe = Object.autoload?(:EagerLoadProbe) ? 'probe:lazy' : 'probe:loaded'
      File.write('#{lazy_file}', "\#{lazy.join(',')}|\#{probe}")
    end
  RUBY
  boot_file
end

# --- a plain worker start eager loads the gem ---

with_queue_and_dir do |queue, dir|
  FileUtils.mkdir_p(File.join(dir, 'app'))
  File.write(File.join(dir, 'app', 'eager_load_probe.rb'), "class EagerLoadProbe; end\n")
  lazy_file = File.join(dir, 'lazy.txt')
  boot_file = write_walk_boot(dir, queue, lazy_file)

  Shoryuken::Client.queues(queue).send_message(message_body: 'eager load')

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) do |log|
    File.exist?(lazy_file) && log.include?('eager load worker: performed')
  end

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_equal(
    'Shoryuken::ActiveJob|probe:lazy',
    File.read(lazy_file),
    'at :startup only Shoryuken::ActiveJob may still be an autoload, and the app loader must stay lazy'
  )
  assert_equal(0, queue_size(queue), 'the message must be processed and deleted')
end

# --- Active Job stays lazy and JobWrapper does not register itself ---

with_queue_and_dir do |queue, dir|
  lazy_file = File.join(dir, 'lazy.txt')
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    require 'active_job'

    class BatchDefaultWorker
      include Shoryuken::Worker

      shoryuken_options queue: 'default', batch: true

      def perform(_sqs_msgs, _bodies); end
    end

    class EagerLoadWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body); end
    end

    Shoryuken.on(:startup) do
      workers = Shoryuken.worker_registry.workers('default').map { |worker| worker.name || worker.inspect }.join(',')
      base = ActiveJob.autoload?(:Base) ? 'base:lazy' : 'base:loaded'
      File.write('#{lazy_file}', "\#{workers}|\#{base}")
    end
  RUBY

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) { File.exist?(lazy_file) }

  assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")
  assert_equal(
    'BatchDefaultWorker|base:lazy',
    File.read(lazy_file),
    'the default queue must keep its own worker and ActiveJob::Base must not be loaded'
  )
end
