# frozen_string_literal: true

module Shoryuken
  module CLI
    # Base class for CLI commands providing common helper methods.
    class Base < Thor
      check_unknown_options!

      class << self
        # Makes Thor exit with status 1 on an unknown command, an unknown option or a wrong number of arguments
        #
        # @return [Boolean] true
        def exit_on_failure?
          true
        end
      end

      no_commands do
        # Prints entries as a formatted table
        #
        # @param entries [Array<Array>] rows to print as a table
        # @return [void]
        def print_table(entries)
          column_sizes = print_columns_size(entries)

          entries.map do |entry|
            puts entry.map.with_index { |e, i| print_format_column(e, column_sizes[i]) }.join
          end
        end

        # Calculates the maximum width for each column
        #
        # @param entries [Array<Array>] the table rows
        # @return [Hash<Integer, Integer>] column index to max width mapping
        def print_columns_size(entries)
          column_sizes = Hash.new(0)

          entries.each do |entry|
            entry.each_with_index do |e, i|
              e = e.to_s
              column_sizes[i] = e.size if column_sizes[i] < e.size
            end
          end

          column_sizes
        end

        # Formats a column value with padding
        #
        # @param column [Object] the column value to format
        # @param size [Integer] the target width
        # @return [String] the formatted column
        def print_format_column(column, size)
          size_with_padding = size + 4
          column.to_s.ljust(size_with_padding)
        end

        # Prints a failure message to stderr and optionally exits
        #
        # @param msg [String] the failure message
        # @param quit [Boolean] whether to exit the program
        # @return [void]
        def fail_task(msg, quit: true)
          say_failure "[FAIL] #{msg}"
          exit(1) if quit
        end
      end

      private

      # Prints a message to stderr, in red only when stderr is a terminal. Thor's set_color checks stdout instead.
      #
      # @param msg [String] the message
      # @return [void]
      def say_failure(msg)
        colour = $stderr.tty? && ENV['TERM'] != 'dumb' && ENV['NO_COLOR'].to_s.empty?
        $stderr.puts(colour ? "\e[31m#{msg}\e[0m" : msg)
      end
    end
  end
end
