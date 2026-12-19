# frozen_string_literal: true

require "test_helper"
require "json"

class SerializationTest < Minitest::Test
  include FilterHelpers

  V1_FIXTURES = %w[v1_default v1_small_capacity v1_tight v1_overfilled_merge].freeze

  def meta(name)
    JSON.parse(File.read(File.join(FIXTURES, "#{name}.json")))
  end

  def test_round_trip
    f = fill(filter(error_rate: 0.001, initial_capacity: 100, tightening: 0.7), 5000)
    dump = f.dump
    assert_equal Encoding::BINARY, dump.encoding
    g = Filter.load(dump)
    assert_equal dump, g.dump
    assert_equal f.stats, g.stats
    assert(5000.times.all? { |i| g.include?("key-#{i}") })
    g.add("more")
    assert g.include?("more")
  end

  def test_round_trip_with_gc_compaction
    skip "GC.compact is unavailable" unless GC.respond_to?(:compact)

    f = fill(filter(initial_capacity: 50), 500)
    blob = f.dump
    GC.compact
    loaded = Filter.load(blob)
    GC.compact
    assert_equal blob, loaded.dump
    assert_equal blob, loaded.dup.dump
    assert(500.times.all? { |i| loaded.include?("key-#{i}") })
  end

  def test_layout_matches_the_documented_format
    f = fill(filter(initial_capacity: 10), 25)
    r = Reference.parse(f.dump)
    assert_equal 2, r[:format]
    assert_equal [0.01, 0.85, 10, 25], r.values_at(:error_rate, :tightening, :initial_capacity, :total_count)
    assert_equal [10, 20], r[:layers].map(&:capacity)
    assert_equal [1, 1], r[:layers].map(&:probe)
    assert_equal f.dump, Reference.with_checksum(f.dump.byteslice(0...-8))
  end

  def test_bit_positions_match_the_reference
    keys = Array.new(40) { |len| "k" * len } + ["", "\0\0", "ключ", "x" * 1000]
    [1, 8, 100, 8192].product([0.1, 0.01, 0.000001]).each do |capacity, error_rate|
      f = filter(initial_capacity: capacity, error_rate: error_rate)
      layer = Reference.parse(f.dump)[:layers].first
      keys.each do |key|
        f.clear.add(key)
        bits = Reference.parse(f.dump)[:layers].first.bits
        expected = Reference.positions(key, layer.nbytes * 8, layer.k, :mixed).uniq.sort
        assert_equal expected, Reference.set_bits(bits), "capacity=#{capacity} k=#{layer.k} key=#{key.bytesize}B"
      end
    end
    [[64, 1], [72, 7], [120, 20], [8000, 9], [98_760, 13]].each do |m, k|
      keys.each do |key|
        layer = Reference::Layer.new(capacity: 10, count: 0, nbytes: m / 8, k: k, probe: 0)
        blob = Reference.build_v2(error_rate: 0.01, tightening: 0.85, initial_capacity: 10,
                                  total_count: 0, layers: [layer])
        f = Filter.load(blob).add(key)
        bits = Reference.parse(f.dump)[:layers].first.bits
        assert_equal Reference.positions(key, m, k, :legacy).uniq.sort, Reference.set_bits(bits)
      end
    end
  end

  def test_v1_dumps_answer_exactly_as_2_1_0
    V1_FIXTURES.each do |name|
      m = meta(name)
      f = Filter.load(fixture(name))
      assert_equal m["keys"], f.count
      assert(f.stats[:layers].all? { |l| l[:probe] == :legacy })
      present = (0...m["probes"]).select { |i| f.include?("#{m['probe_prefix']}#{i}") }
      assert_equal m["present_probe_indices"], present, name
    end
  end

  def test_v1_dumps_keep_every_key
    { "v1_default" => 20_000, "v1_small_capacity" => 300, "v1_tight" => 5000 }.each do |name, n|
      f = Filter.load(fixture(name))
      assert(n.times.all? { |i| f.include?("key-#{i}") }, name)
    end
    merged = Filter.load(fixture("v1_overfilled_merge"))
    assert(6000.times.all? { |i| merged.include?("key-#{i}") })
  end

  def test_v1_filters_grow_with_new_layers_and_resave_as_v2
    f = Filter.load(fixture("v1_tight"))
    legacy_layers = f.num_layers
    fill(f, 10_000, "new-")
    probes = f.stats[:layers].map { |l| l[:probe] }
    assert_equal [:legacy] * legacy_layers, probes.first(legacy_layers)
    assert_equal [:mixed], probes.drop(legacy_layers).uniq
    g = Filter.load(f.dump)
    assert_equal 2, Reference.parse(f.dump)[:format]
    assert(5000.times.all? { |i| g.include?("key-#{i}") })
    assert(10_000.times.all? { |i| g.include?("new-#{i}") })
    assert_equal probes, g.stats[:layers].map { |l| l[:probe] }
  end

  def test_estimate_reveals_overfilled_layers_from_2_1_0_merges
    f = Filter.load(fixture("v1_overfilled_merge"))
    measured = measured_fpr(f, 100_000)
    assert_operator measured, :>, 0.05
    assert_operator f.stats[:estimated_error_rate], :>, 0.05
  end

  def test_v1_layers_larger_than_one_gib_are_accepted_by_the_size_check
    dump = fixture("v1_default").b
    dump[64, 8] = [(1 << 30) + 8].pack("Q<")
    err = assert_raises(ArgumentError) { Filter.load(dump) }
    assert_match(/truncated|out of range/, err.message)
  end

  def v2_sample
    fill(filter(initial_capacity: 100), 150).dump
  end

  def patched_v2(offset, packed)
    body = v2_sample.byteslice(0...-8)
    body[offset, packed.bytesize] = packed
    Reference.with_checksum(body)
  end

  def test_rejects_malformed_v2
    cases = {
      "checksum" => v2_sample.tap { |d| d[100] = (d[100].ord ^ 1).chr },
      "truncated" => v2_sample[0...-1],
      "trailing" => Reference.with_checksum(v2_sample.byteslice(0...-8) + "x"),
      "version" => patched_v2(4, [3].pack("L<")),
      "error_rate NaN" => patched_v2(8, [Float::NAN].pack("E")),
      "error_rate 1" => patched_v2(8, [1.0].pack("E")),
      "tightening 0" => patched_v2(16, [0.0].pack("E")),
      "initial_capacity 0" => patched_v2(24, [0].pack("Q<")),
      "total below layers" => patched_v2(32, [1].pack("Q<")),
      "zero layers" => patched_v2(40, [0].pack("Q<")),
      "too many layers" => patched_v2(40, [1001].pack("Q<")),
      "capacity 0" => patched_v2(48, [0].pack("Q<")),
      "count > capacity" => patched_v2(56, [101].pack("Q<")),
      "size 0" => patched_v2(64, [0].pack("Q<")),
      "size huge" => patched_v2(64, [2**62].pack("Q<")),
      "k 0" => patched_v2(72, [0].pack("L<")),
      "k 21" => patched_v2(72, [21].pack("L<")),
      "k -1" => patched_v2(72, [0xFFFFFFFF].pack("L<")),
      "probe 2" => patched_v2(76, [2].pack("L<")),
    }
    cases.each do |label, data|
      assert_raises(ArgumentError, label) { Filter.load(data) }
    end
  end

  def test_rejects_malformed_v1
    base = fixture("v1_small_capacity").b
    patch = ->(off, packed) { base.dup.tap { |d| d[off, packed.bytesize] = packed } }
    cases = {
      "empty" => "",
      "short header" => base[0, 47],
      "padding" => patch.(4, [1].pack("L<")),
      "zero layers" => patch.(40, [0].pack("Q<")),
      "size 0" => patch.(64, [0].pack("Q<")),
      "k 0" => patch.(72, [0].pack("L<")),
      "probe set" => patch.(76, [1].pack("L<")),
      "capacity 0" => patch.(48, [0].pack("Q<")),
      "trailing" => base + "x",
      "truncated" => base[0...-1],
    }
    cases.each do |label, data|
      assert_raises(ArgumentError, label) { Filter.load(data) }
    end
  end

  def test_modern_round_trip_after_sparse_merge
    a = fill(filter(initial_capacity: 100), 20, "a-")
    b = fill(filter(initial_capacity: 100), 50, "b-")
    a.merge!(b)
    restored = Filter.load(a.dump)
    assert_equal a.dump, restored.dump
    assert_equal 70, restored.count
    assert_equal 70, restored.stats[:layers].sum { |l| l[:count] }
  end

  def test_modern_dump_semantic_consistency
    f = fill(filter(initial_capacity: 100), 50)
    parsed = Reference.parse(f.dump)
    config = parsed.slice(:error_rate, :tightening, :initial_capacity, :total_count, :layers)
    assert_raises(ArgumentError) do
      Filter.load(Reference.build_v2(**config.merge(total_count: f.count + 1)))
    end
    layer = parsed[:layers][0].dup
    layer.capacity += 1
    assert_raises(ArgumentError) do
      Filter.load(Reference.build_v2(**config.merge(layers: [layer])))
    end
  end

  def test_load_string_conversion
    f = fill(filter(initial_capacity: 100), 50)
    wrapper = Struct.new(:data) { def to_str; data; end }.new(f.dump)
    assert_equal f.dump, Filter.load(wrapper).dump
    refute wrapper.data.frozen?, "loading must not freeze the caller's string"
  end

  def test_load_requires_a_string
    assert_raises(TypeError) { Filter.load(nil) }
    assert_raises(TypeError) { Filter.load(123) }
  end

  def test_fuzzed_dumps_never_crash
    rng = Random.new(1234)
    v1 = fixture("v1_small_capacity").b
    v2_body = v2_sample.byteslice(0...-8)
    3000.times do |iteration|
      data = iteration.even? ? v1.dup : v2_body.dup
      rng.rand(1..4).times do
        case data.empty? ? 2 : rng.rand(3)
        when 0 then data.setbyte(rng.rand(data.bytesize), rng.rand(256))
        when 1 then data = data.byteslice(0, rng.rand(data.bytesize))
        else data << rng.bytes(rng.rand(1..16))
        end
      end
      data = Reference.with_checksum(data) if iteration.odd?
      begin
        f = Filter.load(data)
      rescue ArgumentError
        next
      end
      f.include?("probe")
      f.stats
      Filter.load(f.dump)
      begin
        f.add("probe")
      rescue RangeError
      end
    end
  end
end
