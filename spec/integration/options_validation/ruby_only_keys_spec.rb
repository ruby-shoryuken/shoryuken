# frozen_string_literal: true

# This spec tests that `shoryuken start` and `shoryuken check` warn about a config file key that names a
# Ruby-only setting with a message naming its Ruby setter, and still start and pass.
#
# It used to print the typo warning for them, although the key name is no typo: the setting has no config
# file form.

setup_sqs

RUBY_ONLY_KEYS = %w[
  cache_visibility_timeout
  active_job_queue_name_prefixing
  fifo_message_deduplication
  active_job_fifo_message_deduplication
  enable_reloading
].freeze

GROUP_WARNING = 'Option \'groups.custom.enable_reloading\' is ignored; ' \
                'set it in Ruby with Shoryuken.enable_reloading = ...'

def write_boot_file(dir, queue, marker)
  boot_file = File.join(dir, 'boot.rb')
  File.write(boot_file, <<~RUBY)
    class RubyOnlyKeysWorker
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{marker}', '')
      end
    end
  RUBY
  boot_file
end

def write_config(dir, queue)
  config_file = File.join(dir, 'shoryuken.yml')
  File.write(config_file, <<~YAML)
    concurency: 2
    cache_visibility_timeout: true
    active_job_queue_name_prefixing: true
    fifo_message_deduplication: false
    active_job_fifo_message_deduplication: false
    enable_reloading: true
    groups:
      custom:
        enable_reloading: true
        queues:
          - #{queue}
  YAML
  config_file
end

def expect_ruby_only_warnings(output)
  RUBY_ONLY_KEYS.each do |key|
    warning = "Option '#{key}' is ignored; set it in Ruby with Shoryuken.#{key} = ..."
    assert_includes(output, warning, "got: #{output}")
    refute(output.include?("Unknown option '#{key}'"), "#{key} must not get the typo warning: #{output}")
  end

  assert_includes(output, GROUP_WARNING, "got: #{output}")
  assert_includes(output, "Unknown option 'concurency' is ignored; check it for a typo", "got: #{output}")
end

with_queue_and_dir do |queue, dir|
  marker = File.join(dir, 'processed')
  boot_file = write_boot_file(dir, queue, marker)
  config_file = write_config(dir, queue)

  # --- start ---
  Shoryuken::Client.queues(queue).send_message(message_body: 'hello')
  status, output = run_shoryuken_until('-C', config_file, '-r', boot_file) { File.exist?(marker) }

  assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
  expect_ruby_only_warnings(output)

  # --- check ---
  status, output = run_shoryuken_command_until_exit('check', '-C', config_file, '-r', boot_file)

  assert(status.success?, "check must exit 0, got: #{output}")
  assert_includes(output, 'Configuration OK', "got: #{output}")
  expect_ruby_only_warnings(output)
end
