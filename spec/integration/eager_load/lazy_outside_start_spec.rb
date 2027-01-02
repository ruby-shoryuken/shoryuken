# frozen_string_literal: true

# This spec tests that `shoryuken check` and `EnvironmentLoader.load_for_rails_console` keep the gem's own
# files lazy: only `shoryuken start` eager loads them, so the other paths keep their boot time.

setup_sqs

# --- check keeps the gem's files lazy ---

with_queue_and_dir do |queue, dir|
  state_file = File.join(dir, 'state.txt')
  worker_file = File.join(dir, 'check_worker.rb')
  File.write(worker_file, <<~RUBY)
    class CheckProbeWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body); end
    end

    at_exit { File.write('#{state_file}', Shoryuken.autoload?(:Processor, false) ? 'lazy' : 'loaded') }
  RUBY

  status, output = run_shoryuken_command_until_exit('check', '-q', queue, '-r', worker_file)

  assert_equal(0, status.exitstatus, "valid setup must exit 0, got: #{output}")
  assert_equal('lazy', File.read(state_file), 'check must not eager load the gem')
end

# --- load_for_rails_console keeps the gem's files lazy ---

dir = Dir.mktmpdir
begin
  FileUtils.mkdir_p(File.join(dir, 'config'))
  FileUtils.touch(File.join(dir, 'config', 'shoryuken.yml'))
  script = File.join(dir, 'console.rb')
  File.write(script, <<~RUBY)
    require 'pathname'
    require 'shoryuken'

    module Rails
      class << self
        def root
          Pathname.new('#{dir}')
        end
      end
    end

    Shoryuken::EnvironmentLoader.load_for_rails_console
    puts(Shoryuken.autoload?(:Processor, false) ? 'lazy' : 'loaded')
  RUBY

  status, output = run_ruby_script_until_exit(script, env: { 'RUBYOPT' => '-rbundler/setup' }, chdir: dir)

  assert(status.success?, "the console load must succeed, got #{status.inspect}: #{output}")
  assert_includes(output, 'lazy', 'load_for_rails_console must not eager load the gem')
ensure
  FileUtils.remove_entry(dir)
end
