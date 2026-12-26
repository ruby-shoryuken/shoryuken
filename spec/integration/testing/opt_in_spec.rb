# frozen_string_literal: true

# This spec tests that an application gets Shoryuken::Testing only by requiring
# shoryuken/testing: neither shoryuken nor eager loading brings it in, and the
# require itself leaves the worker executor and the SQS client as they are and
# loads no test framework.

require 'zeitwerk'

Zeitwerk::Loader.eager_load_all
refute(Shoryuken.const_defined?(:Testing), 'Shoryuken::Testing is defined without its require')

script = <<~RUBY
  require 'shoryuken/testing'

  Shoryuken::Testing.message('body')
  print [Shoryuken.worker_executor, defined?(RSpec), defined?(Minitest)].inspect
RUBY

output, status = Open3.capture2e(RbConfig.ruby, '-w', '-e', script)

assert(status.success?, output)
assert_equal('[Shoryuken::Worker::DefaultExecutor, nil, nil]', output)

sqs_client = Aws::SQS::Client.new(stub_responses: true)
Shoryuken.sqs_client = sqs_client
require 'shoryuken/testing'

assert(Shoryuken.sqs_client.equal?(sqs_client), 'The require replaced the SQS client')
assert_equal([], sqs_client.api_requests)
