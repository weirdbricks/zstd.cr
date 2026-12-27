#!/usr/bin/env crystal
require "../src/zstd"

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

  def self.measure_ours(data : Bytes, level : Int32, reps : Int32) : Tuple(Int32, Float64, Float64, Bool)
    compressed = Bytes.empty
    started = now
    reps.times { compressed = Zstd.compress(data, level, true) }
    compress_ms = (now - started).total_milliseconds / reps
    decoded = Bytes.empty
    started = now
    reps.times { decoded = Zstd.decompress(compressed) }
    decompress_ms = (now - started).total_milliseconds / reps
    {compressed.size, compress_ms, decompress_ms, decoded == data}
  end

  def self.stock_compress(exe : String, data : Bytes, level : Int32) : Bytes
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(exe, ["-#{level}", "-T1", "-q", "-c"], input: IO::Memory.new(data),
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

  def self.measure_stock(exe : String, data : Bytes, level : Int32, reps : Int32) : Tuple(Int32, Float64, Float64, Bool)
    compressed = Bytes.empty
    started = now
    reps.times { compressed = stock_compress(exe, data, level) }
    compress_ms = (now - started).total_milliseconds / reps
    decoded = Bytes.empty
    started = now
    reps.times { decoded = stock_decompress(exe, compressed) }
    decompress_ms = (now - started).total_milliseconds / reps
    {compressed.size, compress_ms, decompress_ms, decoded == data}
  end

  def self.parse_args(args : Array(String)) : Tuple(Int32, Array(Int32))
    level = 3
    sizes = SIZES.dup
    i = 0
    while i < args.size
      case args[i]
      when "--level"
        i += 1
        level = (args[i]? || raise "--level needs a value").to_i
      when "--size"
        i += 1
        sizes = [(args[i]? || raise "--size needs a value").to_i]
      else
        raise "unknown argument #{args[i]}"
      end
      i += 1
    end
    {level, sizes}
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

  def self.report_row(exe : String?, name : String, data : Bytes, level : Int32, reps : Int32) : Bool
    ours_size, ours_c, ours_d, ours_ok = measure_ours(data, level, reps)
    stock_size = 0
    stock_c = 0.0
    stock_d = 0.0
    stock_ok = true
    if exe
      stock_size, stock_c, stock_d, stock_ok = measure_stock(exe, data, level, reps)
    end
    ratio = ours_size.to_f / data.size.to_f
    status = ours_ok && stock_ok ? "ok" : "MISMATCH"
    STDOUT.puts "%12s %9d %6d %9d %9d %8.4fx %7.2fms %7.2fms %7.2fms %7.2fms %s" % [
      name, data.size, level, ours_size, exe ? stock_size : 0, ratio,
      ours_c, stock_c, ours_d, stock_d, status,
    ]
    ours_ok && stock_ok
  end

  def self.run(args : Array(String)) : Bool
    if args.includes?("--help") || args.includes?("-h")
      STDOUT.puts "usage: compare [--level N] [--size BYTES]"
      return true
    end

    level, sizes = parse_args(args)
    exe = Process.find_executable("zstd")
    print_stock_version(exe)
    STDOUT.puts "%12s %9s %6s %9s %9s %9s %8s %8s %8s %8s %s" % [
      "pattern", "input", "level", "ours", "stock", "ratio", "ours-c", "stock-c",
      "ours-d", "stock-d", "status",
    ]

    all_ok = true
    sizes.each do |size|
      PATTERNS.each do |name|
        reps = size <= 65_536 ? 5 : 3
        all_ok = false unless report_row(exe, name, generate(name, size), level, reps)
      end
    end
    STDOUT.puts "timings include zstd CLI process startup for stock; -d columns omit compression"
    all_ok
  end
end

begin
  exit(ZstdCompare.run(ARGV) ? 0 : 1)
rescue ex
  STDERR.puts ex.message
  exit 1
end
