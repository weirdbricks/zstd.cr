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
end
