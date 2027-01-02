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

    # The lists cover the calls the scenarios make on a collected value, except
    # `expected == DT[:x]` and a destructuring assignment (`a, b = DT[:x]`), which
    # read the array through their own receiver. An external enumerator
    # (`DT[:x].each.next`) is not supported: its fiber would keep this lock.
    MUTATORS = %i[<< concat delete clear].freeze
    READS = %i[
      [] - == all? any? compact count drop each each_cons each_index empty?
      filter_map find first flatten group_by include? index inspect last map max
      reject reverse select size sort sort_by sum to_a to_h to_s transpose uniq
    ].freeze
    private_constant :MUTATORS, :READS

    (MUTATORS + READS).each do |name|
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

    # The value is stored as given, so a key assigned here has no lock of its own;
    # the scenarios that assign one do it from a single thread.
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
