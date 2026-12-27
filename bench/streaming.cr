#!/usr/bin/env crystal
require "../src/zstd"

# Opt-in streaming benchmark for zstd.cr (stdlib only, no minitest).
#
# Covers:
#   * StreamingEncoder -> StreamingDecoder throughput across configured
#     window sizes (including the default 8 MiB window) and long streams
#     that span several windows.
#   * Incompressible/random input and small-flush / flush-every-block
#     streaming patterns.
#   * Streaming decode with checksum verification enabled vs disabled.
#   * GC allocation totals and process RSS/peak-RSS measurements
#     (/proc/self/status on Linux; unavailable metrics print `n/a`).
#
# Build/run in release mode:
#   crystal run bench/streaming.cr --release -- [options]
#   just bench-streaming
#   # or:
#   crystal build bench/streaming.cr --release -o /tmp/zstd-streaming-bench
#   /tmp/zstd-streaming-bench --size 4MiB --reps 5
module ZstdStreamingBench
  DEFAULT_SIZE    = 16 * 1024 * 1024
  DEFAULT_CHUNK   = 64 * 1024
  DEFAULT_WINDOWS = "64KiB,1MiB,default"
  PATTERNS        = ["text-like", "repetitive", "random", "zeros"]
  SECTIONS        = ["throughput", "flush", "checksum", "memory", "all"]

  record Config,
    level : Int32,
    size : Int32,
    chunk : Int32,
    windows : Array(UInt64?),
    patterns : Array(String),
    reps : Int32,
    flush_interval : Int32,
    flush_input : Int32,
    memory_input : Int32,
    section : String

  record MemorySnapshot,
    allocated : UInt64?,
    rss_kb : Int64?,
    hwm_kb : Int64?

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
      Bytes.new(size) { |_| rng.rand(256).to_u8 }
    when "zeros"
      Bytes.new(size, 0_u8)
    else
      raise ArgumentError.new("unknown pattern #{kind}")
    end
  end

  def self.now
    {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  def self.elapsed_ms(&) : Float64
    started = now
    yield
    (now - started).total_milliseconds
  end

  def self.mbps(bytes : Int, ms : Float64) : Float64
    return 0.0 if ms <= 0
    (bytes.to_f / 1_048_576.0) / (ms / 1000.0)
  end

  def self.human_size(bytes : Int) : String
    value = bytes.to_f
    if value >= 1024.0 * 1024.0 * 1024.0
      "%.2fGiB" % (value / (1024.0 * 1024.0 * 1024.0))
    elsif value >= 1024.0 * 1024.0
      "%.2fMiB" % (value / (1024.0 * 1024.0))
    elsif value >= 1024.0
      "%.1fKiB" % (value / 1024.0)
    else
      bytes.to_s
    end
  end

  def self.parse_size(raw : String) : Int32
    text = raw.strip.downcase
    units = [
      {"kib", 1024_i64},
      {"mib", 1024_i64 * 1024},
      {"gib", 1024_i64 * 1024 * 1024},
      {"kb", 1024_i64},
      {"mb", 1024_i64 * 1024},
      {"gb", 1024_i64 * 1024 * 1024},
      {"k", 1024_i64},
      {"m", 1024_i64 * 1024},
      {"g", 1024_i64 * 1024 * 1024},
    ]
    mult = 1_i64
    units.each do |suffix, factor|
      next unless text.ends_with?(suffix)
      text = text[0, text.size - suffix.size]
      mult = factor
      break
    end
    number = text.to_i64? || raise ArgumentError.new("invalid byte size #{raw.inspect}")
    result = number * mult
    if result <= 0 || result > Int32::MAX
      raise ArgumentError.new("byte size out of range: #{raw.inspect}")
    end
    result.to_i32
  end

  def self.parse_windows(raw : String) : Array(UInt64?)
    windows = raw.split(',').map do |token|
      text = token.strip
      if text.empty?
        raise ArgumentError.new("empty entry in --windows")
      elsif text.downcase == "default"
        nil
      else
        size = parse_size(text).to_u64
        Zstd::StreamingEncoder.effective_window_size(size)
        size
      end
    end
    raise ArgumentError.new("--windows must contain at least one entry") if windows.empty?
    windows
  end

  def self.parse_patterns(raw : String) : Array(String)
    patterns = raw.split(',').map(&.strip).reject(&.empty?)
    raise ArgumentError.new("--patterns must contain at least one entry") if patterns.empty?
    patterns.each do |pattern|
      unless PATTERNS.includes?(pattern)
        raise ArgumentError.new("unknown pattern #{pattern.inspect}; choose from #{PATTERNS.join(", ")}")
      end
    end
    patterns
  end

  def self.parse_args(args : Array(String)) : Config # ameba:disable Metrics/CyclomaticComplexity
    level = Zstd.default_level
    size = DEFAULT_SIZE
    chunk = DEFAULT_CHUNK
    windows_raw = DEFAULT_WINDOWS
    patterns_raw = PATTERNS.join(",")
    reps = 3
    flush_interval = 4096
    flush_input : Int32? = nil
    memory_input : Int32? = nil
    section = "all"

    i = 0
    while i < args.size
      case args[i]
      when "--help", "-h"
        STDOUT.puts usage
        exit 0
      when "--level"
        i += 1
        level = (args[i]? || raise ArgumentError.new("--level needs a value")).to_i
      when "--size"
        i += 1
        size = parse_size(args[i]? || raise ArgumentError.new("--size needs a value"))
      when "--chunk"
        i += 1
        chunk = parse_size(args[i]? || raise ArgumentError.new("--chunk needs a value"))
      when "--windows"
        i += 1
        windows_raw = args[i]? || raise ArgumentError.new("--windows needs a value")
      when "--patterns"
        i += 1
        patterns_raw = args[i]? || raise ArgumentError.new("--patterns needs a value")
      when "--reps"
        i += 1
        reps = (args[i]? || raise ArgumentError.new("--reps needs a value")).to_i
      when "--flush-interval"
        i += 1
        flush_interval = parse_size(args[i]? || raise ArgumentError.new("--flush-interval needs a value"))
      when "--flush-input"
        i += 1
        flush_input = parse_size(args[i]? || raise ArgumentError.new("--flush-input needs a value"))
      when "--memory-input"
        i += 1
        memory_input = parse_size(args[i]? || raise ArgumentError.new("--memory-input needs a value"))
      when "--section"
        i += 1
        section = (args[i]? || raise ArgumentError.new("--section needs a value")).downcase
      else
        raise ArgumentError.new("unknown argument #{args[i].inspect}; try --help")
      end
      i += 1
    end

    unless level >= Zstd.min_level && level <= Zstd.max_level
      raise ArgumentError.new("--level must be in #{Zstd.min_level}..#{Zstd.max_level}")
    end
    raise ArgumentError.new("--reps must be >= 1") if reps < 1
    unless SECTIONS.includes?(section)
      raise ArgumentError.new("unknown --section #{section.inspect}; choose from #{SECTIONS.join(", ")}")
    end

    windows = parse_windows(windows_raw)
    patterns = parse_patterns(patterns_raw)
    flush_input ||= Math.min(size, 1_048_576)
    memory_input ||= size
    Config.new(level: level, size: size, chunk: chunk, windows: windows,
      patterns: patterns, reps: reps, flush_interval: flush_interval,
      flush_input: flush_input, memory_input: memory_input, section: section)
  end

  def self.usage : String
    [
      "Opt-in release benchmark for zstd.cr streaming paths.",
      "",
      "Usage:",
      "  crystal run bench/streaming.cr --release -- [options]",
      "  just bench-streaming",
      "  crystal build bench/streaming.cr --release -o /tmp/zstd-streaming-bench",
      "",
      "Options:",
      "  --level N             Compression level (default #{Zstd.default_level})",
      "  --size BYTES          Input size for throughput/checksum (default 16MiB)",
      "  --chunk BYTES         Streaming input/output chunk size (default 64KiB)",
      "  --windows LIST        Comma-separated window sizes; `default` uses the",
      "                        encoder default 8 MiB (default #{DEFAULT_WINDOWS})",
      "  --patterns LIST       Comma-separated fixtures from #{PATTERNS.join(", ")}",
      "  --reps N              Timed repetitions; best time is reported (default 3)",
      "  --flush-interval N    Small-flush interval for the flush section (default 4KiB)",
      "  --flush-input BYTES   Input size for the flush section (default min(size, 1MiB))",
      "  --memory-input BYTES  Input size for the memory section (default size)",
      "  --section NAME        #{SECTIONS.join(", ")} (default all)",
      "  -h, --help            Show this help",
      "",
      "Sections:",
      "  throughput  Streaming encode/decode across windows and long streams",
      "  flush       Stream vs small-flush vs flush-every-chunk/block patterns",
      "  checksum    Decode with checksum verification on vs off",
      "  memory      GC allocation totals and RSS/peak-RSS per stream op",
      "",
      "Every row verifies the roundtrip and prints ok or MISMATCH; the process",
      "exits non-zero on any mismatch. Window sizes are rounded up by the encoder",
      "to representable zstd window descriptors (see Zstd::StreamingEncoder).",
      "RSS/peak-RSS read /proc/self/status on Linux and print n/a when the metric",
      "is unavailable. Allocations are GC total_bytes deltas (including output",
      "buffers) sampled after a full GC before the operation.",
    ].join("\n")
  end

  def self.window_label(window : UInt64?) : String
    window ? human_size(window) : "#{human_size(Zstd::StreamingEncoder::WINDOW_SIZE)}(default)"
  end

  def self.effective_window(window : UInt64?) : UInt64
    requested = window || Zstd::StreamingEncoder::WINDOW_SIZE.to_u64
    Zstd::StreamingEncoder.effective_window_size(requested)
  end

  private def self.build_encoder(level : Int32, checksum : Bool, window : UInt64?)
    if window
      Zstd::StreamingEncoder.new(level: level, checksum: checksum, window_size: window)
    else
      Zstd::StreamingEncoder.new(level: level, checksum: checksum)
    end
  end

  private def self.emit(output : IO::Memory, buffer : Bytes, bytes : Int32) : Nil
    output.write(buffer[0, bytes]) if bytes > 0
  end

  private def self.feed_chunk(encoder : Zstd::StreamingEncoder, chunk : Bytes,
                              out_buf : Bytes, output : IO::Memory) : Nil
    remaining = chunk
    while !remaining.empty?
      result = encoder.feed(remaining, out_buf)
      emit(output, out_buf, result.output_written)
      consumed = result.resume_input_offset
      if consumed > 0
        remaining = remaining[consumed, remaining.size - consumed]
      elsif result.output_written == 0
        raise "streaming encoder made no progress"
      end
    end
  end

  private def self.flush_encoder(encoder : Zstd::StreamingEncoder, out_buf : Bytes,
                                 output : IO::Memory) : Nil
    loop do
      result = encoder.flush(out_buf)
      emit(output, out_buf, result.output_written)
      break unless result.output_full?
      raise "streaming encoder flush made no progress" if result.output_written == 0
    end
  end

  private def self.finish_encoder(encoder : Zstd::StreamingEncoder, out_buf : Bytes,
                                  output : IO::Memory) : Nil
    loop do
      result = encoder.finish(out_buf)
      emit(output, out_buf, result.output_written)
      break unless result.output_full?
      raise "streaming encoder finish made no progress" if result.output_written == 0
    end
  end

  def self.encode_stream(data : Bytes, level : Int32, checksum : Bool,
                         window : UInt64?, chunk_size : Int32,
                         flush_interval : Int32? = nil) : Bytes
    encoder = build_encoder(level, checksum, window)
    output = IO::Memory.new
    out_buf = Bytes.new(Math.max(chunk_size, 1))
    step = flush_interval || chunk_size
    offset = 0
    while offset < data.size
      take = Math.min(step, data.size - offset)
      feed_chunk(encoder, data[offset, take], out_buf, output)
      offset += take
      flush_encoder(encoder, out_buf, output) if flush_interval
    end
    finish_encoder(encoder, out_buf, output)
    output.to_slice.dup
  end

  private def self.feed_decoder_chunk(decoder : Zstd::StreamingDecoder, chunk : Bytes,
                                      out_buf : Bytes, output : IO::Memory) : Nil
    remaining = chunk
    while !remaining.empty?
      result = decoder.feed(remaining, out_buf)
      emit(output, out_buf, result.output_produced)
      consumed = result.input_consumed
      if consumed > 0
        remaining = remaining[consumed, remaining.size - consumed]
      elsif result.output_produced == 0
        raise "streaming decoder made no progress"
      end
    end
  end

  private def self.finish_decoder(decoder : Zstd::StreamingDecoder, out_buf : Bytes,
                                  output : IO::Memory) : Nil
    loop do
      result = decoder.finish(out_buf)
      emit(output, out_buf, result.output_produced)
      break unless result.output_full?
      raise "streaming decoder finish made no progress" if result.output_produced == 0
    end
  end

  def self.decode_stream(compressed : Bytes, chunk_size : Int32,
                         verify_checksum : Bool = true) : Bytes
    decoder = Zstd::StreamingDecoder.new(verify_checksum: verify_checksum)
    output = IO::Memory.new
    out_buf = Bytes.new(Math.max(chunk_size, 1))
    offset = 0
    while offset < compressed.size
      take = Math.min(chunk_size, compressed.size - offset)
      feed_decoder_chunk(decoder, compressed[offset, take], out_buf, output)
      offset += take
    end
    finish_decoder(decoder, out_buf, output)
    output.to_slice.dup
  end

  def self.gc_total_bytes : UInt64?
    GC.stats.total_bytes
  rescue
    nil
  end

  def self.proc_rss_kb : Tuple(Int64?, Int64?)
    rss : Int64? = nil
    hwm : Int64? = nil
    File.each_line("/proc/self/status") do |line|
      if line.starts_with?("VmRSS:")
        rss = parse_kb(line)
      elsif line.starts_with?("VmHWM:")
        hwm = parse_kb(line)
      end
    end
    {rss, hwm}
  rescue
    {nil, nil}
  end

  private def self.parse_kb(line : String) : Int64?
    parts = line.split
    parts[1]?.try(&.to_i64?)
  end

  def self.snapshot : MemorySnapshot
    GC.collect
    rss, hwm = proc_rss_kb
    MemorySnapshot.new(gc_total_bytes, rss, hwm)
  end

  def self.fmt_alloc(before : MemorySnapshot, after : MemorySnapshot) : String
    b = before.allocated
    a = after.allocated
    return "n/a" unless b && a
    return "n/a" if a < b
    "%.2f" % ((a - b) / 1_048_576.0)
  end

  def self.fmt_rss_delta(before : MemorySnapshot, after : MemorySnapshot) : String
    b = before.rss_kb
    a = after.rss_kb
    return "n/a" unless b && a
    "%.2f" % ((a - b).to_f / 1024.0)
  end

  def self.fmt_peak_rss(snapshot : MemorySnapshot) : String
    hwm = snapshot.hwm_kb
    hwm ? ("%.2f" % (hwm.to_f / 1024.0)) : "n/a"
  end

  def self.throughput_section(config : Config) : Bool
    STDOUT.puts "Streaming throughput: level #{config.level}, " \
                "#{human_size(config.size)} input, #{human_size(config.chunk)} chunk, " \
                "best of #{config.reps} reps (checksum enabled)"
    STDOUT.puts "%12s %16s %6s %10s %10s %8s %11s %11s %s" % [
      "pattern", "window", "span", "input", "compressed", "ratio",
      "enc MB/s", "dec MB/s", "status",
    ]
    all_ok = true
    config.patterns.each do |pattern|
      data = generate(pattern, config.size)
      config.windows.each do |window|
        compressed = Bytes.empty
        best_c = Float64::INFINITY
        config.reps.times do
          ms = elapsed_ms { compressed = encode_stream(data, config.level, true, window, config.chunk) }
          best_c = ms if ms < best_c
        end
        decoded = Bytes.empty
        best_d = Float64::INFINITY
        config.reps.times do
          ms = elapsed_ms { decoded = decode_stream(compressed, config.chunk, true) }
          best_d = ms if ms < best_d
        end
        ok = decoded == data
        all_ok = false unless ok
        window_size = effective_window(window)
        span = (config.size.to_u64 + window_size - 1) // window_size
        ratio = compressed.size.to_f / data.size.to_f
        STDOUT.puts "%12s %16s %6d %10d %10d %7.4fx %11.1f %11.1f %s" % [
          pattern, window_label(window), span, data.size, compressed.size, ratio,
          mbps(data.size, best_c), mbps(data.size, best_d), ok ? "ok" : "MISMATCH",
        ]
      end
    end
    all_ok
  end

  def self.flush_section(config : Config) : Bool
    STDOUT.puts "Flush patterns: level #{config.level}, #{human_size(config.flush_input)} input, " \
                "#{human_size(config.chunk)} chunk, default 8 MiB window, best of #{config.reps} reps"
    STDOUT.puts "%12s %12s %10s %16s %10s %10s %8s %11s %11s %s" % [
      "pattern", "mode", "interval", "window", "input", "compressed",
      "ratio", "enc MB/s", "dec MB/s", "status",
    ]
    all_ok = true
    scenarios = [
      {"stream", nil},
      {"flush-small", config.flush_interval},
      {"flush-chunk", config.chunk},
      {"flush-block", Zstd::MAX_BLOCK_SIZE},
    ] of Tuple(String, Int32?)
    config.patterns.each do |pattern|
      data = generate(pattern, config.flush_input)
      scenarios.each do |mode, interval|
        compressed = Bytes.empty
        best_c = Float64::INFINITY
        config.reps.times do
          ms = elapsed_ms do
            compressed = encode_stream(data, config.level, true, nil, config.chunk, interval)
          end
          best_c = ms if ms < best_c
        end
        decoded = Bytes.empty
        best_d = Float64::INFINITY
        config.reps.times do
          ms = elapsed_ms { decoded = decode_stream(compressed, config.chunk, true) }
          best_d = ms if ms < best_d
        end
        ok = decoded == data
        all_ok = false unless ok
        ratio = compressed.size.to_f / data.size.to_f
        interval_label = interval ? human_size(interval) : "-"
        STDOUT.puts "%12s %12s %10s %16s %10d %10d %7.4fx %11.1f %11.1f %s" % [
          pattern, mode, interval_label, window_label(nil), data.size, compressed.size,
          ratio, mbps(data.size, best_c), mbps(data.size, best_d), ok ? "ok" : "MISMATCH",
        ]
      end
    end
    all_ok
  end

  def self.checksum_section(config : Config) : Bool
    STDOUT.puts "Checksum decode: level #{config.level}, #{human_size(config.size)} input, " \
                "default 8 MiB window, #{human_size(config.chunk)} chunk, best of #{config.reps} reps"
    STDOUT.puts "%12s %10s %10s %8s %11s %11s %13s %9s %s" % [
      "pattern", "input", "compressed", "ratio", "enc MB/s",
      "dec check", "dec no-check", "speedup", "status",
    ]
    all_ok = true
    config.patterns.each do |pattern|
      data = generate(pattern, config.size)
      compressed = Bytes.empty
      best_c = Float64::INFINITY
      config.reps.times do
        ms = elapsed_ms { compressed = encode_stream(data, config.level, true, nil, config.chunk) }
        best_c = ms if ms < best_c
      end
      checked = Bytes.empty
      best_check = Float64::INFINITY
      config.reps.times do
        ms = elapsed_ms { checked = decode_stream(compressed, config.chunk, true) }
        best_check = ms if ms < best_check
      end
      unchecked = Bytes.empty
      best_uncheck = Float64::INFINITY
      config.reps.times do
        ms = elapsed_ms { unchecked = decode_stream(compressed, config.chunk, false) }
        best_uncheck = ms if ms < best_uncheck
      end
      ok = checked == data && unchecked == data
      all_ok = false unless ok
      check_mbps = mbps(data.size, best_check)
      uncheck_mbps = mbps(data.size, best_uncheck)
      speedup = best_check > 0 ? best_check / best_uncheck : 1.0
      ratio = compressed.size.to_f / data.size.to_f
      STDOUT.puts "%12s %10d %10d %7.4fx %11.1f %11.1f %13.1f %8.3fx %s" % [
        pattern, data.size, compressed.size, ratio, mbps(data.size, best_c),
        check_mbps, uncheck_mbps, speedup, ok ? "ok" : "MISMATCH",
      ]
    end
    all_ok
  end

  def self.memory_section(config : Config) : Bool
    STDOUT.puts "Memory: level #{config.level}, #{human_size(config.memory_input)} input, " \
                "#{human_size(config.chunk)} chunk, default checksum, per-operation samples"
    STDOUT.puts "%14s %12s %16s %10s %10s %10s %12s %s" % [
      "operation", "pattern", "window", "input", "alloc MiB",
      "rss delta", "peak RSS", "status",
    ]
    all_ok = true
    config.patterns.each do |pattern|
      data = generate(pattern, config.memory_input)
      config.windows.each do |window|
        before = snapshot
        compressed = encode_stream(data, config.level, true, window, config.chunk)
        after = snapshot
        ok = decode_stream(compressed, config.chunk, true) == data
        all_ok = false unless ok
        STDOUT.puts "%14s %12s %16s %10d %10s %10s %11sM %s" % [
          "encode-stream", pattern, window_label(window), data.size,
          fmt_alloc(before, after), fmt_rss_delta(before, after),
          fmt_peak_rss(after), ok ? "ok" : "MISMATCH",
        ]

        compressed_for_decode = encode_stream(data, config.level, true, window, config.chunk)
        before = snapshot
        decoded = decode_stream(compressed_for_decode, config.chunk, true)
        after = snapshot
        ok = decoded == data
        all_ok = false unless ok
        STDOUT.puts "%14s %12s %16s %10d %10s %10s %11sM %s" % [
          "decode-stream", pattern, window_label(window), data.size,
          fmt_alloc(before, after), fmt_rss_delta(before, after),
          fmt_peak_rss(after), ok ? "ok" : "MISMATCH",
        ]
      end
    end
    all_ok
  end

  def self.run(args : Array(String)) : Bool
    {% unless flag?(:release) %}
      STDERR.puts "warning: run with --release for meaningful timings " \
                  "(crystal run bench/streaming.cr --release -- ...)"
    {% end %}
    config = parse_args(args)
    STDOUT.puts "zstd.cr streaming benchmark: level #{config.level}, " \
                "windows=#{config.windows.map { |window| window_label(window) }.join(",")}, " \
                "patterns=#{config.patterns.join(",")}"
    all_ok = true
    if config.section == "all" || config.section == "throughput"
      all_ok = throughput_section(config) && all_ok
    end
    if config.section == "all" || config.section == "flush"
      all_ok = flush_section(config) && all_ok
    end
    if config.section == "all" || config.section == "checksum"
      all_ok = checksum_section(config) && all_ok
    end
    if config.section == "all" || config.section == "memory"
      all_ok = memory_section(config) && all_ok
    end
    all_ok
  end
end

begin
  exit(ZstdStreamingBench.run(ARGV) ? 0 : 1)
rescue ex
  STDERR.puts ex.message
  exit 1
end
