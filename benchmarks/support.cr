# Shared fixtures, timing, and runner for the cross-library benchmark
# harnesses in this directory. Both libraries run the identical loop so
# reported throughput is comparable.
module ZstdBenchmark
  PATTERNS = ["text-like", "repetitive", "random", "zeros"]
  SIZES    = [65_536, 1_048_576, 16_777_216]
  REPS     = 5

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

  def self.parse_levels(args : Array(String)) : Array(Int32)
    args.empty? ? [1, 3, 9] : args.map(&.to_i)
  end

  def self.run(lib_name : String, levels : Array(Int32), sizes : Array(Int32) = SIZES,
               reps : Int32 = REPS, &factory : Tuple(Int32, Int32) -> Tuple(Proc(Bytes, Bytes), Proc(Bytes, Bytes))) : Nil
    puts "lib,level,pattern,size,compressed,compress_ms,decompress_ms,status"
    levels.each do |level|
      sizes.each do |size|
        encode, decode = factory.call({level, size})
        PATTERNS.each do |name|
          data = generate(name, size)
          compressed = Bytes.empty
          best_c : Float64 = Float64::INFINITY
          best_d : Float64 = Float64::INFINITY
          status = begin
            (reps + 1).times do |i|
              t0 = now
              compressed = encode.call(data)
              dt = (now - t0).total_milliseconds
              best_c = dt if i > 0 && dt < best_c
            end
            decoded = Bytes.empty
            (reps + 1).times do |i|
              t0 = now
              decoded = decode.call(compressed)
              dt = (now - t0).total_milliseconds
              best_d = dt if i > 0 && dt < best_d
            end
            decoded == data ? "ok" : "MISMATCH"
          rescue ex
            "ERROR:#{ex.class}"
          end
          puts "#{lib_name},#{level},#{name},#{size},#{compressed.size},#{best_c.round(4)},#{best_d.round(4)},#{status}"
          STDOUT.flush
        end
      end
    end
  end
end
