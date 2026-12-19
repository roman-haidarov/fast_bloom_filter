# frozen_string_literal: true

require "fast_bloom_filter"
require "objspace"
require "set"

def section(title)
  puts
  puts title
  puts "-" * title.size
end

section "Basics"
filter = FastBloomFilter::Filter.new(error_rate: 0.01)
filter << "alice@example.com"
filter.add("bob@example.com")
puts "include?(alice)  => #{filter.include?('alice@example.com')}  (always true once added)"
puts "include?(carol)  => #{filter.include?('carol@example.com')} (false means absent from this filter)"
puts "add_if_absent(bob)   => #{filter.add_if_absent('bob@example.com')}"
puts "add_if_absent(carol) => #{filter.add_if_absent('carol@example.com')}"
puts filter.inspect

section "Growth: each layer doubles in capacity with a tighter target"
filter = FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 1000)
20_000.times { |i| filter.add("user#{i}@example.com") }
filter.stats[:layers].each do |l|
  printf("layer %d  capacity %6d  count %6d  %6d bytes  k=%2d  target FPR %.5f%%\n",
         l[:layer], l[:capacity], l[:count], l[:size_bytes], l[:num_hashes],
         100 * l[:target_error_rate])
end

section "False-positive rate: a probability, measured here on absent keys"
probes = 200_000
hits = probes.times.count { |i| filter.include?("absent#{i}@example.com") }
printf("nominal target %.3f%%  estimated from fill %.3f%%  measured %.3f%%\n",
       100 * filter.stats[:target_error_rate], 100 * filter.stats[:estimated_error_rate],
       100.0 * hits / probes)

section "Memory for 100,000 e-mail addresses (approximate, ObjectSpace)"
emails = Array.new(100_000) { |i| "user#{i}@example.com" }
bloom = FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 100_000).add_all(emails)
GC.start
before = ObjectSpace.memsize_of_all
set = Set.new(emails.map(&:dup))
GC.start
set_bytes = ObjectSpace.memsize_of_all - before
printf("Set: ~%d KB   filter: ~%d KB\n", set_bytes / 1024, ObjectSpace.memsize_of(bloom) / 1024)
puts "(the filter answers only \"maybe present\" or \"absent\"; it cannot list its keys)"
set.clear

section "Serialization"
blob = bloom.dump
copy = FastBloomFilter::Filter.load(blob)
puts "dump: #{blob.bytesize} bytes, all keys present after load: " \
     "#{emails.all? { |e| copy.include?(e) }}"

section "Merging"
a = FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 1000)
b = FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 1000)
300.times { |i| a.add("a#{i}") }
300.times { |i| b.add("b#{i}") }
a.merge!(b)
puts "merged: count=#{a.count}, b's keys present: #{300.times.all? { |i| a.include?("b#{i}") }}"
begin
  a.merge!(FastBloomFilter::Filter.new(error_rate: 0.001, initial_capacity: 1000))
rescue ArgumentError => e
  puts "different parameters: ArgumentError (#{e.message})"
end
