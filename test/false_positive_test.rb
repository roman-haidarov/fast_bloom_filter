# frozen_string_literal: true

require "test_helper"

class FalsePositiveTest < Minitest::Test
  include FilterHelpers

  FULL = ENV["FPR_FULL"] == "1"

  ERROR_RATES = FULL ? [0.5, 0.1, 0.01, 1e-3, 1e-4] : [0.1, 0.01, 1e-3]
  CAPACITIES = FULL ? [1, 2, 4, 8, 16, 32, 100, 1000, 8192] : [1, 4, 16, 1000]
  TIGHTENINGS = FULL ? [0.1, 0.5, 0.85, 0.95, 0.99] : [0.5, 0.85, 0.95]
  LAYERS = 5

  EXPECTED_HITS = 1_000

  def false_positives(error_rate:, initial_capacity:, tightening:)
    seeds = initial_capacity < 100 ? 20 : 1
    keys = initial_capacity * ((1 << LAYERS) - 1)
    probes = [(EXPECTED_HITS / error_rate / seeds).ceil, 1_000].max
    hits = 0
    seeds.times do |seed|
      f = Filter.new(error_rate: error_rate, initial_capacity: initial_capacity, tightening: tightening)
      keys.times { |i| f.add("s#{seed}-key-#{i}") }
      assert_equal LAYERS, f.num_layers
      hits += probes.times.count { |i| f.include?("s#{seed}-absent-#{i}") }
    end
    [hits, seeds * probes]
  end

  ERROR_RATES.product(CAPACITIES, TIGHTENINGS).each do |error_rate, capacity, tightening|
    define_method("test_fpr_#{error_rate}_cap#{capacity}_r#{tightening}") do
      hits, probes = false_positives(error_rate: error_rate, initial_capacity: capacity, tightening: tightening)
      expected = error_rate * probes
      assert_operator hits, :<=, expected + 4 * Math.sqrt(expected),
                      "error_rate=#{error_rate} initial_capacity=#{capacity} tightening=#{tightening}: " \
                      "measured #{hits.fdiv(probes)}"
    end
  end

  def test_tiny_targets_on_small_layers
    [[1e-6, 2, 0.85], [1e-6, 1, 0.5], [1e-9, 2, 0.001], [1e-5, 8, 0.9]].each do |error_rate, cap, r|
      f = Filter.new(error_rate: error_rate, initial_capacity: cap, tightening: r)
      fill(f, cap * 255)
      probes = 1_000_000
      hits = probes.times.count { |i| f.include?("absent-#{i}") }
      expected = error_rate * probes
      assert_operator hits, :<=, expected + 5 * Math.sqrt(expected) + 3,
                      "error_rate=#{error_rate} cap=#{cap} r=#{r}: #{hits} hits"
    end
  end

  def test_large_default_filter
    f = fill(filter, 1_000_000)
    assert_operator measured_fpr(f, 300_000), :<=, 0.01
  end
end
