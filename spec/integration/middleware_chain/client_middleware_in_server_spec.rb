# frozen_string_literal: true

# This spec tests which client middleware runs when a job sends a message from inside `shoryuken start`.
#
# Client middleware added in `Shoryuken.configure` or in `configure_server` runs there. Middleware added only in
# `configure_client` does not: that block does not run in the server.

setup_sqs

with_queue_and_dir do |queue, dir|
  with_queue_and_dir do |next_queue, _next_dir|
    boot_file = File.join(dir, 'boot.rb')
    File.write(boot_file, <<~RUBY)
      module AttributeMiddleware
        def call(options)
          options[:message_attributes] ||= {}
          options[:message_attributes][self.class::NAME] = { string_value: 'yes', data_type: 'String' }
          yield
        end
      end

      class ConfigureMiddleware
        include AttributeMiddleware

        NAME = 'configure'
      end

      class ConfigureServerMiddleware
        include AttributeMiddleware

        NAME = 'configure_server'
      end

      class ConfigureClientMiddleware
        include AttributeMiddleware

        NAME = 'configure_client'
      end

      Shoryuken.configure do |config|
        config.client_middleware { |chain| chain.add(ConfigureMiddleware) }
      end

      Shoryuken.configure_server do |config|
        config.client_middleware { |chain| chain.add(ConfigureServerMiddleware) }
      end

      Shoryuken.configure_client do |config|
        config.client_middleware { |chain| chain.add(ConfigureClientMiddleware) }
      end

      class SendingWorker
        include Shoryuken::Worker

        shoryuken_options queue: '#{queue}', auto_delete: true

        def perform(_sqs_msg, _body)
          Shoryuken::Client.queues('#{next_queue}').send_message(message_body: 'from the job')
          Shoryuken.logger.info('job sent a message')
        end
      end
    RUBY

    Shoryuken::Client.queues(queue).send_message(message_body: 'start')

    status, output = run_shoryuken_until('-q', queue, '-r', boot_file) do |log|
      log.include?('job sent a message')
    end

    assert(status.success?, "the process must exit with status 0, got #{status.inspect}: #{output}")

    messages = Shoryuken::Client.queues(next_queue).receive_messages(
      max_number_of_messages: 1,
      message_attribute_names: ['All']
    )

    assert_equal(1, messages.size, "the job must send one message, got: #{output}")
    assert_equal(
      %w[configure configure_server],
      messages.first.message_attributes.keys.sort,
      "only client middleware from configure and configure_server must run in the server, got: #{output}"
    )
  end
end
