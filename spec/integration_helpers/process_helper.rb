# frozen_string_literal: true

# Helpers for specs that run bin/shoryuken in a child process
module ProcessHelper
  SHORYUKEN_BIN = File.expand_path('../../bin/shoryuken', __dir__)
  SHORYUKEN_LIB = File.expand_path('../../lib', __dir__)

  SHORYUKEN_ENV = {
    'AWS_ENDPOINT_URL_SQS' => 'http://localhost:9324',
    'AWS_REGION' => 'us-east-1',
    'AWS_ACCESS_KEY_ID' => 'fake',
    'AWS_SECRET_ACCESS_KEY' => 'fake'
  }.freeze

  # Runs `bin/shoryuken start` until it exits on its own, returns [status, output]
  def run_shoryuken_until_exit(*args, **options)
    run_shoryuken_command_until_exit('start', *args, **options)
  end

  # Runs `bin/shoryuken sqs` against ElasticMQ until it exits, returns [status, output]
  def run_shoryuken_sqs(*args, **options)
    run_shoryuken_command_until_exit('sqs', *args, '-e', SHORYUKEN_ENV['AWS_ENDPOINT_URL_SQS'], **options)
  end

  # Runs a `bin/shoryuken` command (or another shoryuken executable, with extra env, in another directory) until it
  # exits on its own, returns [status, output], or [status, stdout, stderr] with split: true
  def run_shoryuken_command_until_exit(command, *args, bin: SHORYUKEN_BIN, **options)
    run_ruby_script_until_exit(bin, command, *args, **options)
  end

  # Runs a Ruby script (with extra env, in another directory) until it exits on its own, returns [status, output], or
  # [status, stdout, stderr] with split: true
  def run_ruby_script_until_exit(script, *args, timeout: 30, env: {}, chdir: Dir.pwd, split: false)
    popen = split ? :popen3 : :popen2e

    Open3.public_send(popen, SHORYUKEN_ENV.merge(env), RbConfig.ruby, script, *args, chdir: chdir) do |_in, *ios, wait|
      outputs = ios.map { +'' }
      readers = ios.zip(outputs).map { |io, output| Thread.new { io.each_line { |line| output << line } } }

      unless wait.join(timeout)
        Process.kill('KILL', wait.pid)
        readers.each(&:join)
        raise IntegrationsHelper::TestFailure, "#{File.basename(script)} must exit, but it kept running: #{outputs.join}"
      end

      unless readers.all? { |reader| reader.join(timeout) }
        raise(
          IntegrationsHelper::TestFailure,
          "#{File.basename(script)} exited, but a process it left kept its output open: #{outputs.join}"
        )
      end

      [wait.value, *outputs]
    end
  end

  # Runs `bin/shoryuken start` until the block (given the output so far and the pid) returns true, stops it with the
  # signal, returns [status, output]
  def run_shoryuken_until(*args, **options, &condition)
    run_shoryuken_command_until('start', *args, **options, &condition)
  end

  # Runs `bin/shoryuken sqs` against ElasticMQ until the block (given the output so far) returns true, stops it with
  # the signal, returns [status, output]
  def run_shoryuken_sqs_until(*args, **options, &condition)
    run_shoryuken_command_until('sqs', *args, '-e', SHORYUKEN_ENV['AWS_ENDPOINT_URL_SQS'], **options, &condition)
  end

  # Runs a `bin/shoryuken` command (or another shoryuken executable, with extra env, in another directory) until the
  # block (given the output so far and the pid) returns true, stops it with the signal, returns [status, output]
  def run_shoryuken_command_until(
    command, *args, signal: 'TERM', timeout: 30, bin: SHORYUKEN_BIN, env: {}, chdir: Dir.pwd, &condition
  )
    Open3.popen2e(SHORYUKEN_ENV.merge(env), RbConfig.ruby, bin, command, *args, chdir: chdir) do |_in, out, wait|
      output = +''
      reader = Thread.new { out.each_line { |line| output << line } }

      begin
        Timeout.timeout(timeout) { sleep 0.1 until condition.call(output, wait.pid) || !wait.alive? }
      rescue Timeout::Error
        Process.kill('KILL', wait.pid)
      end

      unless condition.call(output, wait.pid)
        reader.join
        raise IntegrationsHelper::TestFailure, "shoryuken stopped or timed out before the condition was met: #{output}"
      end

      Process.kill(signal, wait.pid)

      unless wait.join(timeout)
        Process.kill('KILL', wait.pid)
        reader.join
        raise IntegrationsHelper::TestFailure, "shoryuken must exit after #{signal}, but it kept running: #{output}"
      end

      reader.join
      [wait.value, output]
    end
  end

  # Runs `bin/shoryuken start -d` with the pidfile and logfile (passed with -L unless cli_logfile is false, when the
  # config file sets it) until the launching process exits, waits for the pidfile, yields [launcher status, launcher
  # output, daemon pid] and kills the daemon if it still runs afterwards
  def with_shoryuken_daemon(pidfile, logfile, *args, timeout: 30, cli_logfile: true, **options)
    logfile_args = cli_logfile ? ['-L', logfile] : []
    status, output = run_shoryuken_until_exit('-d', '-P', pidfile, *logfile_args, *args, timeout: timeout, **options)

    begin
      Timeout.timeout(timeout) { sleep 0.1 until File.exist?(pidfile) && File.read(pidfile).end_with?("\n") }
    rescue Timeout::Error
      log = File.exist?(logfile) ? File.read(logfile) : ''
      raise IntegrationsHelper::TestFailure, "the daemon must write the pidfile, output: #{output}, log: #{log}"
    end

    yield status, output, File.read(pidfile).to_i
  ensure
    pid = File.exist?(pidfile) ? File.read(pidfile).to_i : 0
    Process.kill('KILL', pid) if pid.positive? && process_alive?(pid)
  end

  # Sends the signal to a process this one did not spawn and waits for it to exit, killing it after the timeout,
  # returns whether it exited on the signal
  def stop_process(pid, signal: 'TERM', timeout: 30)
    Process.kill(signal, pid)
    Timeout.timeout(timeout) { sleep 0.1 while process_alive?(pid) }
    true
  rescue Errno::ESRCH
    false
  rescue Timeout::Error
    Process.kill('KILL', pid)
    false
  end

  # Returns whether a process with the pid runs
  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end
end
