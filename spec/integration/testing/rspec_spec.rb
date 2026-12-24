# frozen_string_literal: true

# This spec tests Shoryuken::Testing in an RSpec suite: a worker runs through
# the global and its own server middleware, the message tells whether it was
# deleted or when it is retried, and a delayed job is returned with its delay.
#
# The configured SQS client points to a closed port, so a real request fails
# the example.

require 'shoryuken/testing'

class AuditMiddleware
  def call(worker, queue, _sqs_msg, body)
    DT[:audit] << [worker.class.name, queue, body['to']]
    yield
  end
end

class OptOutMiddleware
  def call(_worker, _queue, _sqs_msg, body)
    yield unless body['opted_out']
  end
end

class WelcomeWorker
  include Shoryuken::Worker

  shoryuken_options queue: 'welcome', auto_delete: true, body_parser: :json, retry_intervals: [60, 300]

  server_middleware do |chain|
    chain.add AuditMiddleware
    chain.add OptOutMiddleware
  end

  def perform(sqs_msg, body)
    raise 'mail server is down' if body['to'] == 'down@example.com'

    DT[:sent] << [body['to'], sqs_msg.message_attributes['Locale']&.string_value]
    self.class.perform_in(600, body.merge('reminder' => true))
  end
end

RSpec.describe WelcomeWorker do
  before do
    Shoryuken.sqs_client = Aws::SQS::Client.new(
      stub_responses: false,
      region: 'us-east-1',
      endpoint: 'http://localhost:1',
      access_key_id: 'fake',
      secret_access_key: 'fake',
      retry_limit: 0
    )
    DT.clear
  end

  it 'sends the mail, deletes the message and schedules a reminder' do
    message = Shoryuken::Testing.message(
      { 'to' => 'a@example.com' },
      message_attributes: { 'Locale' => { string_value: 'pl', data_type: 'String' } }
    )

    jobs = Shoryuken::Testing.enqueued { Shoryuken::Testing.process(described_class, message) }

    expect(DT[:audit]).to eq([['WelcomeWorker', 'welcome', 'a@example.com']])
    expect(DT[:sent]).to eq([['a@example.com', 'pl']])
    expect(message).to be_deleted
    expect(jobs).to contain_exactly(
      include(
        queue: 'welcome',
        message_body: '{"to":"a@example.com","reminder":true}',
        delay_seconds: 600
      )
    )
  end

  it 'does not send the mail when a middleware halts the chain' do
    Shoryuken::Testing.process(
      described_class,
      Shoryuken::Testing.message({ 'to' => 'b@example.com', 'opted_out' => true })
    )

    expect(DT[:audit].size).to eq(1)
    expect(DT[:sent]).to be_empty
  end

  it 'retries a failed second delivery after 300 seconds' do
    message = Shoryuken::Testing.message({ 'to' => 'down@example.com' }, receive_count: 2)

    Shoryuken::Testing.process(described_class, message)

    expect(message).not_to be_deleted
    expect(message.visibility_timeout).to eq(300)
  end

  it 'reaches the configured client outside the helpers' do
    expect { described_class.perform_async({ 'to' => 'c@example.com' }) }
      .to raise_error(Seahorse::Client::NetworkingError)
  end
end
