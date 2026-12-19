# FastBloomFilter

[![Gem Version](https://badge.fury.io/rb/fast_bloom_filter.svg)](https://badge.fury.io/rb/fast_bloom_filter)

A scalable Bloom filter for Ruby, written in C. It answers "was this key
added?" with **no false negatives** for a valid filter and a configurable
**target false-positive probability**, using a few bits per key. It grows as keys are added, so you do
not have to know the final size up front.

Based on ["Scalable Bloom Filters"](https://doi.org/10.1016/j.ipl.2006.10.007)
(Almeida, Baquero, Preguiça, Hutchison, 2007). No runtime dependencies.

## Installation

```ruby
gem "fast_bloom_filter"
```

Requires Ruby >= 2.7 and a C compiler.

## Quick start

```ruby
require "fast_bloom_filter"

filter = FastBloomFilter::Filter.new(error_rate: 0.01)

filter.add("user@example.com")
filter << "another@example.com"

filter.include?("user@example.com")
filter.include?("nobody@example.com")

filter.add_if_absent("user@example.com")
filter.add_if_absent("new@example.com")

filter.add_all(%w[a@example.com b@example.com])
filter.count_possible_matches(%w[a@example.com x@y.z])

100_000.times { |i| filter.add("user#{i}@test.com") }
filter.count
filter.num_layers
filter.inspect
```

## What the answers mean

* `include?` returning **false** means the key is absent from the current
  filter's recorded keys (since the last clear, or in the loaded snapshot).
* `include?` returning **true** means the key *may* have been added. For
  keys not inserted, the configured `error_rate` is a design target under
  the usual random-hash model, not a deterministic guarantee or measured
  rate. Actual rates vary by sample, configuration and hash distribution.
* The target is distributed while the filter grows: layer *i* is built for a false
  positive rate of `error_rate × (1 − tightening) × tightening^i`, and these
  terms form a geometric budget (subject to the small numerical floor
  described below). A full first layer is sized for approximately
  `error_rate × (1 − tightening)`; an underfilled layer generally has an
  even lower probability.
* `count` is the number of **insertions**, not the number of distinct keys:
  `add` counts a key every time it is called. `add_if_absent` does not count
  keys the filter already reports as present (which also skips the rare new
  key that is a false positive).
* Keys are Strings, or objects that convert with `to_str`. They are compared
  by their bytes; the encoding is ignored. Symbols, Integers and `nil` raise
  `TypeError`. Convert them explicitly (`key.to_s`), and normalize keys
  yourself if needed (for example `email.downcase`).
* The hash function (MurmurHash3, fixed seed) is not built to resist
  adversarial input: someone who can choose many keys can raise the false
  positive rate. Do not use the filter as a security boundary.

## Parameters

```ruby
FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 8192, tightening: 0.85)
```

| keyword            | range                        | default | meaning |
|--------------------|------------------------------|---------|---------|
| `error_rate`       | 0 < x < 1                    | 0.01    | nominal false-positive target |
| `initial_capacity` | Integer >= 1 (integral Float accepted) | 8192 | keys in the first layer; each later layer holds twice as many as the one before |
| `tightening`       | 0 < x < 1                    | 0.85    | how much stricter each new layer is; lower values make deeper layers larger |

Unknown keywords, positional arguments on Ruby 3+ and invalid parameter
values raise `ArgumentError`, `TypeError` or `RangeError` as appropriate.
Ruby 2.7 also accepts a final options Hash; `nil` means the default. Helpers:
`FastBloomFilter.for_emails` (error rate 0.001) and `FastBloomFilter.for_urls`
(error rate 0.01), both with `initial_capacity: 10_000` and the same keywords.

Choosing `initial_capacity` close to the expected number of keys gives the
smallest and fastest filter. A filter that starts small and grows to the same
number of keys uses somewhat more memory, and every lookup of an absent key
checks every layer.

Each layer picks its number of hash functions *k* (1 to 20) and its size *m*
from the standard approximate sizing model `p ≈ (1 − e^(−kn/m))^k`.
Layers are at least 1024 bits:
below that the formula underestimates the real rate. The target of a layer
never goes below `error_rate × 1e-9`; this floor adds at most
`error_rate × 1e-6` to the total. A single layer is limited to 2^36 bits
(8 GiB, or a smaller architecture-dependent limit); growing past that
raises `RangeError` and leaves the filter's logical contents unchanged.
Very small targets that cannot fit within that limit are rejected.

## Merging

`merge!(other)` adds every recorded key of `other` to the receiver. For modern
filters it preserves the configured sizing budget, so it is strict:

* both filters must have been created with the same `error_rate`,
  `tightening` and `initial_capacity`;
* for every common layer, capacity, bit-array size, hash count and probe
  scheme must match, and the two counts together must fit its capacity;
* layers that only `other` has are copied.

Otherwise it raises `ArgumentError` and leaves the receiver unchanged. In
practice this suits merging filters that are small compared to their
capacity, such as shards filled in parallel with a generous
`initial_capacity`. To combine full filters, add the keys again instead.

```ruby
a = FastBloomFilter::Filter.new(initial_capacity: 1_000_000)
b = FastBloomFilter::Filter.new(initial_capacity: 1_000_000)
a.add("x")
b.add("y")
a.merge!(b)
```

## Serialization

```ruby
blob = filter.dump
copy = FastBloomFilter::Filter.load(blob)
```

`load` verifies the format-2 checksum before allocating layers, validates
metadata, growth geometry, insertion counts and bitmap consistency, and
raises `ArgumentError` for invalid or truncated data. The checksum detects
accidental corruption; it is not authentication. Format 1 has no checksum,
so not all corruption is detectable in legacy dumps.

| dump written by | read by 3.x | notes |
|-----------------|-------------|-------|
| 3.x (format 2)  | yes         | layout and hash scheme are kept exactly |
| 2.1 (format 1, little-endian producer) | yes | old layers retain their original probe scheme and the same answers as 2.1 |
| 3.x, read by 2.1 | no         | 2.1 raises `ArgumentError` on format 2 (2.0 had no `load`) |

A filter loaded from a 2.1 dump keeps working: new layers use the current
scheme, and `dump` writes format 2 with each layer's scheme recorded. Layers
with different schemes cannot be merged. Dumps of filters that 2.x
`merge!` overfilled keep their higher real false positive rate.
`stats[:estimated_error_rate]` approximates it. Imported legacy layers retain
their historical geometry and counts, including clamped counts from old
merges; their nominal target is not a guarantee. Old format-1 dumps from
big-endian producers used native byte order in the hash, so rebuild those
filters from the source keys instead. Format 2 uses canonical little-endian
hashing and serialization.

## Statistics

```ruby
filter = FastBloomFilter::Filter.new(error_rate: 0.01, initial_capacity: 1000)
1500.times { |i| filter.add("item#{i}") }
filter.stats
```

Example output:

```text
{total_count: 1500, num_layers: 2, total_bytes: 5163, total_bits: 41304,
 total_bits_set: 11143, fill_ratio: 0.2698,
 error_rate: 0.01, target_error_rate: 0.01, estimated_error_rate: 0.00148,
 tightening: 0.85, initial_capacity: 1000,
 layers: [{layer: 0, capacity: 1000, count: 1000, size_bytes: 1693, num_hashes: 9,
           bits_set: 6564, total_bits: 13544, fill_ratio: 0.4846,
           error_rate: 0.0015, target_error_rate: 0.0015,
           estimated_error_rate: 0.00148, probe: :mixed},
          {layer: 1, capacity: 2000, count: 500, ...}]}
```

`target_error_rate` (alias `error_rate`) is what a layer was built for.
`estimated_error_rate` is computed from the bits actually set,
`(bits_set / total_bits)^k` per layer. It is an estimate of the probability,
not a measurement, and it does not depend on `count`. The combined estimate
uses numerically stable probability calculations; it still assumes
approximately independent probes and layers.

## Concurrency

Native filter operations run under Ruby's global VM lock (MRI); concurrent
`add` and `include?` calls on String keys do not corrupt the filter.
User-defined conversions and arbitrary Enumerable callbacks can run Ruby code.
A sequence of calls is not atomic: `add_if_absent` does check-and-add as one
step, `include?` followed by `add` does not. `add_all` and
`count_possible_matches` are not atomic either: if a key raises, the keys
before it stay added. Ordinary Arrays use the native batch path; other
iterables use Ruby-managed synchronous iteration. The extension is not marked Ractor-safe, so use it from
the main Ractor only.

## Use cases

### A fast path for a complete, stable dataset

A negative result can avoid an expensive exact lookup only when the filter
is known to contain every key in the dataset being queried (for example an
immutable snapshot). A positive result must still be checked in the
authoritative store when exact membership is required.

For Rails signups, enforce uniqueness with a database unique index. A
process-local filter may be stale or incomplete; it cannot establish that a
live database does not contain an email, and must not replace the unique
constraint or transactional checks.

### Skipping work already done

```ruby
seen = FastBloomFilter.for_urls
urls.each do |url|
  next unless seen.add_if_absent(url)
  crawl(url)
end
```

A false positive here skips a URL that was never crawled. Use the filter
only where occasional skipped work is acceptable.

## Performance

Run the same benchmark for each version with `ruby -Ilib bench/benchmark.rb`
(or `rake bench`). Example results from Ruby 3.3.13 on x86_64 Linux,
`N=300000 REPEAT=5`, median of five runs, default parameters unless
specified. This is one machine and workload, not a portable guarantee.

| Operation                            | 2.1.0        | 3.0.0        |
|--------------------------------------|--------------|--------------|
| `add` (growing filter)               | 64.2 ns      | 50.4 ns      |
| `add` (pre-sized)                    | 65.0 ns      | 54.1 ns      |
| `add` (256-byte keys)                | 157.9 ns     | 149.3 ns     |
| `add_all` (Array)                    | 71.6 ns      | 24.5 ns      |
| `include?` hit, 6 layers             | 83.6 ns      | 70.4 ns      |
| `include?` miss, 6 layers            | 163.8 ns     | 120.3 ns     |
| `include?` miss, 1 layer             | 59.7 ns      | 58.1 ns      |
| `count_possible_matches` (Array, misses) | 173.3 ns | 91.5 ns      |
| `Filter.new` (default capacity)      | 0.66 µs      | 2.15 µs      |
| `dump` / `load`, ~0.96 MB            | 0.051 / 0.051 ms | 0.138 / 0.269 ms |

The growing filters used 962,451 and 962,815 bytes respectively, with
measured FPRs of 0.5620% and 0.5497% at a 1% target. Memory is nearly
unchanged for normal-size layers. Construction timing varies with Ruby's
GC, which now accounts for native allocations. Serialization is slower
because of the checksum and load-time validation, including bitmap
consistency checks. Compare results on the same machine and workload.

## Upgrading from 2.x

3.0 changes behavior that 2.x got wrong. See [CHANGELOG.md](CHANGELOG.md) for
the full list. The changes most likely to affect code:

* `Filter.new` rejects unknown keywords, positional arguments and invalid
  values instead of ignoring them;
* `merge!` raises `ArgumentError` where 2.x silently overfilled layers;
* `add`, `<<` and `clear` return the filter;
* `add_all` and `count_possible_matches` no longer call `to_s` on keys;
* `dump` writes format 2, which 2.1 cannot read (3.x reads 2.1 dumps).

## Development

```bash
bundle install
bundle exec rake
bundle exec rake bench
```

`FPR_FULL=1 bundle exec rake test` runs the full false-positive grid (about
230 configurations, a few minutes). To build with AddressSanitizer and
UndefinedBehaviorSanitizer, set `FAST_BLOOM_FILTER_SANITIZE=1` when compiling.
The CI workflow shows how to run the tests under it.

## License

MIT. See [LICENSE.txt](LICENSE.txt).

MurmurHash3 is by Austin Appleby (public domain). The Bloom filter is by Burton
H. Bloom (1970).
