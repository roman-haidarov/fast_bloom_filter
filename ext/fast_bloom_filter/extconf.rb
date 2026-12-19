# frozen_string_literal: true

require "mkmf"

have_library("m")

if ENV["FAST_BLOOM_FILTER_SANITIZE"]
  flags = " -fsanitize=address,undefined -fno-sanitize-recover=undefined" \
          " --param asan-stack=0 -fno-omit-frame-pointer -O1 -g"
  $CFLAGS << flags
  $LDFLAGS << flags
end

$defs << "-DFAST_BLOOM_FILTER_NO_INT128" if ENV["FAST_BLOOM_FILTER_NO_INT128"]

create_makefile("fast_bloom_filter/fast_bloom_filter")
