# frozen_string_literal: true

# This spec tests that a process which requires only 'shoryuken' already has Digest::SHA256
# loaded. Sending FIFO messages hashes the body with Digest::SHA256 (Queue#send_message and
# the Active Job adapter), so the class must be ready before worker threads start.
#
# It used to leave digest/sha2 unloaded: the AWS SDK requires only 'digest', so the first
# concurrent FIFO sends loaded Digest::SHA256 lazily and raced on JRuby.

def write_probe(dir)
  File.join(dir, 'probe.rb').tap do |script|
    File.write(script, <<~RUBY)
      require 'shoryuken'
      puts(Digest.const_defined?(:SHA256, false) ? 'preloaded' : 'lazy')
    RUBY
  end
end

dir = Dir.mktmpdir
begin
  status, output = run_ruby_script_until_exit(write_probe(dir), env: { 'RUBYOPT' => '-rbundler/setup' })

  assert(status.success?, output)
  assert_includes(output, 'preloaded')
ensure
  FileUtils.remove_entry(dir)
end
