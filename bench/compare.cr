#!/usr/bin/env crystal
require "../src/zstd"
require "./cli_level"

module ZstdCompare
  PATTERNS = ["text-like", "repetitive", "random", "zeros"]
  SIZES    = [65_536, 1_048_576]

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

  # Timings are the best of `reps` runs after one discarded warmup
  # call, matching benchmarks/support.cr. Both sides run with checksum
  # enabled (stock passes `--check`).
  def self.measure_ours(data : Bytes, level : Int32, reps : Int32,
                        workers : Int32 = 1) : Tuple(Int32, Float64, Float64, Bool)
    compressed = Zstd.compress(data, level: level, checksum: true, workers: workers)
    best_c = Float64::INFINITY
    reps.times do
      started = now
      compressed = Zstd.compress(data, level: level, checksum: true, workers: workers)
      elapsed = (now - started).total_milliseconds
      best_c = elapsed if elapsed < best_c
    end
    decoded = Zstd.decompress(compressed)
    best_d = Float64::INFINITY
    reps.times do
      started = now
      decoded = Zstd.decompress(compressed)
      elapsed = (now - started).total_milliseconds
      best_d = elapsed if elapsed < best_d
    end
    {compressed.size, best_c, best_d, decoded == data}
  end

  def self.stock_compress(exe : String, data : Bytes, level : Int32,
                          threads : String = "-T1") : Bytes
    output = IO::Memory.new
    error = IO::Memory.new
    args = [ZstdCliLevel.flag(level), "-q", "-c", "--check"]
    args.insert(1, threads) unless threads.empty?
    status = Process.run(exe, args, input: IO::Memory.new(data),
      output: output, error: error)
    unless status.success?
      raise "zstd failed (#{status.exit_code}): #{error}"
    end
    output.to_slice.dup
  end

  def self.stock_decompress(exe : String, compressed : Bytes) : Bytes
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(exe, ["-d", "-T1", "-q", "-c"], input: IO::Memory.new(compressed),
      output: output, error: error)
    unless status.success?
      raise "zstd -d failed (#{status.exit_code}): #{error}"
    end
    output.to_slice.dup
  end

  def self.measure_stock(exe : String, data : Bytes, level : Int32, reps : Int32,
                         threads : String = "-T1") : Tuple(Int32, Float64, Float64, Bool)
    compressed = stock_compress(exe, data, level, threads)
    best_c = Float64::INFINITY
    reps.times do
      started = now
      compressed = stock_compress(exe, data, level, threads)
      elapsed = (now - started).total_milliseconds
      best_c = elapsed if elapsed < best_c
    end
    decoded = stock_decompress(exe, compressed)
    best_d = Float64::INFINITY
    reps.times do
      started = now
      decoded = stock_decompress(exe, compressed)
      elapsed = (now - started).total_milliseconds
      best_d = elapsed if elapsed < best_d
    end
    {compressed.size, best_c, best_d, decoded == data}
  end

  def self.parse_args(args : Array(String)) : Tuple(Int32, Array(Int32), Int32)
    level = 3
    sizes = SIZES.dup
    workers = 4
    i = 0
    while i < args.size
      case args[i]
      when "--level"
        i += 1
        level = (args[i]? || raise "--level needs a value").to_i
      when "--size"
        i += 1
        sizes = [(args[i]? || raise "--size needs a value").to_i]
      when "--workers"
        i += 1
        workers = (args[i]? || raise "--workers needs a value").to_i
      else
        raise "unknown argument #{args[i]}"
      end
      i += 1
    end
    {level, sizes, workers}
  end

  def self.print_stock_version(exe : String?) : Nil
    if exe
      version = IO::Memory.new
      version_err = IO::Memory.new
      Process.run(exe, ["--version"], output: version, error: version_err)
      STDOUT.puts "stock: #{version.to_s.strip}"
    else
      STDOUT.puts "stock: zstd CLI not found; showing zstd.cr only"
    end
  end

  def self.report_row(exe : String?, name : String, data : Bytes, level : Int32,
                      reps : Int32, workers : Int32 = 4) : Bool
    mt_flag = "-T#{workers}"
    ours_size, ours_c, ours_d, ours_ok = measure_ours(data, level, reps)
    mt_size, ours_mt_c, _mt_d, mt_ok = measure_ours(data, level, reps, workers)
    stock_size = 0
    stock_c = 0.0
    stock_mt_c = 0.0
    stock_d = 0.0
    stock_ok = true
    if exe
      stock_size, stock_c, stock_d, stock_ok = measure_stock(exe, data, level, reps)
      _stock_mt_size, stock_mt_c, _stock_mt_d, stock_mt_ok =
        measure_stock(exe, data, level, reps, mt_flag)
      stock_ok = stock_ok && stock_mt_ok
    end
    ratio = ours_size.to_f / data.size.to_f
    mt_ratio = mt_size.to_f / data.size.to_f
    status = ours_ok && mt_ok && stock_ok ? "ok" : "MISMATCH"
    STDOUT.puts "%12s %9d %6d %9d %9d %8.4fx %9d %8.4fx %7.2fms %7.2fms %7.2fms %7.2fms %7.2fms %7.2fms %s" % [
      name, data.size, level, ours_size, exe ? stock_size : 0, ratio,
      mt_size, mt_ratio, ours_c, ours_mt_c, stock_c, stock_mt_c, ours_d,
      stock_d, status,
    ]
    ours_ok && mt_ok && stock_ok
  end

  def self.run(args : Array(String)) : Bool
    if args.includes?("--help") || args.includes?("-h")
      STDOUT.puts "usage: compare [--level N] [--size BYTES] [--workers N]"
      return true
    end

    level, sizes, workers = parse_args(args)
    exe = Process.find_executable("zstd")
    print_stock_version(exe)
    mt_flag = "-T#{workers}"
    STDOUT.puts "ours-mt uses #{workers} worker(s); stock-c uses -T1 and stock-mt-c uses #{mt_flag}; " \
                "both compress sides run with checksum enabled (stock passes --check)"
    STDOUT.puts "%12s %9s %6s %9s %9s %8s %9s %8s %9s %9s %9s %9s %9s %9s %s" % [
      "pattern", "input", "level", "ours", "stock", "ratio", "ours-mt", "mt-ratio",
      "ours-c", "ours-mt-c", "stock-c", "stock-mt-c(#{mt_flag})", "ours-d",
      "stock-d", "status",
    ]

    all_ok = true
    reps = 5
    sizes.each do |size|
      PATTERNS.each do |name|
        all_ok = false unless report_row(exe, name, generate(name, size), level, reps, workers)
      end
    end
    STDOUT.puts "timings are best of #{reps} runs after one warmup call; stock columns include " \
                "zstd CLI process startup and stdin/stdout transport, zstd.cr columns are " \
                "in-process calls; -d columns omit compression; ours-mt/mt-ratio show the " \
                "multithreaded frame (fresh per-chunk history), not the single-thread size"
    all_ok
  end
end

begin
  exit(ZstdCompare.run(ARGV) ? 0 : 1)
rescue ex
  STDERR.puts ex.message
  exit 1
end
