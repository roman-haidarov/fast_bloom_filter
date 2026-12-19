# frozen_string_literal: true

require "test_helper"

class FilterTest < Minitest::Test
  include FilterHelpers

  def test_defaults
    s = filter.stats
    assert_equal 0.01, s[:target_error_rate]
    assert_equal 0.01, s[:error_rate]
    assert_equal 0.85, s[:tightening]
    assert_equal 8192, s[:initial_capacity]
    assert_equal 1, s[:num_layers]
    assert_equal 0, s[:total_count]
  end

  def test_add_include_and_aliases
    f = filter
    assert_same f, f.add("a")
    assert_same f, (f << "b" << "c")
    %w[a b c].each do |k|
      assert f.include?(k)
      assert f.member?(k)
    end
    refute f.include?("definitely-absent")
    assert_equal 3, f.count
    assert_equal 3, f.size
  end

  def test_no_false_negatives_across_layers
    f = fill(filter(initial_capacity: 100), 20_000)
    assert_operator f.num_layers, :>, 5
    assert(20_000.times.all? { |i| f.include?("key-#{i}") })
  end

  def test_keys_are_compared_by_bytes
    f = filter
    keys = ["", "\0", "a\0b", "ключ", "🔑" * 50, "x" * 10_000, (0..255).map(&:chr).join.b]
    keys.each { |k| f.add(k) }
    keys.each { |k| assert f.include?(k), k.inspect[0, 40] }
    assert f.include?("ключ".b), "same bytes, different encoding"
    refute f.include?("ключ".encode("UTF-16LE"))
  end

  def test_key_contract_is_the_same_for_single_and_batch_calls
    f = filter
    to_str = Object.new
    def to_str.to_str
      "converted"
    end
    f.add(to_str)
    assert f.include?("converted")
    [nil, 1, :sym, 1.5].each do |bad|
      assert_raises(TypeError) { f.add(bad) }
      assert_raises(TypeError) { f.include?(bad) }
      assert_raises(TypeError) { f.add_if_absent(bad) }
      assert_raises(TypeError) { f.add_all([bad]) }
      assert_raises(TypeError) { f.count_possible_matches([bad]) }
    end
  end

  def test_add_all_and_count_possible_matches
    f = filter
    assert_same f, f.add_all(%w[a b c])
    assert_same f, f.add_all(Set.new(%w[d]))
    assert_same f, f.add_all(%w[e f].each)
    assert_equal 6, f.count_possible_matches(%w[a b c d e f])
    assert_equal 2, f.count_possible_matches(Set.new(%w[a zz-absent b]))
    assert_equal 0, f.count_possible_matches([])
    assert_raises(NoMethodError) { f.add_all(Object.new) }
    assert_raises(TypeError) { f.add_all({ "k" => "v" }) }
  end

  def test_add_all_is_not_atomic_and_survives_mutation
    f = filter
    assert_raises(TypeError) { f.add_all(["first", nil, "never"]) }
    assert f.include?("first")
    refute f.include?("never")
    assert_equal 1, f.count

    keys = %w[a b c d]
    shrinker = Object.new
    shrinker.define_singleton_method(:to_str) do
      keys.clear
      "shrinker"
    end
    keys.insert(1, shrinker)
    f.add_all(keys)
    assert f.include?("a")
    assert f.include?("shrinker")
    refute f.include?("b")
  end

  def test_add_if_absent
    f = filter
    assert_equal true, f.add_if_absent("a")
    assert_equal false, f.add_if_absent("a")
    assert_equal 1, f.count
  end

  def test_count_counts_insertions_not_distinct_keys
    f = filter(initial_capacity: 10)
    100.times { f.add("same") }
    assert_equal 100, f.count
    assert_operator f.num_layers, :>, 1, "duplicates fill layers; use add_if_absent to avoid it"
  end

  def test_clear
    f = fill(filter(error_rate: 0.001, initial_capacity: 50, tightening: 0.5), 1000)
    assert_same f, f.clear
    assert_equal 0, f.count
    assert_equal 1, f.num_layers
    refute f.include?("key-1")
    s = f.stats
    assert_equal [0.001, 0.5, 50], s.values_at(:target_error_rate, :tightening, :initial_capacity)
  end

  def test_helpers
    assert_equal 0.001, FastBloomFilter.for_emails.stats[:target_error_rate]
    assert_equal 0.01, FastBloomFilter.for_urls.stats[:target_error_rate]
    assert_equal 500, FastBloomFilter.for_urls(initial_capacity: 500).stats[:initial_capacity]
    assert_equal 0.5, FastBloomFilter.for_emails(tightening: 0.5).stats[:tightening]
    assert_equal 0.6, FastBloomFilter.for_urls(tightening: 0.6).stats[:tightening]
  end

  def test_rejects_bad_probabilities
    [0, 1, -0.1, 1.5, Float::NAN, Float::INFINITY].each do |bad|
      assert_raises(ArgumentError) { filter(error_rate: bad) }
      assert_raises(ArgumentError) { filter(tightening: bad) }
    end
    assert_raises(TypeError) { filter(error_rate: "0.1") }
  end

  def test_rejects_bad_capacities
    [0, -1, -5, 1.5, -2.0, Float::NAN].each do |bad|
      assert_raises(ArgumentError, RangeError) { filter(initial_capacity: bad) }
    end
    assert_raises(TypeError) { filter(initial_capacity: "10") }
    assert_raises(RangeError) { filter(initial_capacity: 2**80) }
    assert_raises(ArgumentError) { filter(initial_capacity: 10**12) }
    assert_equal 1000, filter(initial_capacity: 1e3).stats[:initial_capacity]
  end

  def test_nil_means_default
    assert_equal 0.01, filter(error_rate: nil, initial_capacity: nil, tightening: nil).stats[:error_rate]
  end

  def test_rejects_unknown_keywords_and_positional_arguments
    assert_raises(ArgumentError) { filter(capacity: 10) }
    assert_raises(ArgumentError) { filter(eror_rate: 0.1) }
    assert_raises(ArgumentError) { Filter.new(10_000, 0.01) }

    assert_raises(ArgumentError) { Filter.new({ error_rate: 0.1 }) } if RUBY_VERSION >= "3.0"
  end

  def test_extreme_but_valid_parameters
    f = fill(filter(error_rate: 1e-9, tightening: 0.001, initial_capacity: 2), 200)
    layers = f.stats[:layers]
    assert_operator layers.size, :>=, 6

    assert_in_delta 1e-18, layers.last[:target_error_rate], 1e-30
    assert(200.times.all? { |i| f.include?("key-#{i}") })
    assert_equal 0, f.count_possible_matches(Array.new(10_000) { |i| "absent-#{i}" })

    g = fill(filter(error_rate: 0.5, tightening: 0.99, initial_capacity: 1), 100)
    assert(100.times.all? { |i| g.include?("key-#{i}") })
  end

  def test_layers_double_and_respect_capacity
    f = fill(filter(initial_capacity: 1000), 100_002)
    layers = f.stats[:layers]
    assert_equal 7, layers.size
    assert_equal [1000, 2000, 4000, 8000, 16_000, 32_000, 64_000], layers.map { |l| l[:capacity] }
    assert(layers.all? { |l| l[:count] <= l[:capacity] })
    assert_equal 100_002, layers.sum { |l| l[:count] }
    assert(layers.all? { |l| l[:probe] == :mixed })
  end

  def test_too_large_constructor_rejected
    assert_raises(ArgumentError) { filter(initial_capacity: 10**12) }
    assert_raises(ArgumentError) { filter(error_rate: 1e-200, initial_capacity: 8192) }
  end

  def test_small_fpr_does_not_round_to_zero
    f = fill(filter(error_rate: 1e-18, initial_capacity: 10), 10)
    expected = f.stats[:layers][0][:estimated_error_rate]
    assert_operator expected, :>, 0.0
    assert_in_delta expected, f.stats[:estimated_error_rate], expected * 1e-10
  end

  def test_empty_filter_fpr_is_zero
    assert_equal 0.0, filter.stats[:estimated_error_rate]
  end

  def test_growth_failure_raises_and_leaves_the_filter_unchanged
    skip "needs a 64-bit size_t" if [0].pack("J").bytesize < 8
    layer = Reference::Layer.new(capacity: 2**40, count: 2**40, nbytes: 8, k: 3, probe: 0,
                                 bits: "\x01\0\0\0\0\0\0\0".b)
    dump = Reference.build_v2(error_rate: 0.01, tightening: 0.85, initial_capacity: 2**40,
                              total_count: 2**40, layers: [layer])
    f = Filter.load(dump)
    assert_raises(RangeError) { f.add("x") }
    refute f.include?("not-there")
    assert_raises(RangeError) { f.add_if_absent("not-there") }
    assert_equal dump, f.dump
    assert_equal 1, f.num_layers
  end

  def test_batch_block_called_after_return_is_rejected
    escaping = Object.new
    def escaping.each(&blk)
      @blk = blk
    end

    def escaping.blk
      @blk
    end

    f = filter
    f.add_all(escaping)
    assert_raises(RuntimeError) { escaping.blk.call("late") }
    assert_equal 0, f.count
    refute f.include?("late")

    assert_equal 0, f.count_possible_matches(escaping)
    assert_raises(RuntimeError) { escaping.blk.call("late") }
  end

  def test_batch_honors_array_subclass_iteration
    klass = Class.new(Array) do
      def each
        yield "custom"
      end
    end
    keys = klass.new(["unused"])
    f = filter
    assert_same f, f.add_all(keys)
    assert_equal 1, f.count
    assert f.include?("custom")
    assert_equal 1, f.count_possible_matches(keys)
  end

  def test_stats_shape_and_estimate
    f = fill(filter(initial_capacity: 1000), 10_000)
    s = f.stats
    assert_equal %i[total_count num_layers total_bytes total_bits total_bits_set fill_ratio error_rate
                    target_error_rate estimated_error_rate tightening initial_capacity layers], s.keys
    assert_equal %i[layer capacity count size_bytes num_hashes bits_set total_bits fill_ratio error_rate
                    target_error_rate estimated_error_rate probe], s[:layers][0].keys
    assert_equal s[:total_bytes] * 8, s[:total_bits]
    measured = measured_fpr(f, 200_000)
    assert_in_delta measured, s[:estimated_error_rate], measured * 0.5
  end

  def test_estimate_follows_bits_not_insert_calls
    f = filter
    10_000.times { f.add("same") }
    assert_operator f.stats[:estimated_error_rate], :<, 1e-12
  end

  def test_inspect_and_to_s_are_cheap_summaries
    f = fill(filter(initial_capacity: 100), 150)
    assert_match(/\A#<FastBloomFilter::Filter count=150 layers=2 bytes=\d+ error_rate=0.01>\z/, f.inspect)
    assert_equal f.inspect, f.to_s
    assert_equal "#<FastBloomFilter::Filter (uninitialized)>", Filter.allocate.inspect
  end

  def test_memsize_reports_native_memory
    require "objspace"
    f = filter(initial_capacity: 100_000)
    assert_operator ObjectSpace.memsize_of(f), :>=, f.stats[:total_bytes]
  end

  def test_uninitialized_objects_raise_instead_of_crashing
    f = Filter.allocate
    %i[count size num_layers stats dump clear].each do |m|
      assert_raises(RuntimeError) { f.public_send(m) }
    end
    %i[add << include? add_if_absent].each do |m|
      assert_raises(RuntimeError) { f.public_send(m, "x") }
    end
    assert_raises(RuntimeError) { f.add_all([]) }
    assert_raises(RuntimeError) { f.count_possible_matches([]) }
    assert_raises(RuntimeError) { f.merge!(filter) }
    assert_raises(RuntimeError) { filter.merge!(f) }
    assert_raises(RuntimeError) { f.dup }
  end

  def test_initialize_cannot_run_twice
    f = filter
    assert_raises(RuntimeError) { f.send(:initialize, error_rate: 0.5) }
    assert_equal 1, f.num_layers
  end

  def test_frozen_filters_reject_writes_but_allow_reads
    f = fill(filter, 10).freeze
    assert_raises(FrozenError) { f.add("x") }
    assert_raises(FrozenError) { f << "x" }
    assert_raises(FrozenError) { f.add_if_absent("x") }
    assert_raises(FrozenError) { f.clear }
    assert_raises(FrozenError) { f.merge!(filter) }
    assert_raises(FrozenError) { f.add_all(["x"]) }
    assert_raises(FrozenError) { f.add_all([]) }
    assert f.include?("key-1")
    assert_equal 10, f.count
    assert_kind_of Hash, f.stats
    assert_kind_of String, f.dump
  end

  def test_dup_and_clone_are_deep_and_independent
    f = fill(filter(initial_capacity: 100), 1000)
    [f.dup, f.clone].each do |copy|
      assert_equal f.dump, copy.dump
      copy.add("only-in-copy")
      assert copy.include?("only-in-copy")
      refute f.include?("only-in-copy")
      assert_equal 1000, f.count
    end
    f.add("only-in-original")
    refute f.dup.frozen?
    assert f.freeze.clone.frozen?
    assert_raises(FrozenError) { f.clone.add("x") }
  end

  def test_threads_adding_concurrently_lose_nothing
    f = filter(initial_capacity: 100)
    threads = Array.new(4) { |t| Thread.new { 5_000.times { |i| f.add("t#{t}-#{i}") } } }
    threads.each(&:join)
    assert_equal 20_000, f.count
    assert(4.times.all? { |t| 5_000.times.all? { |i| f.include?("t#{t}-#{i}") } })
  end

  def test_native_allocations_trigger_garbage_collection
    keys = Array.new(100) { |i| "k#{i}" }
    GC.start
    gc_before = GC.count
    200.times do
      f = Filter.new(initial_capacity: 1_000_000)
      keys.each { |k| f.add(k) }
    end
    assert_operator GC.count, :>, gc_before
    assert_operator ObjectSpace.each_object(Filter).count, :<, 200
  end
end
