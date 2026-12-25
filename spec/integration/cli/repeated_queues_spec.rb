# frozen_string_literal: true

# This spec tests that a repeated `-q`/`--queues` adds to the queue list instead of replacing it.
#
# `shoryuken start -q a -q b` processes messages from both queues, `-q a,3 -q b,1` keeps the weight of every
# `-q`, and `-q a b -q c` processes all three queues. A queue of an earlier `-q` is validated like the rest:
# `shoryuken check` fails with status 1 when such a queue does not exist or has no worker, and `shoryuken start`
# exits 1 when such a queue does not exist.
#
# It used to keep only the queues of the last `-q`: messages in the earlier queues stayed in SQS and `check`
# passed without seeing them.

setup_sqs

def write_worker(path, name, queue, record)
  File.write(path, <<~RUBY)
    class #{name}
      include Shoryuken::Worker

      shoryuken_options queue: '#{queue}', auto_delete: true

      def perform(_sqs_msg, _body)
        File.write('#{record}', '#{queue}' + "\n", mode: 'a')
      end
    end
  RUBY
  path
end

def processed(record)
  File.exist?(record) ? File.readlines(record, chomp: true) : []
end

# --- start: a repeated -q processes the queues of every -q ---
with_queue_and_dir do |first, dir|
  with_queue_and_dir do |second, _|
    record = File.join(dir, 'processed')
    boot_file = File.join(dir, 'boot.rb')
    write_worker(File.join(dir, 'first_worker.rb'), 'RepeatedFirstWorker', first, record)
    write_worker(File.join(dir, 'second_worker.rb'), 'RepeatedSecondWorker', second, record)
    File.write(boot_file, <<~RUBY)
      require '#{File.join(dir, 'first_worker.rb')}'
      require '#{File.join(dir, 'second_worker.rb')}'
    RUBY

    Shoryuken::Client.queues(first).send_message(message_body: 'first')
    Shoryuken::Client.queues(second).send_message(message_body: 'second')

    status, output = run_shoryuken_until('-r', boot_file, '-q', first, '-q', second) { processed(record).size == 2 }

    assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
    assert_equal([first, second].sort, processed(record).sort, 'a repeated -q must process the queues of every -q')
  end
end

# --- start: a repeated -q keeps the weight of every -q ---
with_queue_and_dir do |high, dir|
  with_queue_and_dir do |low, _|
    groups = File.join(dir, 'groups')
    boot_file = File.join(dir, 'boot.rb')
    File.write(boot_file, <<~RUBY)
      Shoryuken.on(:startup) do
        File.write('#{groups}', Shoryuken.groups['default'][:queues].join(','))
      end
    RUBY

    status, output = run_shoryuken_until('-r', boot_file, '-q', "#{high},3", '-q', "#{low},1") do
      File.exist?(groups)
    end

    assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
    assert_equal(
      [high, high, high, low].join(','),
      File.read(groups),
      'a repeated -q must keep the weight of every -q'
    )
  end
end

# --- start: `-q a b -q c` processes all three queues ---
with_queue_and_dir do |first, dir|
  with_queue_and_dir do |second, _|
    with_queue_and_dir do |third, _|
      record = File.join(dir, 'processed')
      boot_file = File.join(dir, 'boot.rb')
      write_worker(File.join(dir, 'first_worker.rb'), 'MixedFirstWorker', first, record)
      write_worker(File.join(dir, 'second_worker.rb'), 'MixedSecondWorker', second, record)
      write_worker(File.join(dir, 'third_worker.rb'), 'MixedThirdWorker', third, record)
      File.write(boot_file, <<~RUBY)
        require '#{File.join(dir, 'first_worker.rb')}'
        require '#{File.join(dir, 'second_worker.rb')}'
        require '#{File.join(dir, 'third_worker.rb')}'
      RUBY

      Shoryuken::Client.queues(first).send_message(message_body: 'first')
      Shoryuken::Client.queues(second).send_message(message_body: 'second')
      Shoryuken::Client.queues(third).send_message(message_body: 'third')

      status, output = run_shoryuken_until('-r', boot_file, '-q', first, second, '-q', third) do
        processed(record).size == 3
      end

      assert(status.success?, "the process must exit cleanly, got #{status.inspect}: #{output}")
      assert_equal(
        [first, second, third].sort,
        processed(record).sort,
        'the values after a repeated -q must join the queues of the earlier ones'
      )
    end
  end
end

# --- start: a missing queue in an earlier -q stops the boot ---
with_queue_and_dir do |queue, dir|
  missing = DT.uuid
  boot_file = write_worker(File.join(dir, 'worker.rb'), 'MissingBootWorker', queue, File.join(dir, 'processed'))

  status, output = run_shoryuken_until_exit('-r', boot_file, '-q', missing, '-q', queue)
  assert_equal(1, status.exitstatus, "a missing queue in an earlier -q must exit 1, got: #{output}")
  assert_includes(
    output,
    "The specified queue(s) #{missing} do not exist",
    "the missing queue must be named, got: #{output}"
  )
end

# --- check: a repeated -q validates the queues of every -q ---
with_queue_and_dir do |first, dir|
  with_queue_and_dir do |second, _|
    missing = DT.uuid
    worker_file = File.join(dir, 'check_worker.rb')
    File.write(worker_file, <<~RUBY)
      class RepeatedCheckFirstWorker
        include Shoryuken::Worker
        shoryuken_options queue: '#{first}'
        def perform(_sqs_msg, _body); end
      end

      class RepeatedCheckSecondWorker
        include Shoryuken::Worker
        shoryuken_options queue: '#{second}'
        def perform(_sqs_msg, _body); end
      end
    RUBY

    status, output = run_shoryuken_command_until_exit('check', '-r', worker_file, '-q', first, '-q', second)
    assert_equal(0, status.exitstatus, "existing queues in every -q must exit 0, got: #{output}")
    assert_includes(output, 'Configuration OK')

    status, output = run_shoryuken_command_until_exit('check', '-r', worker_file, '-q', missing, '-q', first)
    assert_equal(1, status.exitstatus, "a missing queue in an earlier -q must exit 1, got: #{output}")
    assert_includes(output, "The specified queue(s) #{missing} do not exist", "got: #{output}")
    refute(output.include?('.rb:'), "a missing queue must not print a backtrace, got: #{output}")

    with_queue_and_dir do |no_worker, _|
      status, output = run_shoryuken_command_until_exit('check', '-r', worker_file, '-q', no_worker, '-q', first)
      assert_equal(1, status.exitstatus, "a queue without a worker in an earlier -q must exit 1, got: #{output}")
      assert_includes(output, "[FAIL] No worker supplied for #{no_worker}", "got: #{output}")
    end
  end
end
