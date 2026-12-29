# frozen_string_literal: true

require 'time'
require 'logger'
require_relative 'logging/base'
require_relative 'logging/pretty'
require_relative 'logging/without_timestamp'

module Shoryuken
  # Provides logging functionality for Shoryuken.
  # Manages the global logger instance and fiber-local context.
  module Logging
    # Maximum number of characters of message-controlled text a log line carries
    MAX_LOG_TEXT_LENGTH = 200

    # Control characters and line separators that could split a log line
    LOG_TEXT_CONTROL_CHARS = /[\u0000-\u001F\u007F-\u009F\u2028\u2029]/

    # The same characters as they can appear in ASCII-only text; the non-ASCII ranges of the full
    # regex force a multi-byte scan even for an ASCII-only string
    ASCII_LOG_TEXT_CONTROL_CHARS = /[\x00-\x1F\x7F]/

    private_constant :MAX_LOG_TEXT_LENGTH, :LOG_TEXT_CONTROL_CHARS, :ASCII_LOG_TEXT_CONTROL_CHARS

    class << self
      # Escapes control characters and limits the length of text taken from a message before it reaches the log,
      # so that one message cannot write several log lines or grow one without bound. Non-ASCII text stays
      # readable: valid UTF-8 is kept as it is, text in another encoding is converted to UTF-8.
      #
      # @param text [Object] the value to log
      # @return [String] the text with control characters escaped, cut to the maximum length and marked with `...`
      #   when it was longer
      def sanitize_log_text(text)
        text = text.to_s
        # ascii_only? first: a plain worker name reaches this as US-ASCII; only other or invalid bytes
        # need the re-encode
        unless text.ascii_only? || text.encoding == Encoding::UTF_8 && text.valid_encoding?
          text =
            if [Encoding::UTF_8, Encoding::BINARY, Encoding::US_ASCII].include?(text.encoding)
              # relabel, not convert: BINARY and US-ASCII text often already holds UTF-8 bytes,
              # US-ASCII under LANG=C
              text.dup.force_encoding(Encoding::UTF_8)
            else
              begin
                text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '?')
              rescue Encoding::ConverterNotFoundError
                # UTF-7 has no transcoder, so encode raises instead of converting
                text.dup.force_encoding(Encoding::UTF_8)
              end
            end
          # encode can return invalid UTF-8, for example from CESU-8
          text = text.scrub('?')
        end

        # Cut before escaping: escaping expands each control character, so cutting after could split an escape
        text = "#{text[0, MAX_LOG_TEXT_LENGTH]}..." if text.length > MAX_LOG_TEXT_LENGTH
        return text unless text.match?(text.ascii_only? ? ASCII_LOG_TEXT_CONTROL_CHARS : LOG_TEXT_CONTROL_CHARS)

        text.gsub(LOG_TEXT_CONTROL_CHARS) { |char| char.dump[1..-2] }
      end
    end

    # Executes a block with a fiber-local logging context.
    # Uses Fiber storage (Ruby 3.2+) for proper isolation in async environments.
    #
    # @param msg [String] the context message to set
    # @yield the block to execute within the context
    # @return [Object] the result of the block
    def self.with_context(msg)
      previous = context_storage[:shoryuken_context]
      context_storage[:shoryuken_context] = msg
      yield
    ensure
      context_storage[:shoryuken_context] = previous
    end

    # Returns the current logging context value
    #
    # @return [String, nil] the current context or nil if not set
    def self.current_context
      context_storage[:shoryuken_context]
    end

    # Returns the Fiber class for fiber-local context storage.
    # Uses Fiber[] and Fiber[]= (Ruby 3.2+) for proper isolation in async environments.
    #
    # @return [Class] the Fiber class
    def self.context_storage
      Fiber
    end

    # Initializes a new logger instance
    #
    # @param log_target [IO, String] the logging target (file path or IO object)
    # @return [Logger] the initialized logger
    def self.initialize_logger(log_target = STDOUT)
      @logger = Logger.new(log_target)
      @logger.level = Logger::INFO
      @logger.formatter = Pretty.new
      @logger
    end

    # Returns the current logger instance, initializing if needed
    #
    # @return [Logger] the logger instance
    def self.logger
      @logger ||= initialize_logger
    end

    # Sets the logger instance
    #
    # @param log [Logger, nil] the logger to use, or nil for null logger
    # @return [Logger] the logger instance
    def self.logger=(log)
      @logger = log || Logger.new('/dev/null')
    end
  end
end
