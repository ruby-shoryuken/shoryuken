# frozen_string_literal: true

RSpec.describe Shoryuken::Runner do
  let(:cli) { Shoryuken::Runner.instance }

  before do
    # make sure we do not bail
    allow(cli).to receive(:exit)

    # make sure we do not mess with standard streams
    allow_any_instance_of(IO).to receive(:reopen)
  end

  describe '#run' do
    let(:launcher) { instance_double('Shoryuken::Launcher') }

    before do
      allow(Shoryuken::Launcher).to receive(:new).and_return(launcher)
      allow(launcher).to receive(:start).and_raise(Interrupt)
      allow(launcher).to receive(:stop!)
    end

    it 'does not raise' do
      expect { cli.run({}) }.to_not raise_error
    end

    it 'daemonizes with --daemon --logfile' do
      expect(Process).to receive(:daemon).with(true, true)
      cli.run(daemon: true, logfile: '/dev/null')
    end

    it 'does not reopen a file that borrows the descriptor of another object' do
      allow(Process).to receive(:daemon)
      reader, writer = IO.pipe
      # The logger gem leaves such an object behind when it loads
      borrower = File.new(reader.fileno, autoclose: false, path: '')

      expect(borrower).not_to receive(:reopen)

      cli.run(daemon: true, logfile: '/dev/null')
    ensure
      [reader, writer].each { |io| io&.close }
    end

    it 'does NOT daemonize with --logfile' do
      expect(Process).to_not receive(:daemon)
      cli.run(logfile: '/dev/null')
    end

    it 'writes PID file with --pidfile' do
      pidfile = instance_double('File')
      allow(File).to receive(:open).and_call_original
      expect(File).to receive(:open).with('/dev/null', 'w').and_yield(pidfile)
      expect(pidfile).to receive(:puts).with(Process.pid)
      cli.run(pidfile: '/dev/null')
    end

    it 'does not daemonize when the options ask to daemonize without a logfile' do
      expect(Process).not_to receive(:daemon)

      expect { cli.run(daemon: true) }
        .to raise_error(Shoryuken::Errors::InvalidConfigurationError, /You should set a logfile/)
    end

    it 'does not daemonize when a queue does not exist and there is nothing to require' do
      allow(Shoryuken::Client)
        .to receive(:queues)
        .with('missing')
        .and_raise(Aws::SQS::Errors::NonExistentQueue.new(nil, nil))
      expect(Process).not_to receive(:daemon)

      expect { cli.run(daemon: true, logfile: '/dev/null', queues: ['missing']) }
        .to raise_error(Shoryuken::Errors::QueueNotFoundError)
    end

    it 'requires the files after it daemonizes' do
      events = []
      allow(Process).to receive(:daemon) { events << :daemon }
      allow_any_instance_of(Shoryuken::EnvironmentLoader).to receive(:load) { events << :load }

      cli.run(daemon: true, logfile: '/dev/null', require: './workers')

      expect(events).to eq(%i[daemon load])
    end

    context 'when eager loading the gem' do
      let(:events) { [] }

      before do
        allow(Process).to receive(:daemon) { events << :daemon }
        allow_any_instance_of(Shoryuken::EnvironmentLoader).to receive(:load) { events << :load }
        allow_any_instance_of(Zeitwerk::Loader).to receive(:eager_load) { events << :eager_load }
        allow(Shoryuken::Launcher).to receive(:new) do
          events << :launcher
          launcher
        end
      end

      it 'eager loads between the application load and the launcher' do
        cli.run({})

        expect(events).to eq(%i[load eager_load launcher])
      end

      it 'eager loads after the fork when a daemon has files to require' do
        cli.run(daemon: true, logfile: '/dev/null', require: './workers')

        expect(events).to eq(%i[daemon load eager_load launcher])
      end

      it 'eager loads before the fork when a daemon has nothing to require' do
        cli.run(daemon: true, logfile: '/dev/null')

        expect(events).to eq(%i[load eager_load daemon launcher])
      end

      it 'stops the start with the original error when the eager load fails' do
        allow_any_instance_of(Zeitwerk::Loader).to receive(:eager_load).and_raise(LoadError, 'broken gem file')

        expect { cli.run({}) }.to raise_error(LoadError, 'broken gem file')
        expect(Shoryuken::Launcher).not_to have_received(:new)
      end
    end

    context 'with a pidfile' do
      let(:dir) { Dir.mktmpdir }
      let(:pidfile) { File.join(dir, 'shoryuken.pid') }

      after { FileUtils.rm_rf(dir) }

      it 'removes the pidfile at exit when it holds the pid of this process' do
        allow(cli).to receive(:at_exit) { |&block| block.call }

        cli.run(pidfile: pidfile)

        expect(File.exist?(pidfile)).to be(false)
      end

      it 'keeps the pidfile at exit when another process wrote its pid to it' do
        allow(cli).to receive(:at_exit) { |&block| File.write(pidfile, "#{Process.pid + 1}\n") && block.call }

        cli.run(pidfile: pidfile)

        expect(File.read(pidfile)).to eq("#{Process.pid + 1}\n")
      end
    end

    context 'when the application traps TERM while it loads' do
      let(:loader) { instance_double('Shoryuken::EnvironmentLoader') }
      let(:app_handler_ran) { [] }

      before do
        allow(Shoryuken::EnvironmentLoader).to receive(:setup_options).and_return(loader)
        allow(loader).to receive(:load) { trap('TERM') { app_handler_ran << true } }
        allow(launcher).to receive(:start) { Process.kill('TERM', Process.pid) }
        allow(cli.logger).to receive(:warn).and_call_original
      end

      it 'restores its handler and shuts down on TERM' do
        Timeout.timeout(5) { expect { cli.run({}) }.to_not raise_error }

        expect(app_handler_ran).to be_empty
        expect(launcher).to have_received(:stop!)
        expect(cli).to have_received(:exit).with(0)
      end

      it 'logs where the replaced handler was defined' do
        messages = []
        allow(cli.logger).to receive(:warn) { |&block| messages << block&.call }

        Timeout.timeout(5) { cli.run({}) }

        expect(messages.grep(/handler was replaced/)).to contain_exactly(
          match(/\ATERM handler was replaced while loading the application \(by #{Regexp.escape(__FILE__)}:\d+\); /)
        )
      end
    end

    context 'when the application traps no signal while it loads' do
      it 'logs no replaced handler warning' do
        messages = []
        allow(cli.logger).to receive(:warn) { |&block| messages << block&.call }

        cli.run({})

        expect(messages).not_to include(match(/handler was replaced/))
      end
    end

    context 'when USR1 arrives' do
      before do
        allow(launcher).to receive(:start) { Process.kill('USR1', Process.pid) }
        allow(launcher).to receive(:stop)
        allow(cli).to receive(:exit).and_raise(SystemExit)
      end

      it 'exits with status 0 after a soft shutdown' do
        allow(launcher).to receive(:failed?).and_return(false)

        expect { cli.run({}) }.to raise_error(SystemExit)
        expect(launcher).to have_received(:stop)
        expect(cli).to have_received(:exit).with(0)
      end

      it 'exits with status 1 when a fatal dispatch error caused the shutdown' do
        allow(launcher).to receive(:failed?).and_return(true)

        expect { cli.run({}) }.to raise_error(SystemExit)
        expect(launcher).to have_received(:stop)
        expect(cli).to have_received(:exit).with(1)
      end
    end

    context 'when the graceful stop of a USR1 raises' do
      before do
        allow(launcher).to receive(:start) { Process.kill('USR1', Process.pid) }
        allow(launcher).to receive(:stop).and_raise('stop failure')
      end

      it 'raises the error on the main thread' do
        Timeout.timeout(5) { expect { cli.run({}) }.to raise_error(RuntimeError, 'stop failure') }
      end
    end

    context 'when TSTP arrives' do
      before do
        allow(launcher).to receive(:start) { Process.kill('TSTP', Process.pid) }
        allow(launcher).to receive(:stop)
        allow(launcher).to receive(:failed?).and_return(false)
        allow(cli).to receive(:exit).and_raise(SystemExit)
      end

      it 'quiets the launcher and runs on until the next signal' do
        allow(launcher).to receive(:quiet) do
          expect(launcher).not_to have_received(:stop)
          Process.kill('USR1', Process.pid)
        end

        Timeout.timeout(5) { expect { cli.run({}) }.to raise_error(SystemExit) }

        expect(launcher).to have_received(:quiet).once
        expect(launcher).to have_received(:stop).once
        expect(cli).to have_received(:exit).with(0).once
      end

      it 'handles a TERM that arrives while the launcher still quiets' do
        release = Queue.new
        quieting = nil
        allow(launcher).to receive(:quiet) do
          quieting = Thread.current
          Process.kill('TERM', Process.pid)
          release.pop
        end

        Timeout.timeout(5) { expect { cli.run({}) }.to raise_error(SystemExit) }
        expect(launcher).to have_received(:stop!)
      ensure
        release.close
        quieting&.join
      end
    end

    context 'when TERM arrives during the graceful stop of a USR1' do
      let(:release) { Queue.new }
      let(:stop_threads) { [] }

      before do
        allow(launcher).to receive(:start) { Process.kill('USR1', Process.pid) }
        allow(launcher).to receive(:stop) do
          stop_threads << Thread.current
          Process.kill('TERM', Process.pid)
          release.pop
        end
      end

      # The graceful stop thread signals the runner when it ends: it must end before the next example runs it
      after do
        release.close
        stop_threads.each(&:join)
      end

      it 'stops at once without waiting for the graceful stop' do
        expect { cli.run({}) }.to_not raise_error
        expect(launcher).to have_received(:stop!)
        expect(cli).to have_received(:exit).with(0)
      end
    end
  end
end
