#!/usr/bin/env crystal
# Benchmark didactic-drunk/zstd.cr (C binding to libzstd) with the same
# fixtures, levels, checksum setting, and reusable contexts as
# bench_zstd_cr.cr. Writes CSV rows to stdout.
#
# Vendor the binding first:
#   git clone --depth 1 https://github.com/didactic-drunk/zstd.cr \
#     benchmarks/vendor/didactic-drunk
#
# Usage: crystal run --release benchmarks/bench_didactic_drunk.cr -- [levels...]
require "./vendor/didactic-drunk/src/zstd"
require "./support"

ZstdBenchmark.run("drunk", ZstdBenchmark.parse_levels(ARGV)) do |level, _size|
  encoder = Zstd::Compress::Context.new(level: level)
  encoder.checksum = true
  decoder = Zstd::Decompress::Context.new
  compress = ->(data : Bytes) : Bytes { encoder.compress(data) }
  decompress = ->(compressed : Bytes) : Bytes { decoder.decompress(compressed) }
  {compress, decompress}
end
