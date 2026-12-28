require "./spec_helper"

module MultithreadingSpecHelpers
  def mt_fixture(kind : String, size : Int32) : Bytes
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
    else
      Bytes.new(size, 0_u8)
    end
  end
end

class MultithreadingParallelRangeProbe < Zstd::Encoder
  def ranges(data : Bytes) : Array(Tuple(Int32, Int32, Bool))
    parallel_chunk_ranges(data)
  end

  def self.plan_for(size : Int64) : Int64
    output_plan_for(size)
  end

  def self.capacity_for(size : Int64) : Int32
    output_capacity_for(size)
  end

  def self.ranges_for(size : Int64, workers : Int32) : Array(Tuple(Int32, Int32, Bool))
    parallel_chunk_ranges_for(size, workers)
  end
end

describe "zstd multithreaded compression" do
  include MultithreadingSpecHelpers

  it "validates the worker count" do
    assert_raises(ArgumentError) { Zstd::Encoder.new(workers: 0) }
    assert_raises(ArgumentError) { Zstd::Encoder.new(workers: -3) }
    assert_raises(ArgumentError) { Zstd.compress("abc", workers: 0) }
  end

  it "keeps the default single-threaded path byte-identical" do
    data = mt_fixture("text-like", 600_000)
    default = Zstd.compress(data, level: 1, checksum: true)
    single = Zstd.compress(data, level: 1, checksum: true, workers: 1)
    assert_equal(default, single, "workers: 1 matches default output")
    assert_equal(data, Zstd.decompress(single), "single-threaded roundtrip")
  end

  it "roundtrips multithreaded frames across patterns, levels, and sizes" do
    [1, 3, 9].each do |level|
      [2, 4, 8].each do |workers|
        ["text-like", "repetitive", "random", "zeros"].each do |pattern|
          [300_000, 1_048_576].each do |size|
            data = mt_fixture(pattern, size)
            compressed = Zstd.compress(data, level: level, checksum: true,
              workers: workers)
            assert_equal(data, Zstd.decompress(compressed),
              "level=#{level} workers=#{workers} pattern=#{pattern} size=#{size}")
          end
        end
      end
    end
  end

  it "emits one standard frame with total size and checksum metadata" do
    data = mt_fixture("text-like", 1_048_576)
    compressed = Zstd.compress(data, level: 3, checksum: true, workers: 4)
    header = Zstd.frame_info(compressed)
    assert_equal(data.size.to_u64, header.frame_content_size,
      "frame content size covers the whole input")
    assert(header.content_checksum?, "frame checksum flag is set")
    assert(header.single_segment?, "1 MiB frame is single-segment")
    assert_equal(data, Zstd.decompress(compressed), "checksum verifies")
  end

  it "is deterministic for a given worker count and encodes deterministically on reuse" do
    data = mt_fixture("text-like", 700_000)
    first = Zstd.compress(data, level: 1, checksum: true, workers: 4)
    second = Zstd.compress(data, level: 1, checksum: true, workers: 4)
    assert_equal(first, second, "same input and worker count give identical bytes")

    encoder = Zstd::Encoder.new(level: 1, checksum: true, workers: 4)
    reuse1 = encoder.compress(data)
    reuse2 = encoder.compress(data)
    assert_equal(first, reuse1, "reused encoder matches one-shot parallel output")
    assert_equal(first, reuse2, "reused encoder stays deterministic")
  end

  it "handles checksum-disabled, empty, and small inputs" do
    small = mt_fixture("text-like", 4096)
    assert_equal(small, Zstd.decompress(Zstd.compress(small, workers: 4)))
    empty = Bytes.empty
    assert_equal(empty, Zstd.decompress(Zstd.compress(empty, workers: 4)))
    assert_equal(small, Zstd.decompress(Zstd.compress(small, checksum: false, workers: 4)))

    large = mt_fixture("text-like", 500_000)
    frame = Zstd.compress(large, checksum: false, workers: 4)
    refute(Zstd.frame_info(frame).content_checksum?, "checksum flag off")
    assert_equal(large, Zstd.decompress(frame), "no-checksum parallel roundtrip")
  end

  it "matches maximum accepted output size and rejects one byte less" do
    data = mt_fixture("text-like", 500_000)
    compressed = Zstd.compress(data, workers: 4)
    assert_equal(data, Zstd.decompress(compressed, max_size: data.size))
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(compressed, max_size: data.size - 1)
    end
  end

  it "supports raw dictionaries in multithreaded mode" do
    dictionary = bytes_of("the quick brown fox zstandard compression dictionary " * 40)
    data = mt_fixture("text-like", 700_000)
    compressed = Zstd.compress(data, level: 1, dictionary: dictionary, workers: 4)
    assert_equal(data, Zstd.decompress(compressed, dictionary: dictionary),
      "parallel frame decodes with its dictionary")
    with_dict = Zstd.compress(data, level: 1, dictionary: dictionary, workers: 4)
    without = Zstd.compress(data, level: 1, workers: 4)
    assert(with_dict.size < without.size,
      "dictionary helps parallel compression: #{with_dict.size} < #{without.size}")
  end

  it "decodes multithreaded frames with the zstd CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    data = mt_fixture("text-like", 1_048_576)
    compressed = Zstd.compress(data, level: 1, checksum: true, workers: 4)
    assert_equal(data, zstd_cli_decompress(compressed),
      "zstd CLI decodes the parallel frame")
  end

  it "partitions non-divisible block counts into exactly min(workers, total_blocks) chunks" do
    cases = [
      {2, 8, [1, 1]},
      {5, 4, [2, 1, 1, 1]},
      {6, 4, [2, 2, 1, 1]},
      {7, 3, [3, 2, 2]},
      {9, 8, [2, 1, 1, 1, 1, 1, 1, 1]},
      {12, 4, [3, 3, 3, 3]},
      {16, 15, [2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]},
      {17, 8, [3, 2, 2, 2, 2, 2, 2, 2]},
    ]
    cases.each do |blocks, workers, counts|
      size = blocks * Zstd::MAX_BLOCK_SIZE - 17
      data = Bytes.new(size)
      probe = MultithreadingParallelRangeProbe.new(workers: workers)
      ranges = probe.ranges(data)
      assert_equal(counts.size, ranges.size,
        "blocks=#{blocks} workers=#{workers} job count")
      expected_start = 0
      ranges.each_with_index do |(start, length, is_last), idx|
        assert_equal(expected_start, start,
          "blocks=#{blocks} workers=#{workers} range #{idx} start")
        assert_equal(idx == counts.size - 1, is_last,
          "blocks=#{blocks} workers=#{workers} range #{idx} last flag")
        expected_length = if idx == counts.size - 1
                            size - start
                          else
                            counts[idx] * Zstd::MAX_BLOCK_SIZE
                          end
        assert_equal(expected_length, length,
          "blocks=#{blocks} workers=#{workers} range #{idx} length")
        assert_equal(0, start % Zstd::MAX_BLOCK_SIZE,
          "blocks=#{blocks} workers=#{workers} range #{idx} block aligned")
        expected_start += length
      end
      assert_equal(size, expected_start,
        "blocks=#{blocks} workers=#{workers} ranges cover all input")
    end
  end

  it "roundtrips non-divisible parallel partitions with one final block and checksum" do
    [{655_360, 4}, {1_179_648, 8}, {2_228_224, 8}].each do |size, workers|
      data = mt_fixture("text-like", size)
      compressed = Zstd.compress(data, level: 1, checksum: true, workers: workers)
      assert_equal(data, Zstd.decompress(compressed),
        "size=#{size} workers=#{workers} roundtrip")
      info = Zstd.frame_info(compressed)
      assert_equal(size.to_u64, info.frame_content_size,
        "size=#{size} workers=#{workers} frame content size")
      assert(info.content_checksum?,
        "size=#{size} workers=#{workers} checksum flag")
      pos = info.header_size
      blocks = 0
      loop do
        header = Zstd.read_u24_le(compressed, pos)
        pos += 3
        block_type = ((header >> 1) & 3_u32).to_u8
        block_size = (header >> 3).to_i32
        blocks += 1
        pos += block_type == 1_u8 ? 1 : block_size
        if (header & 1_u32) != 0
          break
        end
      end
      assert_equal((size + Zstd::MAX_BLOCK_SIZE - 1) // Zstd::MAX_BLOCK_SIZE,
        blocks, "size=#{size} workers=#{workers} block count")
      assert_equal(compressed.size - 4, pos,
        "size=#{size} workers=#{workers} only the final block ends the frame")
    end
  end

  it "switches from single-threaded to parallel at exactly two 128 KiB blocks" do
    rng = Random.new(0x5154_u64)
    block = Bytes.new(Zstd::MAX_BLOCK_SIZE) { rng.rand(256).to_u8 }
    below = block + block[0, Zstd::MAX_BLOCK_SIZE - 1]
    assert_equal(262_143, below.size)
    single_below = Zstd.compress(below, level: 1, workers: 1)
    many_below = Zstd.compress(below, level: 1, workers: 8)
    assert_equal(single_below, many_below,
      "262,143 bytes stays on the single-threaded path")
    assert_equal(below, Zstd.decompress(many_below))

    at = block + block
    assert_equal(262_144, at.size)
    probe = MultithreadingParallelRangeProbe.new(workers: 8)
    ranges = probe.ranges(at)
    assert_equal(2, ranges.size, "262,144 bytes plans two jobs")
    assert_equal({0, Zstd::MAX_BLOCK_SIZE, false}, ranges[0])
    assert_equal({Zstd::MAX_BLOCK_SIZE, Zstd::MAX_BLOCK_SIZE, true}, ranges[1])
    single_at = Zstd.compress(at, level: 1, workers: 1)
    many_at = Zstd.compress(at, level: 1, workers: 8)
    assert_equal(at, Zstd.decompress(many_at), "262,144 bytes parallel roundtrip")
    assert(many_at.size > single_at.size,
      "262,144 bytes takes the parallel path with fresh chunk history")
  end

  it "roundtrips parallel frames above eight MiB with the default 8 MiB window" do
    size = 8 * 1024 * 1024 + 17
    data = mt_fixture("repetitive", size)
    probe = MultithreadingParallelRangeProbe.new(workers: 8)
    ranges = probe.ranges(data)
    assert_equal(8, ranges.size, "65 blocks use all 8 workers")
    assert_equal(9, ranges[0][1] // Zstd::MAX_BLOCK_SIZE,
      "first job gets the remainder block")
    compressed = Zstd.compress(data, level: 1, checksum: true, workers: 8)
    info = Zstd.frame_info(compressed)
    refute(info.single_segment?, "frame above 8 MiB is not single-segment")
    assert_equal(8_u64 * 1024_u64 * 1024_u64, info.window_size,
      "default window is 8 MiB")
    assert_equal(size.to_u64, info.frame_content_size,
      "frame content size covers the whole input")
    assert(info.content_checksum?, "checksum flag is set")
    assert_equal(data, Zstd.decompress(compressed),
      "8 MiB+ parallel frame roundtrips with checksum")
    assert_equal(compressed,
      Zstd.compress(data, level: 1, checksum: true, workers: 8),
      "8 MiB+ parallel output is deterministic")
  end
end

describe "zstd encoder size-plan and parallel range Int64 math (issue 102)" do
  it "computes near-2GiB output plans and chunk ranges without Int32 overflow" do
    max = Int32::MAX.to_i64
    blocks = (max + Zstd::MAX_BLOCK_SIZE - 1) // Zstd::MAX_BLOCK_SIZE
    plan = MultithreadingParallelRangeProbe.plan_for(max)
    assert_equal max + 64 + blocks * 3, plan, "Int64 output plan survives near-2GiB size"
    assert plan > Int32::MAX.to_i64, "plan exceeds Int32 range"
    assert_equal Int32::MAX, MultithreadingParallelRangeProbe.capacity_for(max),
      "IO capacity hint clamps to Int32::MAX"

    [4, 8].each do |workers|
      size = max - 17
      ranges = MultithreadingParallelRangeProbe.ranges_for(size, workers)
      assert_equal workers, ranges.size, "workers=#{workers} job count"
      covered = 0_i64
      ranges.each_with_index do |(start, length, is_last), idx|
        assert_equal 0, start % Zstd::MAX_BLOCK_SIZE, "range #{idx} block-aligned"
        assert_equal idx == ranges.size - 1, is_last, "range #{idx} last flag"
        assert length > 0, "range #{idx} non-empty"
        covered += length
      end
      assert_equal size, covered, "ranges cover the full near-2GiB input"
    end

    error = assert_raises(Zstd::LimitError) do
      MultithreadingParallelRangeProbe.ranges_for(max + 1, 4)
    end
    assert error.message.to_s.includes?("input too large"), "explicit size-limit message"
  end
end
