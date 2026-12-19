# frozen_string_literal: true

require "fast_bloom_filter"

REPEAT = Integer(ENV.fetch("REPEAT", 7))
N = Integer(ENV.fetch("N", 1_000_000))

def median(xs)
  s = xs.sort
  s[s.size / 2]
end

def measure(ops)
  times = Array.new(REPEAT) do
    state = yield(:setup)
    GC.start
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield(:run, state)
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
  end
  [times.min * 1e9 / ops, median(times) * 1e9 / ops]
end

def report(name, (min, med))
  printf("%-36s %11.1f %11.1f\n", name, min, med)
end

short = Array.new(N) { |i| "user-#{i}@example.com" }
missing = Array.new(N) { |i| "absent-#{i}@example.com" }
long = Array.new(N / 5) { |i| ("x" * 240) + i.to_s.rjust(16, "0") }

puts "fast_bloom_filter #{FastBloomFilter::VERSION}, ruby #{RUBY_VERSION} (#{RUBY_PLATFORM})"
puts "N=#{N}, REPEAT=#{REPEAT}"
puts
printf("%-36s %11s %11s\n", "ns per operation", "min", "median")

report("add, short keys (growing filter)", measure(N) { |phase, f|
  next FastBloomFilter::Filter.new if phase == :setup
  short.each { |k| f.add(k) }
})

report("add, short keys (pre-sized)", measure(N) { |phase, f|
  next FastBloomFilter::Filter.new(initial_capacity: N) if phase == :setup
  short.each { |k| f.add(k) }
})

report("add, 256-byte keys", measure(long.size) { |phase, f|
  next FastBloomFilter::Filter.new if phase == :setup
  long.each { |k| f.add(k) }
})

report("add_all, short keys", measure(N) { |phase, f|
  next FastBloomFilter::Filter.new if phase == :setup
  f.add_all(short)
})

grown = FastBloomFilter::Filter.new
short.each { |k| grown.add(k) }

report("include? hit (#{grown.num_layers} layers)", measure(N) { |phase|
  next if phase == :setup
  short.each { |k| grown.include?(k) }
})

report("include? miss (#{grown.num_layers} layers)", measure(N) { |phase|
  next if phase == :setup
  missing.each { |k| grown.include?(k) }
})

report("count_possible_matches, misses", measure(N) { |phase|
  next if phase == :setup
  grown.count_possible_matches(missing)
})

presized = FastBloomFilter::Filter.new(initial_capacity: N)
short.each { |k| presized.add(k) }

report("include? miss (1 layer)", measure(N) { |phase|
  next if phase == :setup
  missing.each { |k| presized.include?(k) }
})

merge_capacity = [N, 1_000_000].max
merge_base = FastBloomFilter::Filter.new(initial_capacity: merge_capacity)
merge_other = FastBloomFilter::Filter.new(initial_capacity: merge_capacity)
merge_base.add("merge-left")
merge_other.add("merge-right")
report("merge!, #{merge_base.stats[:total_bytes]} bytes", measure(1) { |phase, f|
  next FastBloomFilter::Filter.new(initial_capacity: merge_capacity).tap { |f| f.add("merge-left") } if phase == :setup
  f.merge!(merge_other)
})

report("Filter.new (default capacity)", measure(10_000) { |phase|
  next if phase == :setup
  10_000.times { FastBloomFilter::Filter.new }
})

blob = grown.dump
report("dump (#{grown.num_layers} layers, per call)", measure(1) { |phase|
  next if phase == :setup
  grown.dump
})
report("load (#{grown.num_layers} layers, per call)", measure(1) { |phase|
  next if phase == :setup
  FastBloomFilter::Filter.load(blob)
})

puts
fp = missing.count { |k| grown.include?(k) }
printf("growing filter: %d bytes, %d layers, measured FPR %.4f%% (target %.2f%%)\n",
       grown.stats[:total_bytes], grown.num_layers, 100.0 * fp / N, 100 * 0.01)
fp = missing.count { |k| presized.include?(k) }
printf("pre-sized filter: %d bytes, measured FPR %.4f%%\n",
       presized.stats[:total_bytes], 100.0 * fp / N)
