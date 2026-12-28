#!/usr/bin/env crystal
require "../src/zstd"

module ZstdBench
  def self.generate(kind : String, size : Int32) : Bytes
    case kind
    when "text-like"
      words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
               "dog", "zstandard", "compression", "frame", "sequence"]
      rng = Random.new(0x1234_u64)
      io = IO::Memory.new
      while io.pos < size
        io << words[rng.rand(words.size)]
        io << ' '
      end
      io.to_slice[0, size].dup
    when "repetitive"
      pattern = "0123456789abcdef".to_slice
      Bytes.new(size) { |i| pattern[i % pattern.size] }
    when "random"
      rng = Random.new(0xBEEF_u64)
      Bytes.new(size) { rng.rand(256).to_u8 }
    when "zeros"
      Bytes.new(size, 0_u8)
    else
      raise "unknown pattern #{kind}"
    end
  end

  def self.now
    {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  # Best time of `reps` runs after one discarded warmup call.
  def self.measure_best_ms(reps : Int32 = 5, & : -> Bytes) : Tuple(Bytes, Float64)
    result = yield
    best = Float64::INFINITY
    reps.times do
      started = now
      result = yield
      elapsed = (now - started).total_milliseconds
      best = elapsed if elapsed < best
    end
    {result, best}
  end

  def self.run(size : Int32 = 65_536, level : Int32 = 3) : Bool
    reps = 5
    patterns = ["text-like", "repetitive", "random", "zeros"]
    STDOUT.puts "timings are best of #{reps} runs after one warmup call (single process)"
    STDOUT.puts "%12s %10s %10s %8s %12s %13s %s" % [
      "pattern", "input", "compressed", "ratio",
      "compress ms", "decompress ms", "status",
    ]
    all_ok = true
    patterns.each do |name|
      data = generate(name, size)
      compressed, compress_ms = measure_best_ms(reps) { Zstd.compress(data, level, true) }
      decoded, decompress_ms = measure_best_ms(reps) { Zstd.decompress(compressed) }
      ok = decoded == data
      all_ok = false unless ok
      ratio = compressed.size.to_f / data.size.to_f
      STDOUT.puts "%12s %10d %10d %7.3fx %12.2f %13.2f %s" % [
        name, data.size, compressed.size, ratio, compress_ms, decompress_ms,
        ok ? "ok" : "MISMATCH",
      ]
    end
    all_ok
  end
end

exit(ZstdBench.run ? 0 : 1)
