#!/usr/bin/env crystal
require "../src/zstd"

module DefaultLevelGuard
  SIZES                = [65_536, 1_048_576, 4_194_304]
  DEFAULT_REPS         =   7
  DEFAULT_MAX_SLOWDOWN = 4.0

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

  def self.generate_long_match(size : Int32) : Bytes
    rng = Random.new(0x4242_u64)
    pattern = Bytes.new(4096) { rng.rand(256).to_u8 }
    Bytes.new(size) { |i| pattern[i % pattern.size] }
  end

  def self.measure_times(data : Bytes, levels : Array(Int32),
                         reps : Int32) : {Array(Bytes), Array(Float64)}
    frames = [Bytes.empty, Bytes.empty, Bytes.empty, Bytes.empty]
    best = [Float64::INFINITY, Float64::INFINITY, Float64::INFINITY, Float64::INFINITY]
    levels.each do |level|
      frames[level] = Zstd.compress(data, level: level, checksum: true)
    end
    reps.times do |rep|
      order = rep.even? ? levels : levels.reverse
      order.each do |level|
        started = now
        frames[level] = Zstd.compress(data, level: level, checksum: true)
        elapsed = (now - started).total_milliseconds
        best[level] = elapsed if elapsed < best[level]
      end
    end
    {frames, best}
  end

  def self.row_status(level : Int32, frames : Array(Bytes), best : Array(Float64),
                      expected : Bytes, max_slowdown : Float64,
                      require_shrink : Bool) : {String, Float64}
    base_ms = best[1]
    base_size = frames[1].size
    roundtrip = Zstd.decompress(frames[level]) == expected
    slowdown = level == 1 ? 1.0 : (base_ms > 0 ? best[level] / base_ms : Float64::INFINITY)
    size_ok = if level == 1
                true
              elsif require_shrink
                frames[level].size < base_size * 99 // 100 &&
                  (level != 3 || frames[3].size < frames[2].size)
              else
                frames[level].size <= base_size * 105 // 100
              end
    slow_ok = level == 1 || slowdown <= max_slowdown
    status = if !roundtrip
               "MISMATCH"
             elsif !size_ok
               "RATIO"
             elsif !slow_ok
               "SLOW"
             else
               "ok"
             end
    {status, slowdown}
  end

  def self.measure(pattern : String, data : Bytes, levels : Array(Int32), reps : Int32,
                   max_slowdown : Float64, require_shrink : Bool) : Bool
    frames, best = measure_times(data, levels, reps)
    all_ok = true
    levels.each do |level|
      status, slowdown = row_status(level, frames, best, data,
        max_slowdown, require_shrink)
      all_ok = false unless status == "ok"
      ratio = frames[level].size.to_f / data.size.to_f
      puts "%12s %10d %5d %10d %8.4fx %9.3f %8.2fx %s" % [
        pattern, data.size, level, frames[level].size, ratio, best[level], slowdown, status,
      ]
    end
    all_ok
  end

  def self.run(sizes : Array(Int32), reps : Int32, max_slowdown : Float64) : Bool
    puts "%12s %10s %5s %10s %9s %9s %9s %s" % [
      "fixture", "input", "level", "compressed", "ratio", "ms", "vs-l1", "status",
    ]
    all_ok = true
    sizes.each do |size|
      all_ok = false unless measure("text-like", generate(size), [1, 2, 3],
                              reps, max_slowdown, true)
    end
    long_size = sizes.max
    all_ok = false unless measure("repeat-4k", generate_long_match(long_size),
                            [1, 2, 3], reps, max_slowdown, false)
    if all_ok
      puts "ok: levels 2-3 stay within #{max_slowdown}x of level 1; " \
           "text-like levels shrink (level 3 < level 2 < level 1)"
    else
      STDERR.puts "FAIL: default-level fast-tier regression guard tripped"
    end
    all_ok
  end

  def self.usage : String
    "usage: default_level.cr [--reps N] [--max-slowdown X] [sizes...]"
  end

  def self.parse_args(args : Array(String)) : {Array(Int32), Int32, Float64}
    sizes = [] of Int32
    reps = DEFAULT_REPS
    max_slowdown = DEFAULT_MAX_SLOWDOWN
    i = 0
    while i < args.size
      case args[i]
      when "--help", "-h"
        puts usage
        exit 0
      when "--reps"
        i += 1
        reps = (args[i]? || raise "--reps needs a value").to_i
      when "--max-slowdown"
        i += 1
        max_slowdown = (args[i]? || raise "--max-slowdown needs a value").to_f64
      else
        sizes << args[i].to_i
      end
      i += 1
    end
    raise ArgumentError.new("--reps must be >= 1") if reps < 1
    raise ArgumentError.new("--max-slowdown must be > 0") if max_slowdown <= 0
    sizes = SIZES.dup if sizes.empty?
    sizes.each do |size|
      raise ArgumentError.new("size must be >= 65_536") if size < 65_536
    end
    {sizes, reps, max_slowdown}
  end
end

begin
  sizes, reps, max_slowdown = DefaultLevelGuard.parse_args(ARGV)
  exit(DefaultLevelGuard.run(sizes, reps, max_slowdown) ? 0 : 1)
rescue ex
  STDERR.puts ex.message
  exit 1
end
