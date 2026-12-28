# frozen_string_literal: true

module Shoryuken
  # The Hash {Options#sqs_client_receive_message_opts} stores the receive options in.
  #
  # A `default` group written under `groups:` in the YAML config file is named by the Symbol :default after key
  # symbolization, but it is the same group as the String 'default' the options are keyed by. An entry written
  # under the Symbol key is stored under 'default', whenever it is written, so the per-fetch and per-message
  # lookups need no Symbol handling. The default entry is shared with the one
  # {Options#sqs_client_receive_message_opts=} writes and the last write wins; on main the two were separate
  # keys, each invisible to one of the two ways the default group is created.
  class ReceiveMessageOpts < Hash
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
  end
end
