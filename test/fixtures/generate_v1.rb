# frozen_string_literal: true

require "fast_bloom_filter"
require "json"

abort "needs fast_bloom_filter 2.1.0" unless FastBloomFilter::VERSION == "2.1.0"

PROBES = 20_000
dir = __dir__

def build(opts, keys)
  f = FastBloomFilter::Filter.new(**opts)
  keys.times { |i| f.add("key-#{i}") }
  f
end

fixtures = {
  "v1_default" => -> { build({}, 20_000) },
  "v1_small_capacity" => -> { build({ error_rate: 0.01, initial_capacity: 1 }, 300) },
  "v1_tight" => -> { build({ error_rate: 0.001, initial_capacity: 100, tightening: 0.5 }, 5_000) },
  "v1_overfilled_merge" => lambda {
    a = build({ initial_capacity: 1_000 }, 3_000)
    b = FastBloomFilter::Filter.new(initial_capacity: 1_000)
    3_000.times { |i| b.add("key-#{i + 3_000}") }
    a.merge!(b)
  },
}

fixtures.each do |name, make|
  filter = make.call
  File.binwrite(File.join(dir, "#{name}.bin"), filter.dump)
  meta = {
    "keys" => filter.count,
    "probe_prefix" => "probe-",
    "probes" => PROBES,
    "present_probe_indices" => (0...PROBES).select { |i| filter.include?("probe-#{i}") },
  }
  File.write(File.join(dir, "#{name}.json"), JSON.pretty_generate(meta) + "\n")
  puts "#{name}: #{filter.num_layers} layers, #{filter.count} keys, #{meta['present_probe_indices'].size} probe hits"
end
