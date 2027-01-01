# frozen_string_literal: true

require 'date'
require 'securerandom'

module Shoryuken
  module CLI
    # SQS command line interface for queue management operations.
    # Provides commands for listing, creating, deleting, moving, and dumping queue messages.
    class SQS < Base
      # Maximum batch size in bytes for SQS batch operations
      # @see https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/quotas-messages.html
      MAX_BATCH_SIZE = 1024 * 1024

      # Long-poll wait (seconds) used when draining a queue in receive_batches, so a
      # short-poll empty batch doesn't end dump/mv prematurely.
      RECEIVE_BATCHES_WAIT_SECONDS = 1

      # Number of consecutive empty long-poll batches before receive_batches concludes
      # the queue is drained.
      RECEIVE_BATCHES_MAX_EMPTY_BATCHES = 3

      namespace :sqs
      class_option :endpoint, aliases: '-e', type: :string, default: ENV['SHORYUKEN_SQS_ENDPOINT'], desc: 'Endpoint URL'
      class_option :config, aliases: '-C', type: :string, desc: 'Path to config file whose aws options build the client'

      class << self
        protected

        # Fails when class options come before the command (`sqs -e URL ls`)
        #
        # @param argv [Array<String>] the arguments after `sqs`
        # @return [void]
        # @raise [Error] when a known command follows the leading class options
        def dispatch(argv)
          return super(argv.drop(1)) if argv.first == '--'
          return super unless argv.first&.start_with?('-') && !help_switch?(argv.first)

          leading = []
          switches = class_options.flat_map { |option| ["--#{dashed(option)}", *option.aliases] }

          while argv.first&.start_with?('-')
            arg = argv.shift
            switch = arg.split('=').first

            return help(argv) if help_switch?(arg)
            raise Error, "Unknown switches #{switch.inspect}" unless switches.include?(switch)

            leading << arg
            next if arg.include?('=')
            # Thor took `sqs -e` for `sqs -e endpoint`
            return print_commands if argv.empty?

            leading << argv.shift
          end

          return print_commands if argv.empty?

          find_command(argv.first)

          raise Error, "Options must follow the command: shoryuken sqs #{(argv + leading).join(' ')}"
        end
      end

      # Converts a received message to a hash for the dump file, with Binary attribute values in base64
      #
      # @param message [Aws::SQS::Types::Message] the received message
      # @return [Hash] the message hash
      def dump_message(message)
        message.to_h.tap do |hash|
          hash[:message_attributes]&.each_value do |value|
            next unless value[:binary_value]

            value[:binary_value] = [value[:binary_value]].pack('m0')
            value[:binary_value_encoding] = 'base64'
          end
        end
      end

      # Normalizes a dump message for requeuing
      #
      # @param message [Hash] the dumped message hash
      # @param fifo_target [Boolean] whether the target queue is FIFO
      # @return [Hash] the normalized message
      def normalize_dump_message(message, fifo_target)
        # symbolize_keys is needed for keeping it compatible with `requeue`
        attributes = message[:attributes].transform_keys(&:to_sym)

        # See https://docs.aws.amazon.com/AWSSimpleQueueService/latest/APIReference/API_MessageAttributeValue.html
        # The `string_list_values` and `binary_list_values` are not implemented. Reserved for future use.
        message_attributes = message[:message_attributes].each_with_object({}) do |(k, v), result|
          result[k] = v.slice(:data_type, :string_value, :binary_value)
          # Dumps written before binary_value_encoding hold the raw value
          result[k][:binary_value] = v[:binary_value].unpack1('m0') if v[:binary_value_encoding] == 'base64'
        end

        {
          id: message[:message_id],
          message_body: message[:body],
          message_attributes: message_attributes,
          # A standard queue rejects MessageDeduplicationId. A FIFO target gets a new id because SQS
          # drops a FIFO message whose deduplication id it saw in the last 5 minutes
          message_deduplication_id: (SecureRandom.uuid if fifo_target && attributes[:MessageDeduplicationId]),
          message_group_id: attributes[:MessageGroupId]
        }
      end

      # Returns the SQS client options: the aws options of the config file, with the endpoint option on top
      #
      # @return [Hash] the client options hash
      def client_options
        endpoint = options[:endpoint]
        config_aws_options.to_h.dup.tap do |hash|
          hash[:endpoint] = endpoint unless endpoint.to_s.empty?
        end
      end

      # Returns the aws options of the config file given with --config, else of config/shoryuken.yml when it exists
      #
      # @return [Hash] the aws options
      def config_aws_options
        return Shoryuken.shoryuken_options.aws_options unless (path = options[:config])

        aws = Shoryuken::EnvironmentLoader.read_config_file(path)[:aws] || {}
        fail_task "The aws section of #{path} must be a mapping" unless aws.is_a?(Hash)

        aws
      rescue Shoryuken::Errors::InvalidConfigurationError => e
        fail_task e.message
      rescue StandardError, SyntaxError => e
        fail_task "Could not read the config file #{path}: #{e.class}: #{e.message.lines.first&.chomp}"
      end

      # Returns the SQS client instance
      #
      # @return [Aws::SQS::Client] the SQS client
      def sqs
        @_sqs ||= Aws::SQS::Client.new(client_options)
      end

      # Finds the URL for a queue by name
      #
      # @param queue_name [String] the queue name
      # @return [String] the queue URL
      def find_queue_url(queue_name)
        sqs.get_queue_url(queue_name: queue_name).queue_url
      rescue Aws::SQS::Errors::NonExistentQueue, Aws::SQS::Errors::QueueDoesNotExist
        fail_task "The specified queue #{queue_name} does not exist"
      end

      # Batch deletes messages from a queue
      #
      # @param url [String] the queue URL
      # @param messages [Array<Aws::SQS::Types::Message>] the messages to delete
      # @return [Array<Aws::SQS::Types::BatchResultErrorEntry>] the entries SQS did not delete
      def batch_delete(url, messages)
        messages.to_a.flatten.each_slice(10).flat_map do |batch|
          failed = sqs.delete_message_batch(
            queue_url: url,
            entries: batch.map { |message| { id: message.message_id, receipt_handle: message.receipt_handle } }
          ).failed

          failed.each do |failure|
            say(
              "Could not delete #{failure.id}, code: #{failure.code}, message: #{failure.message}, " \
              "sender_fault: #{failure.sender_fault}",
              :yellow
            )
          end
        end
      end

      # Makes messages visible again in a queue, warning about the ones SQS did not release
      #
      # @param url [String] the queue URL
      # @param messages [Array<Aws::SQS::Types::Message>] the received messages to release
      # @return [void]
      def batch_release(url, messages)
        messages.each_slice(10) do |batch|
          failed = sqs.change_message_visibility_batch(
            queue_url: url,
            entries: batch.map do |message|
              { id: message.message_id, receipt_handle: message.receipt_handle, visibility_timeout: 0 }
            end
          ).failed

          failed.each do |failure|
            say "Could not release #{failure.id}, code: #{failure.code}, message: #{failure.message}", :yellow
          end
        end
      rescue *request_errors => e
        say "Could not release the messages that were not moved: #{request_error(e)}", :yellow
      end

      # Returns the errors of a whole SQS request (after the SDK retries) that stop mv and requeue with a [FAIL] line
      #
      # @return [Array<Class>] the error classes
      def request_errors
        [Aws::SQS::Errors::ServiceError, Seahorse::Client::NetworkingError]
      end

      # Describes an error of a whole SQS request for a [FAIL] line
      #
      # @param error [StandardError] the error
      # @return [String] the error message and class
      def request_error(error)
        "#{error.message} (#{error.class})"
      end

      # Batch sends messages to a queue
      #
      # @param url [String] the queue URL
      # @param messages [Array<Hash>] the messages to send
      # @param max_batch_size [Integer] maximum messages per batch
      # @yield [Array<Hash>, Array<Aws::SQS::Types::BatchResultErrorEntry>] each sent batch and its rejected entries
      # @return [Array<Aws::SQS::Types::BatchResultErrorEntry>] the entries SQS did not accept
      def batch_send(url, messages, max_batch_size = 10, &block)
        fifo_target = fifo_queue?(url)
        messages = messages.to_a.flatten.map { |message| normalize_dump_message(message, fifo_target) }
        batch_send_normalized_messages url, messages, max_batch_size, &block
      end

      # Batch sends normalized messages to a queue
      #
      # @param url [String] the queue URL
      # @param messages [Array<Hash>] the normalized messages
      # @param max_batch_size [Integer] maximum messages per batch
      # @yield [Array<Hash>, Array<Aws::SQS::Types::BatchResultErrorEntry>] each sent batch and its rejected entries
      # @return [Array<Aws::SQS::Types::BatchResultErrorEntry>] the entries SQS did not accept
      def batch_send_normalized_messages(url, messages, max_batch_size)
        failed = []

        # Repeatedly take the longest prefix of messages such that
        # 1. The number of messages is less than or equal to max_batch_size
        # 2. The total message payload size is less than or equal to the
        #    batch payload limit
        while messages.size.positive?
          batch_size = max_batch_size
          loop do
            batch = messages.take batch_size

            unless batch.size == 1 || batch_payload_size(batch) <= MAX_BATCH_SIZE
              batch_size = batch.size - 1
              next
            end

            batch_failed = sqs.send_message_batch(queue_url: url, entries: batch).failed
            batch_failed.each do |failure|
              say "Could not requeue #{failure.id}, code: #{failure.code}", :yellow
            end
            failed.concat(batch_failed)
            messages = messages.drop batch.size
            yield batch, batch_failed if block_given?
            break
          end
        end

        failed
      end

      # Calculates the total payload size of a batch
      #
      # @param messages [Array<Hash>] the messages
      # @return [Integer] total size in bytes
      def batch_payload_size(messages)
        messages.sum(&method(:message_size))
      end

      # Calculates the size of a single message
      #
      # @param message [Hash] the message
      # @return [Integer] size in bytes
      def message_size(message)
        attribute_size = (message[:message_attributes] || []).sum do |name, value|
          name_size = name.to_s.bytesize
          data_type_size = value[:data_type].bytesize
          value_size = if value[:string_value]
                         value[:string_value].bytesize
                       elsif value[:binary_value]
                         value[:binary_value].bytesize
                       else
                         # List-type attributes (string_list_values /
                         # binary_list_values) carry no scalar value here and
                         # are intentionally not requeued (see
                         # normalize_dump_message). Size them as 0 rather than
                         # crashing the whole batch with `nil + Integer`.
                         0
                       end
          name_size + data_type_size + value_size
        end

        body_size = message[:message_body].bytesize

        attribute_size + body_size
      end

      # Receives all messages from a queue up to a limit
      #
      # @param url [String] the queue URL
      # @param limit [Integer, Float] maximum messages to receive
      # @yield [Aws::SQS::Types::Message] yields each received message
      # @return [Integer] the number of messages received
      def find_all(url, limit, &block)
        receive_batches(url, limit) { |messages| messages.each(&block) }
      end

      # Lists queues and prints their attributes as a table
      #
      # @param urls [Array<String>] the queue URLs
      # @return [void]
      def list_and_print_queues(urls)
        attrs = %w[QueueArn ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible LastModifiedTimestamp]

        entries = urls.map { |u| sqs.get_queue_attributes(queue_url: u, attribute_names: attrs).attributes }.map do |q|
          [
            q['QueueArn'].split(':').last,
            q['ApproximateNumberOfMessages'],
            q['ApproximateNumberOfMessagesNotVisible'],
            Time.at(q['LastModifiedTimestamp'].to_i)
          ]
        end

        entries.unshift(['Queue', 'Messages Available', 'Messages Inflight', 'Last Modified'])

        print_table(entries)
      end

      # Generates the dump file path for a queue
      #
      # @param path [String] the directory path
      # @param queue_name [String] the queue name
      # @return [String] the full file path
      def dump_file(path, queue_name)
        File.join(path, "#{queue_name}-#{Date.today}.jsonl")
      end

      # Fails the task unless the number of messages option is at least 1
      #
      # @return [void]
      def validate_number_option
        fail_task "Number of messages must be at least 1, got #{options[:number]}" if options[:number] < 1
      end

      desc 'ls [QUEUE-NAME-PREFIX]', 'Lists queues'
      method_option :watch,    aliases: '-w', type: :boolean, desc: 'watch queues'
      method_option :interval, aliases: '-n', type: :numeric, default: 2, desc: 'watch interval in seconds'
      def ls(queue_name_prefix = '')
        trap('SIGINT', 'EXIT') # expect ctrl-c from loop

        urls = sqs.list_queues(queue_name_prefix: queue_name_prefix).queue_urls

        loop do
          list_and_print_queues(urls)

          break unless options[:watch]

          sleep options[:interval]
          puts
        end
      end

      desc 'dump QUEUE-NAME', 'Dumps messages from a queue into a JSON lines file'
      method_option :number, aliases: '-n', type: :numeric, default: Float::INFINITY, desc: 'number of messages to dump'
      method_option :path,   aliases: '-p', type: :string,  default: './',            desc: 'path to save the dump file'
      method_option :delete, aliases: '-d', type: :boolean, default: true,            desc: 'delete from the queue'
      def dump(queue_name)
        validate_number_option

        fail_task "Path #{options[:path]} is not a directory" unless File.directory?(options[:path])
        unless File.writable?(options[:path]) && File.executable?(options[:path])
          fail_task "Path #{options[:path]} is not writable"
        end

        path = dump_file(options[:path], queue_name)

        fail_task "File #{path} already exists" if File.exist?(path)

        url = find_queue_url(queue_name)
        # A FIFO source holds a message group back while its messages are in flight, so only
        # deleting between the receives drains a group past one receive
        rounds = options[:delete] && fifo_queue?(url)

        messages = []
        count = 0
        saved_bytes = nil
        not_deleted = []
        stopped = nil
        completed = nil
        file = nil

        begin
          receive_batches(url, options[:number]) do |batch|
            # sync so a line has left Ruby before its messages are deleted
            file ||= File.open(path, 'w').tap { |f| f.sync = true }
            batch.each { |message| file.puts(JSON.dump(dump_message(message))) }
            count += batch.size

            if rounds
              saved_bytes = file.size
              not_deleted.concat(batch_delete(url, batch))
              break unless not_deleted.empty?
            elsif options[:delete]
              messages.concat(batch)
            end
          end

          unless rounds
            saved_bytes = file.size if file
            not_deleted.concat(batch_delete(url, messages)) if options[:delete]
          end
          completed = true
        rescue *request_errors, SystemCallError => e
          raise e unless rounds && saved_bytes

          stopped = e
        ensure
          if file
            file.close
            unless completed
              # A file left by a failed dump would block every later dump of the queue that day
              # Keep what an earlier round saved: its messages are already deleted from the queue
              saved_bytes ? File.truncate(path, saved_bytes) : File.delete(path)
            end
          end
        end

        if count.zero?
          say "Queue #{queue_name} is empty", :yellow
        else
          say "Dump saved in #{path} with #{count} messages", :green
          fifo_drain_hint(queue_name, url, rounds)
        end

        if stopped
          fail_task(
            "Stopped the dump of #{queue_name}: #{request_error(stopped)}. " \
            "The messages that were not deleted stay in #{queue_name}"
          )
        end

        fail_task "Could not delete #{not_deleted.size} dumped messages from #{queue_name}" unless not_deleted.empty?
      end

      desc 'requeue QUEUE-NAME PATH', 'Requeues messages from a dump file'
      method_option(
        :batch_size, aliases: '-n', type: :numeric, default: 10,
        desc: 'maximum number of messages per batch to send'
      )
      def requeue(queue_name, path)
        fail_task "Path #{path} not found" unless File.exist?(path)

        messages = File.readlines(path).map { |line| JSON.parse(line, symbolize_names: true) }

        url = find_queue_url(queue_name)
        sent = 0
        rejected = 0

        begin
          failed = batch_send(url, messages, options[:batch_size]) do |batch, batch_failed|
            sent += batch.size
            rejected += batch_failed.size
          end
        rescue *request_errors => e
          fail_task(
            "Could not requeue #{messages.size - sent + rejected} messages from #{path} to #{queue_name}: " \
            "#{request_error(e)}. Sent the first #{sent} lines of #{path} (#{sent - rejected} requeued, " \
            "#{rejected} rejected), resume from line #{sent + 1}"
          )
        end

        say "Requeued #{messages.size - failed.size} messages from #{path} to #{queue_name}", :green

        fail_task "Could not requeue #{failed.size} messages from #{path} to #{queue_name}" unless failed.empty?
      end

      desc 'mv QUEUE-NAME-SOURCE QUEUE-NAME-TARGET', 'Moves messages from one queue (source) to another (target)'
      method_option :number, aliases: '-n', type: :numeric, default: Float::INFINITY, desc: 'number of messages to move'
      method_option :delete, aliases: '-d', type: :boolean, default: true,            desc: 'delete from the queue'
      def mv(queue_name_source, queue_name_target)
        validate_number_option

        url_source = find_queue_url(queue_name_source)
        url_target = find_queue_url(queue_name_target)
        # A FIFO source holds a message group back while its messages are in flight, so only
        # deleting between the receives drains a group past one receive. Moving a queue onto
        # itself would receive its own copies again, so it stays one-pass.
        rounds = options[:delete] && fifo_queue?(url_source) && url_source != url_target

        count = 0
        moved = []
        rejected = []
        not_deleted = []
        unsent = 0
        error = nil
        delete_error = nil
        receive_error = nil

        begin
          each_round(url_source, options[:number], rounds) do |messages|
            count += messages.size
            round = move_round(url_source, url_target, messages, moved, rejected)
            not_deleted.concat(round[:not_deleted])
            unsent = round[:unsent]
            error = round[:error]
            delete_error = round[:delete_error]

            # A kept message must not be taken again in this run and later messages of its
            # group must not overtake it, so a round with a failure is the last one
            break if error || delete_error || !(round[:rejected].empty? && round[:not_deleted].empty?)
          end
        rescue *request_errors => e
          raise e if moved.empty?

          receive_error = e
        end

        if error
          fail_task(
            "Could not move #{unsent} messages from #{queue_name_source} to " \
            "#{queue_name_target}, they stay in #{queue_name_source}: #{request_error(error)}. " \
            "Moved #{moved.size} messages before the error",
            quit: false
          )
        elsif delete_error
          fail_task(
            "Could not delete moved messages from #{queue_name_source}: #{request_error(delete_error)}. " \
            "Stopped, #{unsent} messages were not sent, they stay in #{queue_name_source}. " \
            "Moved #{moved.size} messages before the error",
            quit: false
          )
        elsif receive_error
          fail_task(
            "Could not receive more messages from #{queue_name_source}: #{request_error(receive_error)}. " \
            "Moved #{moved.size} messages before the error",
            quit: false
          )
        elsif count.zero?
          say "Queue #{queue_name_source} is empty", :yellow
        else
          say "Moved #{moved.size} messages from #{queue_name_source} to #{queue_name_target}", :green
          fifo_drain_hint(queue_name_source, url_source, rounds)
        end

        unless rejected.empty?
          fail_task "Could not move #{rejected.size} messages, they stay in #{queue_name_source}", quit: false
        end
        unless not_deleted.empty?
          fail_task "Could not delete #{not_deleted.size} moved messages from #{queue_name_source}", quit: false
        end
        exit(1) unless error.nil? && delete_error.nil? && receive_error.nil? && rejected.empty? && not_deleted.empty?
      end

      desc 'purge QUEUE-NAME', 'Deletes the messages in a queue'
      def purge(queue_name)
        sqs.purge_queue(queue_url: find_queue_url(queue_name))

        say "Purge request sent for #{queue_name}. The message deletion process takes up to 60 seconds", :yellow
      end

      desc 'create QUEUE-NAME', 'Create a queue'
      method_option :attributes, aliases: '-a', type: :hash, default: {}, desc: 'queue attributes'
      def create(queue_name)
        attributes = options[:attributes]
        attributes['FifoQueue'] ||= 'true' if fifo_queue?(queue_name)

        queue_url = sqs.create_queue(queue_name: queue_name, attributes: attributes).queue_url

        say "Queue #{queue_name} was successfully created. Queue URL #{queue_url}", :green
      end

      desc 'delete QUEUE-NAME', 'delete a queue'
      def delete(queue_name)
        sqs.delete_queue(queue_url: find_queue_url(queue_name))

        say "Queue #{queue_name} was successfully deleted", :green
      end

      private

      # Receives messages from a queue up to a limit, yielding each non-empty batch as it
      # arrives
      #
      # @param url [String] the queue URL
      # @param limit [Integer, Float] maximum messages to receive
      # @yield [Array<Aws::SQS::Types::Message>] one non-empty receive batch
      # @return [Integer] the number of messages received
      def receive_batches(url, limit)
        count = 0
        empty_batches = 0
        # A caller that collects every batch and deletes them only after this method
        # returns (so a failed dump/mv deletes nothing) removes nothing from the queue
        # during the drain. Two consequences:
        #
        #   1. A large drain can outlast the queue's visibility timeout, at
        #      which point already-received messages become visible again and
        #      are handed back on a later receive. `seen` maps message id to
        #      the first yielded message so those re-reads are not yielded,
        #      counted, or dumped/moved twice - but the newest receipt handle
        #      is copied onto that message, because SQS only honors the most
        #      recently received handle for deletion (an older one can report
        #      success yet leave the message in the queue).
        #   2. Because messages stay in flight until the caller deletes them,
        #      a queue larger than SQS's in-flight limit (~120k messages,
        #      standard and FIFO) cannot be drained in a single pass: once
        #      the limit is reached receive returns empty and the drain stops.
        #      No message is lost - re-run dump/mv to drain the remainder.
        #
        # A caller that deletes each batch before the next receive (a FIFO source) sees
        # neither: SQS holds a message group back while its earlier messages are in
        # flight, which is exactly what makes that caller drain a group past one receive.
        seen = {}
        batch_size = limit > 10 ? 10 : limit

        loop do
          n = limit - count
          batch_size = n if n < batch_size

          messages = sqs.receive_message(
            queue_url: url,
            max_number_of_messages: batch_size,
            # Long poll: short polling (the default wait_time_seconds: 0)
            # samples only a subset of SQS hosts and routinely returns an empty
            # batch even when the queue still has messages, which made dump/mv
            # stop early and miss messages on real (distributed) SQS.
            wait_time_seconds: RECEIVE_BATCHES_WAIT_SECONDS,
            attribute_names: ['All'],
            message_attribute_names: ['All']
          ).messages || []

          # Split first-time messages from re-reads (same id handed back after
          # the visibility timeout lapsed). A batch of only re-reads counts as
          # empty so the drain still terminates.
          fresh = []
          messages.each do |message|
            if (previous = seen[message.message_id])
              # Keep the newest receipt handle on the already-yielded message
              # so the caller's batch_delete targets a handle SQS still accepts.
              previous.receipt_handle = message.receipt_handle
            else
              seen[message.message_id] = message
              fresh << message
            end
          end

          yield fresh unless fresh.empty?

          count += fresh.size

          break if count >= limit

          # Even with long polling an occasional empty batch is possible while
          # messages remain, so only give up after several consecutive batches
          # that yielded no new messages.
          if fresh.empty?
            empty_batches += 1
            break if empty_batches >= RECEIVE_BATCHES_MAX_EMPTY_BATCHES
          else
            empty_batches = 0
          end
        end

        count
      end

      # Yields the messages to take from a queue as one or more rounds: one round per receive
      # when the caller deletes between the rounds, else one round with everything the drain
      # collected
      #
      # @param url [String] the queue URL
      # @param limit [Integer, Float] maximum messages to take
      # @param rounds [Boolean] whether each receive is its own round
      # @yield [Array<Aws::SQS::Types::Message>] one round's messages, never empty
      # @return [void]
      def each_round(url, limit, rounds, &block)
        return receive_batches(url, limit, &block) if rounds

        messages = []
        find_all(url, limit) { |message| messages << message }
        yield messages unless messages.empty?
      end

      # Moves one round's messages to the target, deletes the moved ones from the source and
      # makes the rest visible again
      #
      # @param url_source [String] the source queue URL
      # @param url_target [String] the target queue URL
      # @param messages [Array<Aws::SQS::Types::Message>] the round's messages
      # @param moved [Array<Aws::SQS::Types::Message>] collects the messages the target accepted
      # @param rejected [Array<Aws::SQS::Types::Message>] collects the entries the target refused
      # @return [Hash] the round's :rejected and :not_deleted entries, its :unsent message
      #   count and the :error or :delete_error of a request that failed
      def move_round(url_source, url_target, messages, moved, rejected)
        by_id = messages.to_h { |m| [m.message_id, m] }
        round_moved = []
        round_rejected = []
        round_not_deleted = []
        error = nil
        delete_error = nil

        begin
          # Deleting each accepted batch at once keeps a later failed batch from leaving sent messages in the source
          batch_send(url_target, messages.map(&:to_h)) do |batch, batch_failed|
            failed_ids = batch_failed.to_set(&:id)
            accepted, refused = batch.map { |entry| by_id[entry[:id]] }.partition { |m| !failed_ids.include?(m.message_id) }

            moved.concat(accepted)
            round_moved.concat(accepted)
            rejected.concat(refused)
            round_rejected.concat(refused)
            next unless options[:delete]

            begin
              round_not_deleted.concat(batch_delete(url_source, accepted))
            rescue *request_errors => e
              # The batch is in the target: sending more would leave more messages in both queues
              delete_error = e
              round_not_deleted.concat(accepted)
              break
            end
          end
        rescue *request_errors => e
          error = e
        end

        # Ids do not repeat across rounds (receive_batches hands each message once), so the
        # round's own moved set answers this; the run's would make every round O(run)
        moved_ids = round_moved.to_set(&:message_id)
        not_moved = messages.reject { |m| moved_ids.include?(m.message_id) }
        batch_release(url_source, not_moved) unless not_moved.empty?

        {
          rejected: round_rejected,
          not_deleted: round_not_deleted,
          unsent: not_moved.size - round_rejected.size,
          error: error,
          delete_error: delete_error
        }
      end

      # Prints one line when a FIFO source was drained without rounds: SQS holds a message
      # group back while its earlier messages are in flight, so such a run takes only the
      # first receive of each group and the source can hold more messages of those groups
      #
      # @param queue_name [String] the source queue name, as printed
      # @param url [String] the source queue URL
      # @param rounds [Boolean] whether the run received in rounds
      # @return [void]
      def fifo_drain_hint(queue_name, url, rounds)
        return if rounds || !fifo_queue?(url)

        say "#{queue_name} is a FIFO queue: it can hold more messages of the same message groups", :yellow
      end

      # Returns whether a queue name or URL points to a FIFO queue
      #
      # @param name_or_url [String] the queue name or URL
      # @return [Boolean] whether the queue is FIFO
      def fifo_queue?(name_or_url)
        name_or_url.end_with?('.fifo')
      end
    end
  end
end
