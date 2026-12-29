#!/usr/bin/env crystal
require "../src/zstd"

# Release-mode regression guard for issue #106: StreamingEncoder must not
# rebuild the full retained history window for every block.
#
# With persistent hash chains, encoding time is roughly independent of the
# declared window size (only newly appended positions are indexed). A return
# to per-block history reinsertion makes the default 8 MiB window tens of
# times slower than a 64 KiB window on the same input.
#
# Run with:
#   crystal run bench/streaming_history.cr --release
#   just bench-streaming-history
module StreamingHistoryGuard
  DEFAULT_SIZE      = 2 * 1024 * 1024
  DEFAULT_REPS      =   5
  DEFAULT_MAX_RATIO = 4.0
  SMALL_WINDOW_LOG  =  16 # 64 KiB
  LEVEL             =   3

  def self.now
    {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  def self.generate(size : Int32) : Bytes
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1234_u64)
    io = IO::Memory.new
    while io.pos < size
      io << words[rng.rand(words.size)]
      io << ' '
    end
    io.to_slice[0, size].dup
  end

  def self.encode(data : Bytes, window_log : Int32?) : Bytes
    encoder = Zstd::StreamingEncoder.new(level: LEVEL, checksum: false,
      window_log: window_log)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output)
    output.to_slice.dup
  end

  def self.best_ms(data : Bytes, window_log : Int32?, reps : Int32) : {Bytes, Float64}
    frame = encode(data, window_log)
    best = Float64::INFINITY
    reps.times do
      started = now
      frame = encode(data, window_log)
      elapsed = (now - started).total_milliseconds
      best = elapsed if elapsed < best
    end
    {frame, best}
  end

  def self.run(size : Int32, reps : Int32, max_ratio : Float64) : Bool
    data = generate(size)
    small_frame, small_ms = best_ms(data, SMALL_WINDOW_LOG, reps)
    default_frame, default_ms = best_ms(data, nil, reps)
    small_ok = Zstd.decompress(small_frame) == data
    default_ok = Zstd.decompress(default_frame) == data
    ratio = small_ms > 0 ? default_ms / small_ms : Float64::INFINITY
    within_ratio = ratio <= max_ratio
    all_ok = small_ok && default_ok && within_ratio

    puts "%8s %8s %5s %10s %10s %10s %9s %9s %s" % [
      "fixture", "input", "level", "window", "compressed", "ms", "MiB/s", "vs-small", "status",
    ]
    puts "%8s %8d %5d %10s %10d %10.3f %9.2f %9s %s" % [
      "text-like", size, LEVEL, "64KiB", small_frame.size, small_ms,
      mbps(size, small_ms), "1.00x", small_ok ? "ok" : "MISMATCH",
    ]
    default_status = if !default_ok
                       "MISMATCH"
                     elsif !within_ratio
                       "SLOW"
                     else
                       "ok"
                     end
    puts "%8s %8d %5d %10s %10d %10.3f %9.2f %8.2fx %s" % [
      "text-like", size, LEVEL, "8MiB", default_frame.size, default_ms,
      mbps(size, default_ms), ratio, default_status,
    ]
    if all_ok
      puts "ok: default-window streaming stays within #{max_ratio}x of 64KiB-window streaming"
    else
      STDERR.puts "FAIL: streaming encoder rebuilt full history per block (ratio #{ratio}x)"
    end
    all_ok
  end

  def self.mbps(bytes : Int32, ms : Float64) : Float64
    return 0.0 if ms <= 0
    (bytes.to_f / 1_048_576.0) / (ms / 1000.0)
  end

  def self.usage : String
    "usage: streaming_history.cr [--reps N] [--max-ratio X] [--size BYTES]"
  end

  def self.main(args : Array(String)) : Nil # ameba:disable Metrics/CyclomaticComplexity
    reps = DEFAULT_REPS
    max_ratio = DEFAULT_MAX_RATIO
    size = DEFAULT_SIZE
    i = 0
    while i < args.size
      arg = args[i]
      case arg
      when "--reps"
        i += 1
        reps = args[i]?.try(&.to_i?) || raise ArgumentError.new("missing --reps value")
      when "--max-ratio"
        i += 1
        max_ratio = args[i]?.try(&.to_f?) || raise ArgumentError.new("missing --max-ratio value")
      when "--size"
        i += 1
        size = args[i]?.try(&.to_i?) || raise ArgumentError.new("missing --size value")
      when "-h", "--help"
        puts usage
        return
      else
        raise ArgumentError.new("unknown option: #{arg}")
      end
      i += 1
    end
    raise ArgumentError.new("reps must be > 0") unless reps > 0
    raise ArgumentError.new("size must be >= 1024") unless size >= 1024
    raise ArgumentError.new("max-ratio must be > 0") unless max_ratio > 0

    exit run(size, reps, max_ratio) ? 0 : 1
  end
end

begin
  StreamingHistoryGuard.main(ARGV)
rescue ex : ArgumentError
  STDERR.puts ex.message
  STDERR.puts StreamingHistoryGuard.usage
  exit 2
end
