# frozen_string_literal: true

require "test_helper"

class PropertyTest < Minitest::Test
  include FilterHelpers

  def test_random_operations_never_lose_keys
    rng = Random.new(20_261_219)
    200.times do |round|
      opts = {
        error_rate: [0.1, 0.01, 0.001].sample(random: rng),
        initial_capacity: [1, 2, 7, 50].sample(random: rng),
        tightening: [0.5, 0.85].sample(random: rng),
      }
      f = Filter.new(**opts)
      keys = []
      rng.rand(1..80).times do
        key = "r#{round}-#{rng.rand(5_000)}"
        case rng.rand(12)
        when 0..4
          f.add(key)
          keys << key
        when 5
          f.add_if_absent(key)
          keys << key
        when 6 then f = f.dup
        when 7 then f = Filter.load(f.dump)
        when 8 then f = f.clone
        when 9, 10
          other = Filter.new(**opts)
          extra = Array.new(rng.rand(0..6)) { "o#{round}-#{rng.rand(5_000)}" }
          extra.each { |k| other.add(k) }
          before = f.dump
          begin
            f.merge!(other)
            keys.concat(extra)
          rescue ArgumentError
            assert_equal before, f.dump, "failed merge! must not change the filter"
          end
        else
          if rng.rand(4).zero?
            f.clear
            keys.clear
          end
        end

        missing = keys.reject { |k| f.include?(k) }
        assert_empty missing, "round #{round} #{opts}"
        layers = f.stats[:layers]
        assert(layers.all? { |l| l[:count] <= l[:capacity] })
        assert_equal f.count, layers.sum { |l| l[:count] }
      end
    end
  end
end
