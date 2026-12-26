# frozen_string_literal: true

module Shoryuken
  # Registers the Active Job integration: the extensions and both shipped adapters,
  # whether Active Job loaded before Shoryuken or loads after it
  module ActiveJobRegistration
    class << self
      # Adds the Active Job extensions and makes both shipped adapters resolvable by name
      #
      # @return [void]
      def register
        # extensions.rb loads ActiveJob::Base at its end, which runs this hook from inside its own
        # require: the modules are defined then, so requiring the file again would be circular
        require 'active_job/extensions' unless defined?(Shoryuken::ActiveJob::SQSSendMessageParametersAccessor)
        # Autoloaded: the adapter files require 'shoryuken', so requiring them here is circular when they load first
        ::ActiveJob::QueueAdapters.autoload(:ShoryukenAdapter, 'active_job/queue_adapters/shoryuken_adapter')
        ::ActiveJob::QueueAdapters.autoload(
          :ShoryukenConcurrentSendAdapter,
          'active_job/queue_adapters/shoryuken_concurrent_send_adapter'
        )
      end

      # Returns the adapters that send in the background and can wait for it (i.e. ShoryukenConcurrentSendAdapter), of
      # every loaded job class, including adapters set on a single job class
      #
      # @return [Array<#wait_for_pending_sends>] the adapters, none when ActiveJob::Base is not loaded
      def background_send_adapters
        # defined? is true for a pending autoload, and naming the constant would load Active Job
        return [] if !defined?(::ActiveJob::Base) || ::ActiveJob.autoload?(:Base)

        [::ActiveJob::Base, *::ActiveJob::Base.descendants]
          .map(&:queue_adapter)
          .uniq
          .select { |adapter| adapter.respond_to?(:wait_for_pending_sends) }
      end
    end
  end
end
