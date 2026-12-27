#!/usr/bin/env crystal
# Benchmark zstd.cr (this repository) with reusable Encoder/Decoder
# contexts. Writes CSV rows to stdout.
#
# Usage: crystal run --release benchmarks/bench_zstd_cr.cr -- [levels...]
# Example: crystal run --release benchmarks/bench_zstd_cr.cr -- 1 3 9
require "../src/zstd"
require "./support"

ZstdBenchmark.run("ours", ZstdBenchmark.parse_levels(ARGV)) do |level, _size|
  encoder = Zstd::Encoder.new(level: level, checksum: true)
  decoder = Zstd::Decoder.new
  compress = ->(data : Bytes) : Bytes { encoder.compress(data) }
  decompress = ->(compressed : Bytes) : Bytes { decoder.decompress(compressed) }
  {compress, decompress}
end
