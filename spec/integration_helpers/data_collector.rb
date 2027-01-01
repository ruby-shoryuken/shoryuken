# frozen_string_literal: true

require 'monitor'

# Thread-safe data collector for integration tests
# Inspired by Karafka's DataCollector pattern
# Usage: DT[:key] << value, DT[:key].size, DT.clear
class DataCollector
  include Singleton

  MUTEX = Mutex.new
  private_constant :MUTEX

  # A collected value that worker threads append to and read at the same time.
  # JRuby's Array is not thread-safe: parallel appends lose entries or raise
  # ConcurrencyError, and a read during an append can see a half-written array.
  # A Monitor and not a Mutex, because a block given to a locked read can use DT
  # again; one lock for every value, so nested reads of two values cannot invert
  # the lock order.
  class Results < Array
    LOCK = Monitor.new
    private_constant :LOCK

    # The calls the scenarios make on a collected value; no other Array method is
    # used on one.
    APPENDS = %i[<< concat delete clear].freeze
    READS = %i[
      [] all? any? compact count drop each each_cons empty? filter_map find first
      flatten group_by include? inspect last map max reject reverse select size
      sort sort_by sum to_a to_h transpose uniq
    ].freeze
    private_constant :APPENDS, :READS

    (APPENDS + READS).each do |name|
      define_method(name) do |*args, &block|
        LOCK.synchronize { super(*args, &block) }
      end
    end
  end
  private_constant :Results

  attr_reader :queues, :data

  class << self
    def queue
      instance.queue
    end

    def queues
      instance.queues
    end

    def data
      instance.data
    end

    def [](key)
      MUTEX.synchronize { data[key] }
    end

    def []=(key, value)
      MUTEX.synchronize { data[key] = value }
    end

    def uuids(amount)
      Array.new(amount) { uuid }
    end

    def uuid
      "it-#{SecureRandom.uuid[0, 8]}"
    end

    def clear
      MUTEX.synchronize { instance.clear }
    end

    def key?(key)
      instance.data.key?(key)
    end
  end

  def initialize
    @mutex = Mutex.new
    @queues = Array.new(100) { "it-#{SecureRandom.hex(6)}" }
    @data = Hash.new do |hash, key|
      @mutex.synchronize do
        break hash[key] if hash.key?(key)

        hash[key] = Results.new
      end
    end
  end

  def queue
    queues.first
  end

  def clear
    @mutex.synchronize do
      @queues.clear
      @queues.concat(Array.new(100) { "it-#{SecureRandom.hex(6)}" })
      @data.clear
    end
  end
end

# Short alias for DataCollector
DT = DataCollector
