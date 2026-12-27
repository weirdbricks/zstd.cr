#!/usr/bin/env crystal
# Benchmark zstd.cr (this repository) with reusable Encoder/Decoder
# contexts. Writes CSV rows to stdout.
#
# Usage: crystal run --release benchmarks/bench_zstd_cr.cr -- [levels...]
# Example: crystal run --release benchmarks/bench_zstd_cr.cr -- 1 3 9
require "../src/zstd"
require "./support"

args = ARGV.dup
workers = (ENV["ZSTD_WORKERS"]? || "1").to_i
if idx = args.index("--workers")
  value = args[idx + 1]? || raise "--workers needs a value"
  workers = value.to_i
  args.delete_at(idx + 1)
  args.delete_at(idx)
end
raise ArgumentError.new("--workers must be >= 1") if workers < 1
lib_name = workers > 1 ? "ours-mt" : "ours"

ZstdBenchmark.run(lib_name, ZstdBenchmark.parse_levels(args)) do |level, _size|
  encoder = Zstd::Encoder.new(level: level, checksum: true, workers: workers)
  decoder = Zstd::Decoder.new
  compress = ->(data : Bytes) : Bytes { encoder.compress(data) }
  decompress = ->(compressed : Bytes) : Bytes { decoder.decompress(compressed) }
  {compress, decompress}
end
