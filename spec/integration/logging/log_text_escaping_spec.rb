# frozen_string_literal: true

# This spec tests that text taken from a message is written to the log as one line.
#
# - A job class name or a CurrentAttributes restore failure with a newline and an escape code appears escaped
#   in its log line
# - A job class name longer than 200 characters is cut and the cut is marked with `...`
# - A job class name with non-ASCII characters is written as it is

setup_sqs
setup_active_job

require 'active_support/current_attributes'
require 'shoryuken/active_job/current_attributes'

QUEUE = DT.queue

create_test_queue(QUEUE)

Shoryuken.add_group('default', 1)
Shoryuken.add_queue(QUEUE, 1, 'default')
Shoryuken.register_worker(QUEUE, Shoryuken::ActiveJob::JobWrapper)

class EscapingCurrent < ActiveSupport::CurrentAttributes
  attribute :user_id
end

Shoryuken::ActiveJob::CurrentAttributes.persist(EscapingCurrent)

log = StringIO.new
logger = Logger.new(log)
logger.level = Logger::DEBUG
logger.formatter = Shoryuken::Logging::Pretty.new
Shoryuken.logger = logger

def send_job(body)
  Shoryuken::Client.queues(QUEUE).send_message(message_body: body.to_json)
end

send_job('job_class' => "TextJob\nsecond\e")
send_job('job_class' => 'x' * 300)
send_job('job_class' => 'ŻółwJob')
send_job('job_class' => 'CattrJob', 'cattr' => { '_aj_serialized' => "Ghost\nsecond\e" })

poll_queues_until(timeout: 30) { log.string.scan('Processor failed:').size >= 4 }

# The text after the injected newline never starts a log line of its own: every line that carries it carries
# it escaped.
carried = log.string.lines.select { |line| line.include?('second') }
assert(carried.any?, 'expected the injected text in the log')
carried.each { |line| assert_includes(line, '\\nsecond\\e') }

assert_includes(log.string, 'ActiveJob/TextJob\\nsecond\\e/')
assert_includes(log.string, 'Serializer Ghost\\nsecond\\e is not known')

assert_includes(log.string, "ActiveJob/#{'x' * 190}...")
refute(log.string.include?('x' * 191), 'the long job class was not cut')

assert_includes(log.string, 'ActiveJob/ŻółwJob/')

delete_test_queue(QUEUE)
