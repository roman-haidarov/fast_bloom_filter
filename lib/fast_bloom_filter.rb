# frozen_string_literal: true

require_relative "fast_bloom_filter/version"
require "fast_bloom_filter/fast_bloom_filter"

module FastBloomFilter
  class Filter
    private

    def __add_all_each(keys)
      active = true
      keys.each do |key|
        raise RuntimeError, "batch iteration has finished" unless active

        add(key)
      end
      self
    ensure
      active = false
    end

    def __count_matches_each(keys)
      active = true
      hits = 0
      keys.each do |key|
        raise RuntimeError, "batch iteration has finished" unless active

        hits += 1 if include?(key)
      end
      hits
    ensure
      active = false
    end
  end

  def self.for_emails(error_rate: 0.001, initial_capacity: 10_000, tightening: 0.85)
    Filter.new(error_rate: error_rate, initial_capacity: initial_capacity, tightening: tightening)
  end

  def self.for_urls(error_rate: 0.01, initial_capacity: 10_000, tightening: 0.85)
    Filter.new(error_rate: error_rate, initial_capacity: initial_capacity, tightening: tightening)
  end
end
