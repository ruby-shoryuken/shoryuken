# frozen_string_literal: true

# This spec tests CLI::SQS#normalize_dump_message, which builds the entries
# `shoryuken sqs mv` and `shoryuken sqs requeue` send. A standard queue
# rejects MessageDeduplicationId, so the normalized message carries a new
# deduplication id only for a FIFO target; it always keeps the message's
# MessageGroupId.
#
# It used to always send a new deduplication id for a message dumped from a
# FIFO queue, so moving FIFO messages to a standard queue failed for every
# message.

require_relative '../../../bin/cli/base'
require_relative '../../../bin/cli/sqs'

def normalize(attributes, fifo_target)
  message = { message_id: 'm1', body: 'body', attributes: attributes, message_attributes: {} }
  Shoryuken::CLI::SQS.new.normalize_dump_message(message, fifo_target)
end

fifo_attributes = { 'MessageDeduplicationId' => 'd-1', 'MessageGroupId' => 'g1' }

# --- FIFO target: a new deduplication id and the group id ---
normalized = normalize(fifo_attributes, true)

assert(normalized[:message_deduplication_id], 'a FIFO target must receive a deduplication id')
assert(normalized[:message_deduplication_id] != 'd-1', 'the deduplication id must be a new one')
assert_equal('g1', normalized[:message_group_id], 'a FIFO target must keep the group id')

# --- standard target: no deduplication id, the group id kept ---
normalized = normalize(fifo_attributes, false)

refute(normalized[:message_deduplication_id], 'a standard target must not receive a deduplication id')
assert_equal('g1', normalized[:message_group_id], 'a standard target must keep the group id')

# --- FIFO target without FIFO attributes: nothing is invented ---
normalized = normalize({}, true)

refute(normalized[:message_deduplication_id], 'a message without a deduplication id must not get one')
