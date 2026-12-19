# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"
require "rake/extensiontask"

Rake::ExtensionTask.new("fast_bloom_filter") do |ext|
  ext.lib_dir = "lib/fast_bloom_filter"
  ext.ext_dir = "ext/fast_bloom_filter"
end

Rake::TestTask.new(:test) do |t|
  t.libs << "test" << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
  t.warning = true
end

desc "Run benchmarks (not part of the test suite)"
task bench: :compile do
  ruby "-Ilib bench/benchmark.rb"
end

task default: %i[compile test]

task console: :compile do
  require "irb"
  require "fast_bloom_filter"
  ARGV.clear
  IRB.start
end
