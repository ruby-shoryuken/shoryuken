# frozen_string_literal: true

RSpec.describe Shoryuken::InlineMessage do
  let(:body) { '{"message": "test"}' }
  let(:attributes) { { 'SentTimestamp' => '1234567890' } }
  let(:md5_of_body) { 'abc123def456' }
  let(:md5_of_message_attributes) { 'def456abc123' }
  let(:message_attributes) { { 'CustomAttribute' => { string_value: 'value', data_type: 'String' } } }
  let(:message_id) { 'msg-12345' }
  let(:receipt_handle) { 'receipt-handle-12345' }
  let(:delete) { nil }
  let(:queue_name) { 'test-queue' }

  describe '#new' do
    context 'with positional arguments' do
      subject do
        described_class.new(
          body: body,
          attributes: attributes,
          md5_of_body: md5_of_body,
          md5_of_message_attributes: md5_of_message_attributes,
          message_attributes: message_attributes,
          message_id: message_id,
          receipt_handle: receipt_handle,
          delete: delete,
          queue_name: queue_name
        )
      end

      it 'initializes with all attributes' do
        expect(subject.body).to eq(body)
        expect(subject.attributes).to eq(attributes)
        expect(subject.md5_of_body).to eq(md5_of_body)
        expect(subject.md5_of_message_attributes).to eq(md5_of_message_attributes)
        expect(subject.message_attributes).to eq(message_attributes)
        expect(subject.message_id).to eq(message_id)
        expect(subject.receipt_handle).to eq(receipt_handle)
        expect(subject.delete).to eq(delete)
        expect(subject.queue_name).to eq(queue_name)
      end
    end

    context 'with keyword arguments' do
      subject do
        described_class.new(
          body: body,
          attributes: attributes,
          md5_of_body: md5_of_body,
          md5_of_message_attributes: md5_of_message_attributes,
          message_attributes: message_attributes,
          message_id: message_id,
          receipt_handle: receipt_handle,
          delete: delete,
          queue_name: queue_name
        )
      end

      it 'initializes with all attributes' do
        expect(subject.body).to eq(body)
        expect(subject.attributes).to eq(attributes)
        expect(subject.md5_of_body).to eq(md5_of_body)
        expect(subject.md5_of_message_attributes).to eq(md5_of_message_attributes)
        expect(subject.message_attributes).to eq(message_attributes)
        expect(subject.message_id).to eq(message_id)
        expect(subject.receipt_handle).to eq(receipt_handle)
        expect(subject.delete).to eq(delete)
        expect(subject.queue_name).to eq(queue_name)
      end
    end

    context 'with nil values' do
      subject do
        described_class.new(
          body: body,
          attributes: nil,
          md5_of_body: nil,
          md5_of_message_attributes: nil,
          message_attributes: message_attributes,
          message_id: nil,
          receipt_handle: nil,
          delete: nil,
          queue_name: queue_name
        )
      end

      it 'handles nil values correctly' do
        expect(subject.body).to eq(body)
        expect(subject.attributes).to be_nil
        expect(subject.md5_of_body).to be_nil
        expect(subject.md5_of_message_attributes).to be_nil
        expect(subject.message_attributes).to eq(message_attributes)
        expect(subject.message_id).to be_nil
        expect(subject.receipt_handle).to be_nil
        expect(subject.delete).to be_nil
        expect(subject.queue_name).to eq(queue_name)
      end
    end

    context 'with minimal required attributes' do
      subject { described_class.new(body: body, queue_name: queue_name) }

      it 'initializes with only required attributes' do
        expect(subject.body).to eq(body)
        expect(subject.queue_name).to eq(queue_name)
        expect(subject.attributes).to be_nil
        expect(subject.md5_of_body).to be_nil
        expect(subject.md5_of_message_attributes).to be_nil
        expect(subject.message_attributes).to be_nil
        expect(subject.message_id).to be_nil
        expect(subject.receipt_handle).to be_nil
        expect(subject.delete).to be_nil
      end
    end
  end

  describe 'attribute accessors' do
    subject do
      described_class.new(
        body: body,
        attributes: attributes,
        md5_of_body: md5_of_body,
        md5_of_message_attributes: md5_of_message_attributes,
        message_attributes: message_attributes,
        message_id: message_id,
        receipt_handle: receipt_handle,
        delete: delete,
        queue_name: queue_name
      )
    end

    it 'provides read access to all attributes' do
      expect(subject.body).to eq(body)
      expect(subject.attributes).to eq(attributes)
      expect(subject.md5_of_body).to eq(md5_of_body)
      expect(subject.md5_of_message_attributes).to eq(md5_of_message_attributes)
      expect(subject.message_attributes).to eq(message_attributes)
      expect(subject.message_id).to eq(message_id)
      expect(subject.receipt_handle).to eq(receipt_handle)
      expect(subject.delete).to eq(delete)
      expect(subject.queue_name).to eq(queue_name)
    end

    it 'provides write access to all attributes' do
      new_body = '{"updated": "message"}'
      new_queue_name = 'updated-queue'

      subject.body = new_body
      subject.queue_name = new_queue_name

      expect(subject.body).to eq(new_body)
      expect(subject.queue_name).to eq(new_queue_name)
    end
  end

  describe 'struct behavior' do
    subject { described_class.new(body: body, queue_name: queue_name) }

    it 'behaves like a struct' do
      expect(subject).to be_a(Struct)
      expect(subject.class.superclass).to eq(Struct)
    end

    it 'supports array-like access' do
      expect(subject[0]).to eq(body)  # body is first attribute
      expect(subject[-1]).to eq(queue_name)  # queue_name is last attribute
    end

    it 'supports enumeration' do
      values = subject.to_a
      expect(values.first).to eq(body)
      expect(values.last).to eq(queue_name)
      expect(values.length).to eq(9)  # 9 attributes total
    end

    it 'supports hash conversion' do
      hash = subject.to_h
      expect(hash[:body]).to eq(body)
      expect(hash[:queue_name]).to eq(queue_name)
      expect(hash.keys).to contain_exactly(
        :body, :attributes, :md5_of_body, :md5_of_message_attributes,
        :message_attributes, :message_id, :receipt_handle, :delete, :queue_name
      )
    end
  end

  describe 'equality' do
    let(:message1) { described_class.new(body: body, queue_name: queue_name) }
    let(:message2) { described_class.new(body: body, queue_name: queue_name) }
    let(:message3) { described_class.new(body: 'different', queue_name: queue_name) }

    it 'compares messages by attribute values' do
      expect(message1).to eq(message2)
      expect(message1).not_to eq(message3)
    end
  end

  describe '#last_receive?' do
    it 'returns false' do
      expect(described_class.new(body: body, queue_name: queue_name).last_receive?).to be(false)
    end
  end

  describe '#change_visibility' do
    it 'returns nil' do
      expect(described_class.new(body: body, queue_name: queue_name).change_visibility(visibility_timeout: 0)).to be_nil
    end
  end

  describe '#visibility_timeout=' do
    it 'does nothing' do
      message = described_class.new(body: body, queue_name: queue_name)

      expect { message.visibility_timeout = 0 }.not_to raise_error
    end
  end

  describe 'queue_url, client and data' do
    subject { described_class.new(body: body, queue_name: queue_name) }

    it 'return nil' do
      expect(subject.queue_url).to be_nil
      expect(subject.client).to be_nil
      expect(subject.data).to be_nil
    end

    it 'keep the values set through their writers' do
      subject.queue_url = 'https://sqs.example.com/q'
      subject.client = :client
      subject.data = :data

      expect(subject.queue_url).to eq('https://sqs.example.com/q')
      expect(subject.client).to eq(:client)
      expect(subject.data).to eq(:data)
    end
  end

  describe '#delete' do
    it 'returns the stored value, so the delete= writer is not silently broken' do
      message = described_class.new(body: body, queue_name: queue_name)
      expect(message.delete).to be_nil

      message.delete = 'done'
      expect(message.delete).to eq('done')
    end
  end

  describe 'Message interface' do
    # InlineMessage may answer more than Message (the Struct writers); Message must never gain a public method
    # that InlineMessage lacks, or a worker written for SQS messages breaks under the inline executor.
    it 'answers every public Shoryuken::Message method' do
      missing = Shoryuken::Message.public_instance_methods(false) - described_class.public_instance_methods(false)

      expect(missing).to eq([])
    end
  end
end
