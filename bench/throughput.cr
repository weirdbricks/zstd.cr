#!/usr/bin/env crystal
require "../src/zstd"
require "./cli_level"

# Throughput comparison against the stock zstd CLI on large inputs.
# Every column reports the best (minimum) time of the same number of
# repetitions, with no process-overhead subtraction. `ours` columns
# time only the in-process zstd.cr compress/decompress call (including
# result allocation, but no process or pipe transport); `stock` columns
# are full end-to-end zstd CLI invocations, including process startup,
# stdin/stdout pipe transport, and result allocation. Prints MB/s so
# results can be compared with those transport costs in mind.
module ZstdThroughput
  PATTERNS = ["text-like", "repetitive", "random", "zeros"]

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

  def self.elapsed_ms(&) : Float64
    started = now
    yield
    (now - started).total_milliseconds
  end

  def self.run_cli(exe : String, args : Array(String), input : Bytes) : Bytes
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(exe, args, input: IO::Memory.new(input),
      output: output, error: error)
    raise "zstd #{args.join(" ")} failed (#{status.exit_code})" unless status.success?
    output.to_slice.dup
  end

  # Best wall time of `reps` full end-to-end CLI invocations after one
  # discarded warmup call.
  def self.stock_ms(exe : String, args : Array(String), input : Bytes,
                    reps : Int32) : Tuple(Bytes, Float64)
    result = run_cli(exe, args, input)
    best = Float64::INFINITY
    reps.times do
      t = elapsed_ms { result = run_cli(exe, args, input) }
      best = t if t < best
    end
    {result, best}
  end

  def self.ours_ms(data : Bytes, level : Int32, reps : Int32,
                   workers : Int32 = 1) : Tuple(Bytes, Float64, Bytes, Float64)
    compressed = Zstd.compress(data, level: level, checksum: true, workers: workers)
    best_c = Float64::INFINITY
    reps.times do
      t = elapsed_ms { compressed = Zstd.compress(data, level: level, checksum: true, workers: workers) }
      best_c = t if t < best_c
    end
    decoded = Zstd.decompress(compressed)
    best_d = Float64::INFINITY
    reps.times do
      t = elapsed_ms { decoded = Zstd.decompress(compressed) }
      best_d = t if t < best_d
    end
    {compressed, best_c, decoded, best_d}
  end

  def self.mbps(size : Int32, ms : Float64) : Float64
    return 0.0 if ms <= 0
    (size / 1_048_576.0) / (ms / 1000.0)
  end

  def self.parse_args(args : Array(String)) : Tuple(Int32, Int32, Int32)
    level = 3
    size = 16_777_216
    workers = 4
    i = 0
    while i < args.size
      case args[i]
      when "--level"
        i += 1
        level = (args[i]? || raise "--level needs a value").to_i
      when "--size"
        i += 1
        size = (args[i]? || raise "--size needs a value").to_i
      when "--workers"
        i += 1
        workers = (args[i]? || raise "--workers needs a value").to_i
      else
        raise "unknown argument #{args[i]}"
      end
      i += 1
    end
    {level, size, workers}
  end

  def self.run(args : Array(String)) : Bool
    level, size, workers = parse_args(args)
    reps = 5
    level_flag = ZstdCliLevel.flag(level)
    mt_flag = "-T#{workers}"
    exe = Process.find_executable("zstd")
    if exe
      version = IO::Memory.new
      version_err = IO::Memory.new
      Process.run(exe, ["--version"], output: version, error: version_err)
      STDOUT.puts "stock: #{version.to_s.strip}"
    else
      STDOUT.puts "stock: zstd CLI not found; showing zstd.cr only"
    end
    STDOUT.puts "level #{level}, #{size} bytes; ours-mt uses #{workers} worker(s); " \
                "stock-c/stock-d use -T1 and stock-mt-c uses #{mt_flag}; both compress sides " \
                "run with checksum enabled (stock passes --check); best of #{reps} reps " \
                "after one warmup call, no overhead subtraction"
    STDOUT.puts "ours columns: in-process zstd.cr calls; stock columns: end-to-end " \
                "zstd CLI (process startup + stdin/stdout transport)"
    STDOUT.puts "%12s %9s %9s %8s %9s %8s %9s %8s %10s %10s %10s %10s %10s %10s %s" % [
      "pattern", "ours-size", "stock-size", "ratio", "ours-mt", "mt-ratio",
      "stock-mt", "stock-mt-ratio", "ours-c MB/s", "ours-mt-c",
      "stock-c MB/s", "stock-mt-c(#{mt_flag})", "ours-d MB/s",
      "stock-d MB/s", "status",
    ]

    all_ok = true
    PATTERNS.each do |name|
      data = generate(name, size)
      compressed, ours_c_ms, decoded, ours_d_ms = ours_ms(data, level, reps, 1)
      ours_ok = decoded == data
      mt_compressed, ours_mt_c_ms, mt_decoded, _ = ours_ms(data, level, reps, workers)
      mt_ok = mt_decoded == data
      stock_size = 0
      stock_mt_size = 0
      stock_c_ms = 0.0
      stock_mt_c_ms = 0.0
      stock_d_ms = 0.0
      stock_ok = true
      if exe
        stock_compressed, stock_c_ms =
          stock_ms(exe, [level_flag, "-T1", "-q", "-c", "--check"], data, reps)
        stock_mt_compressed, stock_mt_c_ms =
          stock_ms(exe, [level_flag, mt_flag, "-q", "-c", "--check"], data, reps)
        stock_decoded, stock_d_ms =
          stock_ms(exe, ["-d", "-T1", "-q", "-c"], stock_compressed, reps)
        stock_mt_decoded, _ =
          stock_ms(exe, ["-d", mt_flag, "-q", "-c"], stock_mt_compressed, reps)
        stock_size = stock_compressed.size
        stock_mt_size = stock_mt_compressed.size
        stock_ok = stock_decoded == data && stock_mt_decoded == data
      end
      all_ok = false unless ours_ok && mt_ok && stock_ok
      ratio = compressed.size.to_f / data.size.to_f
      mt_ratio = mt_compressed.size.to_f / data.size.to_f
      stock_mt_ratio = stock_mt_size.to_f / data.size.to_f
      STDOUT.puts "%12s %9d %9d %8.4fx %9d %8.4fx %9d %8.4fx %10.1f %10.1f %10.1f %10.1f %10.1f %10.1f %s" % [
        name, compressed.size, stock_size, ratio, mt_compressed.size, mt_ratio,
        stock_mt_size, stock_mt_ratio,
        mbps(size, ours_c_ms), mbps(size, ours_mt_c_ms),
        mbps(size, stock_c_ms), mbps(size, stock_mt_c_ms),
        mbps(size, ours_d_ms), mbps(size, stock_d_ms),
        ours_ok && mt_ok && stock_ok ? "ok" : "MISMATCH",
      ]
    end
    all_ok
  end
end

begin
  exit(ZstdThroughput.run(ARGV) ? 0 : 1)
rescue ex
  STDERR.puts ex.message
  exit 1
end
