# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.2.0] - 2026-12-19

A correctness release. Earlier versions could crash the process, return false negatives
and exceed its false positive target without saying so; 2.2 fixes these,
which changes some public behavior.

### Breaking changes
- `merge!` is strict: both filters must have the same `error_rate`,
  `tightening` and `initial_capacity`, and for every common layer the two
  counts together must fit its capacity. Otherwise it raises `ArgumentError`
  and leaves the receiver unchanged. Earlier versions ORed the layers regardless, which
  could push the real false positive rate past 20% while `stats` reported
  under 1%.
- `Filter.new` raises `ArgumentError` for unknown keywords, positional
  arguments, `error_rate` or `tightening` outside (0, 1) (NaN included) and
  `initial_capacity` below 1 or not integral (integral Floats are accepted).
  Invalid types or overflowing values may raise `TypeError` or `RangeError`.
  Ruby 2.7 also accepts a final options Hash. Earlier versions ignored typos and accepted
  values such as `initial_capacity: -5`, which produced a filter that matched
  everything.
- `add` and `<<` return the filter (were `true`); `clear` returns the filter
  (was `nil`).
- `add_all` and `count_possible_matches` take keys like `add` does: Strings
  or objects with `to_str`. They no longer call `to_s`, so Symbols and
  Integers raise `TypeError`.
- `dump` writes serialization format 2, with a checksum and the hash scheme
  of each layer. 2.1 cannot read it. 2.2 reads compatible little-endian
  2.1 dumps.
- New filters lay out their bits differently (revised sizing, a new probe
  scheme, layers of at least 1024 bits). This only matters to code that
  inspects the raw bits.
- `inspect` is implemented in C and has a new format.

### Fixed
- Crashes: `dup`, `clone` and methods on `Filter.allocate` objects could
  segfault; `load` crashed on a dump with zero layers or a zero-sized layer.
- `clone` returned an empty filter, so every key was missing. `dup` and
  `clone` now copy all layers.
- Frozen filters could be modified; they now raise `FrozenError`.
- `load` accepted malformed input (zero or huge hash counts, zero capacity,
  counts above capacity, truncated data). It now checks the checksum and
  structural and modern layer invariants, raising `ArgumentError` for
  invalid data. Correct legacy
  little-endian dumps remain readable.
- Small layers (for example `initial_capacity: 1`) had false positive rates
  of 6-14% at a 1% target. Double hashing modulo a small `m` repeats probe
  patterns; positions now come from all 128 bits of the hash.
- Layer sizes and hash counts use the standard sizing model for the chosen
  number of hashes, with a small nonzero relative floor for deep layers.
- `estimated_error_rate` is computed from the bits actually set, with
  numerically stable aggregation. It reflects occupancy even with duplicate
  keys and after merges; it remains a probabilistic estimate.
- Memory is allocated through Ruby (`ruby_xmalloc`), so the GC sees it and
  `ObjectSpace.memsize_of` reports it. Operations stage allocations before
  changing filter contents; count and size limits are checked before
  committing mutations.
- Sizes are checked for overflow everywhere; growth past the largest layer
  raises `RangeError`.

### Added
- `stats` keys `error_rate` (back from 2.0, alias of `target_error_rate`),
  `tightening`, `initial_capacity` and, per layer, `probe`.

### Performance
- Each key is hashed once rather than once per layer. In the README
  benchmark, absent-key lookups in a six-layer filter take about 27% less
  time.
- Array `add_all` and `count_possible_matches` run in C, with substantial
  speedups on array-based workloads.
- `dump` and `load` compute a checksum; load validates geometry and bitmaps.
  Serialization is slower than in 2.1.
- Ordinary Arrays use native batch loops. Other iterables use Ruby-managed
  blocks so their lifetime is independent of the native stack.

### Removed
- The development dependency on bundler and the unused `exe` directory
  setting from the gemspec.

## [2.1.0] - 2026-03-24

### ⚡ Performance Optimizations

### Changed
- **Performance improvements**: Optimized C extension implementation
- **Memory efficiency**: Improved memory usage from ~332KB to ~242KB for 100K elements (~27% reduction)
- **Speed boost**: Add operations now consistently ~5x faster than Ruby Set (up from ~4.7x)
- Better overall stability and performance characteristics across multiple benchmark runs

### Technical Details
- Enhanced C code optimization in hash functions and bit operations
- More efficient memory allocation and management
- Improved layer scaling algorithm for better memory utilization
- Reduced temporary allocations during hash computation

### Benchmarks (100K elements)
- **Before**: Add: ~5.5ms, Memory: ~332KB
- **After**: Add: ~5.4ms, Memory: ~242KB
- Consistent 5x+ speedup vs Ruby Set across multiple runs

## [2.0.0] - 2026-02-12

### 🚀 Major Release - Scalable Bloom Filter

This is a **breaking change** that transforms FastBloomFilter into a scalable, dynamic data structure.

### Added
- **Scalable Architecture**: Filter now grows automatically by adding layers
- **No Upfront Capacity**: No need to specify capacity - just set error_rate
- **Multi-Layer System**: Each layer has progressively tighter error rates
- **Smart Growth Strategy**: Growth factor starts at 2x and decreases (like Go slices)
- **Layer Statistics**: Detailed per-layer stats via `stats` method
- **New API**: `Filter.new(error_rate: 0.01, initial_capacity: 1024)`
- `num_layers` method to check how many layers are active
- Enhanced `merge!` to combine filters with all their layers

### Changed
- **BREAKING**: Constructor now uses keyword arguments: `Filter.new(error_rate: 0.01)` instead of `Filter.new(capacity, error_rate)`
- **BREAKING**: `stats` now returns multi-layer information with `:layers` array
- **BREAKING**: Helper methods changed: `for_emails(error_rate: 0.001)` instead of `for_emails(capacity)`
- Memory allocation is now dynamic and grows on-demand
- `inspect` output now shows layer count and total elements

### Technical Details
- Based on "Scalable Bloom Filters" (Almeida et al., 2007)
- Each layer uses error_rate * (1 - r) * r^i formula
- Default tightening factor (r) = 0.85
- Growth factors: 2x → 1.75x → 1.5x → 1.25x as layers increase
- Layers are checked from newest to oldest for better cache locality

### Migration Guide

**v1.x code:**
```ruby
bloom = FastBloomFilter::Filter.new(10_000, 0.01)
bloom = FastBloomFilter.for_emails(100_000)
```

**v2.x code:**
```ruby
bloom = FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 1000)
bloom = FastBloomFilter.for_emails(error_rate: 0.001, initial_capacity: 10_000)
bloom = FastBloomFilter::Filter.new(error_rate: 0.01)
```

### Performance
- Same O(k) complexity for add/lookup
- Slightly higher memory overhead due to layer management
- Better memory efficiency for unknown/growing datasets
- No performance degradation as filter grows

---

## [1.0.0] - 2026-02-09

### Added
- Initial release of FastBloomFilter
- High-performance C implementation of Bloom Filter
- Basic operations: `add`, `include?`, `clear`
- Batch operations: `add_all`, `count_possible_matches`
- Merge functionality with `merge!`
- Statistics via `stats` method
- Helper methods: `for_emails`, `for_urls`
- Comprehensive test suite
- Performance benchmarks
- Full documentation

### Features
- 20-50x less memory usage compared to Ruby Set
- Configurable false positive rate
- Thread-safe operations
- Memory-efficient bit array implementation
- MurmurHash3 for fast hashing
