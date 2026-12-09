# frozen_string_literal: true

# This spec tests that Symbol keys in Shoryuken.default_worker_options apply to workers.
#
# A worker that does not set auto_delete gets it from the global defaults, whether the process
# replaced the defaults Hash with Symbol keys or wrote a Symbol key into the Hash it returns.
# The message is deleted after processing.
#
# It used to ignore the Symbol keys: the options were read with String keys, so the worker kept
# auto_delete false and its message stayed on the queue.

setup_sqs

def write_defaults_boot(dir, name, defaults_statement, queue, marker)
  boot_file = File.join(dir, "#{name}.rb")
  File.write(boot_file, <<~RUBY)
    #{defaults_statement}

    class #{name}
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}'

      def perform(_sqs_msg, _body)
        File.write('#{marker}', '')
      end
    end
  RUBY
  boot_file
end

with_queue_and_dir do |queue, dir|
  # --- Symbol keys set through the writer ---
  marker = File.join(dir, 'setter_processed')
  boot_file = write_defaults_boot(
    dir, 'SetterDefaultsWorker', 'Shoryuken.default_worker_options = { auto_delete: true }', queue, marker
  )
  Shoryuken::Client.queues(queue).send_message(message_body: 'setter')

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) { File.exist?(marker) }

  assert(status.success?, "setter: the process must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal(0, queue_size(queue), 'setter: the message must be deleted by the Symbol auto_delete default')

  # --- Symbol key written into the defaults Hash ---
  marker = File.join(dir, 'written_processed')
  boot_file = write_defaults_boot(
    dir, 'WrittenDefaultsWorker', 'Shoryuken.default_worker_options[:auto_delete] = true', queue, marker
  )
  Shoryuken::Client.queues(queue).send_message(message_body: 'written')

  status, output = run_shoryuken_until('-q', queue, '-r', boot_file) { File.exist?(marker) }

  assert(status.success?, "written: the process must exit cleanly, got #{status.inspect}: #{output}")
  assert_equal(0, queue_size(queue), 'written: the message must be deleted by the Symbol auto_delete default')
end
