# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
$LOAD_PATH.unshift __dir__
require "fast_bloom_filter"
require "minitest/autorun"
require "set"
require "support/reference"

module FilterHelpers
  Filter = FastBloomFilter::Filter
  FIXTURES = File.expand_path("fixtures", __dir__)

  def filter(**opts)
    Filter.new(**opts)
  end

  def fill(f, n, prefix = "key-")
    n.times { |i| f.add("#{prefix}#{i}") }
    f
  end

  def measured_fpr(f, n, prefix = "absent-")
    n.times.count { |i| f.include?("#{prefix}#{i}") }.fdiv(n)
  end

  def fixture(name)
    File.binread(File.join(FIXTURES, "#{name}.bin"))
  end
end
