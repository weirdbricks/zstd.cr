#!/usr/bin/env crystal
# Microbenchmark guard for one-shot incompressible (random) compression.
# Reports throughput for large random inputs and fails if a compression
# allocates more than 1.5x the input size, which catches output buffers
# that grow repeatedly instead of being sized up front.
#
# Usage: crystal run bench/incompressible.cr --release [sizes...]
# Example: crystal run bench/incompressible.cr --release -- 1048576 16777216
require "../src/zstd"

module IncompressibleGuard
  def self.now
    {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  def self.generate(size : Int32) : Bytes
    rng = Random.new(0xBEEF_u64)
    Bytes.new(size) { rng.rand(256).to_u8 }
  end

  def self.gc_total_bytes : UInt64?
    GC.stats.total_bytes
  rescue
    nil
  end

  def self.row_status(roundtrip : Bool, alloc_ratio : Float64?,
                      alloc_ok : Bool) : String
    return "MISMATCH" unless roundtrip
    return "NO-METRIC" if alloc_ratio.nil?
    alloc_ok ? "ok" : "GROWTH"
  end

  def self.run(sizes : Array(Int32), reps : Int32) : Bool
    puts "%10s %10s %8s %12s %11s %s" % [
      "size", "compressed", "ratio", "MB/s", "alloc ratio", "status",
    ]
    all_ok = true
    sizes.each do |size|
      data = generate(size)
      encoder = Zstd::Encoder.new(level: 3, checksum: true)
      encoder.compress(data)
      compressed = Bytes.empty
      best = Float64::INFINITY
      (reps + 1).times do |i|
        started = now
        compressed = encoder.compress(data)
        elapsed = (now - started).total_milliseconds
        best = elapsed if i > 0 && elapsed < best
      end

      GC.collect
      alloc_ratio : Float64? = nil
      if before = gc_total_bytes
        encoder.compress(data)
        after = gc_total_bytes
        if after && after >= before
          alloc_ratio = (after - before) / size.to_f
        end
      end

      roundtrip = Zstd.decompress(compressed) == data
      # The allocation guard must fail closed: an unavailable metric is
      # not a pass (a silently skipped guard hides repeated buffer growth).
      alloc_ok = !alloc_ratio.nil? && alloc_ratio < 1.5
      status = row_status(roundtrip, alloc_ratio, alloc_ok)
      all_ok = false unless roundtrip && alloc_ok
      mbps = size.to_f / 1_048_576.0 / (best / 1000.0)
      alloc_str = alloc_ratio ? "%.2fx" % alloc_ratio : "n/a"
      puts "%10d %10d %7.3fx %12.1f %11s %s" % [
        size, compressed.size, compressed.size.to_f / size.to_f, mbps,
        alloc_str, status,
      ]
    end
    all_ok
  end
end

args = ARGV.dup
reps = 5
if idx = args.index("--reps")
  value = args[idx + 1]? || raise "--reps needs a value"
  reps = value.to_i
  raise ArgumentError.new("--reps must be >= 1") if reps < 1
  args.delete_at(idx + 1)
  args.delete_at(idx)
end
sizes = args.empty? ? [1_048_576, 16_777_216] : args.map(&.to_i)
exit(IncompressibleGuard.run(sizes, reps) ? 0 : 1)
