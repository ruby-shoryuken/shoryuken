# frozen_string_literal: true

module Shoryuken
  # The Hash {Options#sqs_client_receive_message_opts} stores the receive options in.
  #
  # A `default` group written under `groups:` in the YAML config file is named by the Symbol :default after key
  # symbolization, but it is the same group as the String 'default' the options are keyed by. An entry written
  # under the Symbol key is stored under 'default', whenever and however it is written - a single write or a bulk
  # one - and `[:default]` answers the default group's entry, so the per-fetch and per-message lookups need no
  # Symbol handling. The default entry is shared with the one {Options#sqs_client_receive_message_opts=}
  # writes and the last write wins; before 8.0 the two were separate keys, each invisible to one of the two ways
  # the default group is created.
  class ReceiveMessageOpts < Hash
    # Answers the default group's entry for a read of the Symbol :default key, which no entry is stored under
    def initialize
      super()
      set_default_proc
    end

    # Stores the value under the String 'default' key when it is written under the Symbol :default key
    #
    # @param key [String, Symbol] the name of the group or queue the options are for
    # @param value [Hash] the receive options
    # @return [Hash] the value
    def []=(key, value)
      super(key == :default ? 'default' : key, value)
    end

    # Stores the value under the String 'default' key when it is written under the Symbol :default key
    #
    # @param key [String, Symbol] the name of the group or queue the options are for
    # @param value [Hash] the receive options
    # @return [Hash] the value
    def store(key, value)
      self[key] = value
    end

    # Merges the entries of the given hashes in, storing one written under the Symbol :default key under 'default'
    #
    # @param others [Array<Hash>] the hashes to merge in, the later ones winning
    # @yieldparam key [Object] the name of a key both hashes have, 'default' for the Symbol :default
    # @yieldparam old [Hash] the value this Hash had for it
    # @yieldparam new [Hash] the value the merged hash has for it
    # @return [ReceiveMessageOpts] self
    def merge!(*others, &block)
      super(*others.map { |other| translate_default_key(other) }, &block)
    end
    alias update merge!

    # Replaces the entries with `other`, storing an entry written under the Symbol :default key under 'default'
    #
    # @param other [Hash] the entries to replace the current ones with
    # @return [ReceiveMessageOpts] self
    def replace(other)
      super(translate_default_key(other))
      # Hash#replace drops the default proc
      set_default_proc
      self
    end

    private

    # Lets a read of the Symbol :default key answer the default group's entry without costing the hot reads,
    # which go through Hash#fetch and never reach the default proc
    def set_default_proc
      self.default_proc = proc { |opts, key| opts['default'] if key == :default }
    end

    # Returns the entries with the Symbol :default key turned into 'default', the last one winning when both are
    # there. Runs before the write, so that Hash sees one key and calls a merge block for it.
    #
    # @param entries [Hash] the entries of a bulk write
    # @return [Hash] a copy with the translated key
    def translate_default_key(entries)
      entries.to_hash.transform_keys { |key| key == :default ? 'default' : key }
    end
  end
end
