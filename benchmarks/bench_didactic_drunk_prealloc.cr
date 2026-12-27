#!/usr/bin/env crystal
# Supplementary didactic-drunk/zstd.cr benchmark using reusable
# preallocated output buffers (no per-call output allocation). The
# zstd.cr Bytes-returning API cannot reuse output buffers, so this
# isolates libzstd's compute cost for comparison.
#
# Usage: crystal run --release benchmarks/bench_didactic_drunk_prealloc.cr -- [levels...]
require "./vendor/didactic-drunk/src/zstd"
require "./support"

ZstdBenchmark.run("drunk-prealloc", ZstdBenchmark.parse_levels(ARGV)) do |level, size|
  encoder = Zstd::Compress::Context.new(level: level)
  encoder.checksum = true
  decoder = Zstd::Decompress::Context.new
  compress_bound = encoder.compress_bound(size).to_i32
  compressed_out = Bytes.new(compress_bound)
  decompressed_out = Bytes.new(size)
  compress = ->(data : Bytes) : Bytes do
    result = Zstd::Lib.compress2 encoder.to_unsafe, compressed_out, compressed_out.bytesize,
      data, data.bytesize
    Zstd::Context::Error.raise_if_error result, "compress2"
    compressed_out[0, result]
  end
  decompress = ->(compressed : Bytes) : Bytes do
    result = Zstd::Lib.decompress_d_ctx decoder.to_unsafe, decompressed_out,
      decompressed_out.bytesize, compressed, compressed.bytesize
    Zstd::Context::Error.raise_if_error result, "decompress_d_ctx"
    decompressed_out[0, result]
  end
  {compress, decompress}
end
