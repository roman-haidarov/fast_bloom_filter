# frozen_string_literal: true

require "test_helper"

class MergeTest < Minitest::Test
  include FilterHelpers

  def test_merges_filters_whose_layers_have_room
    a = fill(filter(initial_capacity: 1000), 400, "a-")
    b = fill(filter(initial_capacity: 1000), 500, "b-")
    assert_same a, a.merge!(b)
    assert_equal 900, a.count
    assert_equal 900, a.stats[:layers][0][:count]
    assert(400.times.all? { |i| a.include?("a-#{i}") })
    assert(500.times.all? { |i| a.include?("b-#{i}") })
    assert_equal 500, b.count, "the argument is not modified"
  end

  def test_merge_keeps_the_false_positive_target
    a = fill(filter(initial_capacity: 20_000), 10_000, "a-")
    b = fill(filter(initial_capacity: 20_000), 10_000, "b-")
    a.merge!(b)
    assert_operator measured_fpr(a, 200_000), :<=, 0.01
    assert_equal a.dump, fill(fill(filter(initial_capacity: 20_000), 10_000, "a-"), 10_000, "b-").dump
  end

  def test_copies_layers_only_the_other_filter_has
    a = filter(initial_capacity: 100)
    b = fill(filter(initial_capacity: 100), 1000)
    a.merge!(b)
    assert_equal b.num_layers, a.num_layers
    assert_equal b.dump, a.dump
    b.add("later")
    refute a.include?("later"), "copied layers are independent"
  end

  def test_overflowing_layer_is_rejected_atomically
    a = fill(filter(initial_capacity: 1000), 3000, "a-")
    b = fill(filter(initial_capacity: 1000), 5000, "b-")
    before = a.dump
    err = assert_raises(ArgumentError) { a.merge!(b) }
    assert_match(/capacity/, err.message)
    assert_equal before, a.dump
  end

  def test_rejects_different_parameters
    base = filter(initial_capacity: 100)
    [{ error_rate: 0.001 }, { tightening: 0.5 }, { initial_capacity: 101 }].each do |opts|
      other = filter(**{ initial_capacity: 100 }.merge(opts))
      assert_raises(ArgumentError) { base.merge!(other) }
    end
    tiny_a = filter(error_rate: 1e-12)
    tiny_b = filter(error_rate: 5e-12)
    assert_raises(ArgumentError) { tiny_a.merge!(tiny_b) }
  end

  def test_rejects_layers_with_a_different_probe_scheme
    legacy = Filter.load(fixture("v1_default"))
    fresh = filter
    assert_raises(ArgumentError) { legacy.merge!(fresh) }
    assert_raises(ArgumentError) { fresh.merge!(legacy) }
  end

  def test_merge_ors_every_byte_for_varied_valid_layer_sizes
    capacities = (2..300).to_a + [511, 512, 513, 4095, 4096, 4097, 65_537]
    capacities.each do |capacity|
      n = [capacity / 2, 20].min
      a = fill(filter(initial_capacity: capacity), n, "a-")
      b = fill(filter(initial_capacity: capacity), n, "b-")
      a_bits = Reference.parse(a.dump)[:layers][0].bits
      b_bits = Reference.parse(b.dump)[:layers][0].bits
      a.merge!(b)
      merged = Reference.parse(a.dump)[:layers][0]
      expected = a_bits.bytes.zip(b_bits.bytes).map { |x, y| x | y }.pack("C*")
      assert_equal expected, merged.bits, "capacity=#{capacity}"
      assert_equal n * 2, merged.count
      assert_equal a.dump, Filter.load(a.dump).dump
    end
  end

  def test_merge_ors_every_byte_for_arbitrary_layer_sizes
    rng = Random.new(42)
    sizes = (8..300).to_a + [511, 512, 513, 4095, 4096, 4097, 65_537]
    sizes.each do |nbytes|
      a_bits = rng.bytes(nbytes).b
      b_bits = rng.bytes(nbytes).b
      make = lambda do |bits, count|
        layer = Reference::Layer.new(capacity: 1000, count: count, nbytes: nbytes, k: 3, probe: 0, bits: bits)
        Filter.load(Reference.build_v2(error_rate: 0.01, tightening: 0.85, initial_capacity: 1000,
                                       total_count: count, layers: [layer]))
      end
      a = make.call(a_bits, 10)
      a.merge!(make.call(b_bits, 20))
      merged = Reference.parse(a.dump)[:layers][0]
      expected = a_bits.bytes.zip(b_bits.bytes).map { |x, y| x | y }.pack("C*")
      assert_equal expected, merged.bits, "nbytes=#{nbytes}"
      assert_equal 30, merged.count
    end
  end

  def test_self_merge_is_a_no_op
    a = fill(filter, 100)
    before = a.dump
    a.merge!(a)
    assert_equal before, a.dump
    assert_equal 100, a.count
  end

  def test_argument_must_be_a_filter
    assert_raises(TypeError) { filter.merge!("nope") }
    assert_raises(TypeError) { filter.merge!(nil) }
  end
end
