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
      expect(Process).to receive(:daemon)
      cli.run(daemon: true, logfile: '/dev/null')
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

    context 'when USR1 arrives after the graceful stop of a TSTP has ended' do
      before do
        allow(launcher).to receive(:start) { Process.kill('TSTP', Process.pid) }
        allow(launcher).to receive(:stop) do
          graceful = Thread.current
          Thread.new do
            graceful.join
            Process.kill('USR1', Process.pid)
          end
        end
        allow(launcher).to receive(:failed?).and_return(false)
        allow(cli).to receive(:exit).and_raise(SystemExit)
      end

      it 'exits with status 0' do
        Timeout.timeout(5) { expect { cli.run({}) }.to raise_error(SystemExit) }
        expect(launcher).to have_received(:stop).once
        expect(cli).to have_received(:exit).with(0)
      end
    end

    context 'when the graceful stop of a TSTP raises' do
      before do
        allow(launcher).to receive(:start) { Process.kill('TSTP', Process.pid) }
        allow(launcher).to receive(:stop).and_raise('stop failure')
      end

      it 'raises the error on the main thread' do
        Timeout.timeout(5) { expect { cli.run({}) }.to raise_error(RuntimeError, 'stop failure') }
      end
    end

    context 'when TERM arrives during the graceful stop of a TSTP' do
      let(:release) { Queue.new }
      let(:stop_threads) { [] }

      before do
        allow(launcher).to receive(:start) { Process.kill('TSTP', Process.pid) }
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

  describe '#daemonize' do
    it 'calls Process.daemon' do
      args = { daemon: true, logfile: '/dev/null' }
      expect(Process).to receive(:daemon).with(true, true)
      cli.send(:daemonize, args)
    end
  end
end
