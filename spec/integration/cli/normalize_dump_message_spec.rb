# frozen_string_literal: true

# This spec tests CLI::SQS#normalize_dump_message, which builds the entries
# `shoryuken sqs mv` and `shoryuken sqs requeue` send. A standard queue
# rejects MessageDeduplicationId, so the normalized message carries the
# FIFO-only MessageDeduplicationId and MessageGroupId only for a FIFO target.
#
# It used to always carry both, so moving FIFO messages to a standard queue
# failed for every message.
#
# ElasticMQ accepts MessageGroupId on a standard queue, so the group id drop
# cannot be observed against it and is asserted here.
#
# Lives under spec/integration (not spec/lib) because requiring bin/cli defines
# Shoryuken::CLI, and Shoryuken#server? is `defined?(Shoryuken::CLI)`.

require_relative '../../../bin/cli/base'
require_relative '../../../bin/cli/sqs'

def normalize(attributes, fifo_target)
  message = { message_id: 'm1', body: 'body', attributes: attributes, message_attributes: {} }
  Shoryuken::CLI::SQS.new.normalize_dump_message(message, fifo_target)
end

fifo_attributes = { 'MessageDeduplicationId' => 'd-1', 'MessageGroupId' => 'g1' }

# --- FIFO target: the FIFO-only parameters are sent ---
normalized = normalize(fifo_attributes, true)

assert(normalized.key?(:message_deduplication_id), 'a FIFO target must receive a deduplication id')
assert(normalized[:message_deduplication_id] != 'd-1', 'the deduplication id must be a new one')
assert_equal('g1', normalized[:message_group_id], 'a FIFO target must keep the group id')

# --- standard target: neither FIFO-only parameter is sent ---
normalized = normalize(fifo_attributes, false)

refute(normalized.key?(:message_deduplication_id), 'a standard target must not receive a deduplication id')
refute(normalized.key?(:message_group_id), 'a standard target must not receive a group id')

# --- FIFO target without FIFO attributes: nothing is invented ---
normalized = normalize({}, true)

refute(normalized.key?(:message_deduplication_id), 'a message without a deduplication id must not get one')
