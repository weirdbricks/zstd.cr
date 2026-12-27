require "./spec_helper"

module ZstdRoundtripSpecHelpers
  def zstd_rt_shapes : Array(NamedTuple(name: String, data: Bytes))
    shapes = [] of NamedTuple(name: String, data: Bytes)
    shapes << {name: "empty", data: Bytes.empty}
    shapes << {name: "hello", data: bytes_of("hello")}
    shapes << {name: "repetitive", data: ("abcabcabc" * 700).to_slice.dup}
    shapes << {name: "text", data: ("lorem ipsum dolor sit amet " * 1000).to_slice.dup}
    shapes << {name: "random_8k", data: random_bytes(8192, 21_u64)}
    shapes << {name: "zeros_32k", data: Bytes.new(32_768, 0_u8)}
    shapes << {name: "sparse", data: Bytes.new(32_768) { |i| (i % 1024 == 0) ? (i // 1024).to_u8 : 0_u8 }}
    shapes << {name: "alternating", data: Bytes.new(16_384) { |i| (i % 2 == 0) ? 0xAA_u8 : 0x55_u8 }}
    shapes << {name: "periodic_7", data: Bytes.new(20_000) { |i| (i % 7).to_u8 }}
    shapes << {name: "periodic_251", data: Bytes.new(40_000) { |i| (i % 251).to_u8 }}
    shapes << {name: "block_minus_1", data: random_bytes(131_071, 31_u64)}
    shapes << {name: "block_exact", data: random_bytes(131_072, 32_u64)}
    shapes << {name: "block_plus_1", data: random_bytes(131_073, 33_u64)}
    shapes << {name: "cross_260k", data: Bytes.new(260_000) { |i| ((i // 17) % 256).to_u8 }}
    shapes
  end

  def zstd_rt_level_shapes : Array(NamedTuple(name: String, data: Bytes))
    shapes = [] of NamedTuple(name: String, data: Bytes)
    shapes << {name: "empty", data: Bytes.empty}
    shapes << {name: "hello", data: bytes_of("hello")}
    shapes << {name: "repetitive", data: ("abcabcabc" * 700).to_slice.dup}
    shapes << {name: "text", data: ("lorem ipsum dolor sit amet " * 1000).to_slice.dup}
    shapes << {name: "random_8k", data: random_bytes(8192, 41_u64)}
    shapes << {name: "zeros_32k", data: Bytes.new(32_768, 0_u8)}
    shapes << {name: "alternating", data: Bytes.new(16_384) { |i| (i % 2 == 0) ? 0xAA_u8 : 0x55_u8 }}
    shapes << {name: "periodic_7", data: Bytes.new(20_000) { |i| (i % 7).to_u8 }}
    shapes << {name: "block_plus_1", data: Bytes.new(131_073) { |i| ((i // 13) % 256).to_u8 }}
    shapes
  end

  def zstd_rt_assert_decodes_or_raises(data : Bytes, max_size : Int32)
    Zstd.decompress(data, max_size: max_size)
  rescue Zstd::Error
    nil
  rescue ex
    flunk("decompress leaked #{ex.class.name}: #{ex.message} for #{data.size} bytes")
  end

  def zstd_rt_assert_truncation_raises_corruption(data : Bytes, max_size : Int32, context : String)
    begin
      Zstd.decompress(data, max_size: max_size)
    rescue Zstd::CorruptionError
      return
    rescue ex
      flunk("#{context}: truncated input of #{data.size} bytes raised #{ex.class.name} instead of Zstd::CorruptionError: #{ex.message}")
    end
    flunk("#{context}: truncated input of #{data.size} bytes decoded successfully instead of raising Zstd::CorruptionError")
  end
end

class Minitest::Spec
  include ZstdRoundtripSpecHelpers
end

describe "zstd in-process roundtrip" do
  it "roundtrips every small size from 0 to 64 bytes" do
    (0..64).each do |size|
      data = random_bytes(size, 1000_u64 + size.to_u64)
      compressed = Zstd.compress(data)
      assert_equal data, Zstd.decompress(compressed), "size=#{size}"
    end
  end

  it "roundtrips deterministic random seeds" do
    [1_u64, 2_u64, 3_u64, 4_u64, 5_u64].each do |seed|
      data = random_bytes(1024, seed)
      compressed = Zstd.compress(data, 3, true)
      assert_equal data, Zstd.decompress(compressed), "seed=#{seed}"
    end
  end

  it "roundtrips structured shapes with and without checksum" do
    zstd_rt_shapes.each do |shape|
      [true, false].each do |checksum|
        compressed = Zstd.compress(shape[:data], 3, checksum)
        assert_equal shape[:data], Zstd.decompress(compressed),
          "shape=#{shape[:name]} checksum=#{checksum}"
      end
    end
  end

  it "roundtrips across levels 1, 3, 9 and -1 with and without checksum" do
    zstd_rt_level_shapes.each do |shape|
      [1, 3, 9, -1].each do |level|
        [true, false].each do |checksum|
          compressed = Zstd.compress(shape[:data], level, checksum)
          assert_equal shape[:data], Zstd.decompress(compressed),
            "shape=#{shape[:name]} level=#{level} checksum=#{checksum}"
        end
      end
    end
  end

  it "reuses a Decoder across frames with distinct entropy tables" do
    decoder = Zstd::Decoder.new
    shapes = [
      ("the quick brown fox " * 2000).to_slice.dup,
      ("0123456789abcdef" * 1000).to_slice.dup,
      ("zstd sequence tables " * 800).to_slice.dup,
    ]
    (shapes + shapes.reverse).each_with_index do |data, index|
      compressed = Zstd.compress(data, 3, true)
      assert_equal data, decoder.decompress(compressed), "frame #{index}"
    end
  end

  it "roundtrips through Encoder, Decoder and decompress_to_io" do
    data = ("stream to io " * 2000).to_slice.dup
    encoder = Zstd::Encoder.new(level: 3, checksum: false)
    compressed = encoder.compress(data)
    decoder = Zstd::Decoder.new(verify_checksum: true)
    assert_equal data, decoder.decompress(compressed)

    io = IO::Memory.new
    written = decoder.decompress_to_io(compressed, io)
    assert_equal data.size.to_u64, written
    assert_equal data, io.to_slice.dup

    io2 = IO::Memory.new
    written2 = Zstd.decompress_to_io(Zstd.compress(data, 1, true), io2)
    assert_equal data.size.to_u64, written2
    assert_equal data, io2.to_slice.dup
  end
end

describe "zstd mutation resilience" do
  it "rejects every truncated compressed frame prefix with CorruptionError" do
    bases = [
      {name: "hello", data: bytes_of("hello")},
      {name: "text", data: ("mutation fuzzing " * 300).to_slice.dup},
      {name: "repetitive", data: ("abc123" * 500).to_slice.dup},
      {name: "random", data: random_bytes(1024, 77_u64)},
    ]
    bases.each do |base|
      [true, false].each do |checksum|
        compressed = Zstd.compress(base[:data], 3, checksum)
        limit = base[:data].size * 4 + 4096
        if compressed.size <= 64
          lengths = (0...compressed.size).to_a
        else
          step = compressed.size // 64
          step = 1 if step < 1
          lengths = (0...compressed.size).step(step).to_a
          (compressed.size - 8...compressed.size).each do |prefix_len|
            lengths << prefix_len if prefix_len >= 0 && prefix_len < compressed.size
          end
          lengths = lengths.uniq
          lengths.sort!
        end
        lengths.each do |len|
          zstd_rt_assert_truncation_raises_corruption(
            compressed[0, len], limit, "base=#{base[:name]} checksum=#{checksum} len=#{len}"
          )
        end
      end
    end
  end

  it "handles byte mutations without leaking non-zstd errors" do
    bases = [
      {name: "hello", data: bytes_of("hello")},
      {name: "text", data: ("mutation fuzzing " * 300).to_slice.dup},
      {name: "repetitive", data: ("abc123" * 500).to_slice.dup},
      {name: "random", data: random_bytes(1024, 77_u64)},
    ]
    bases.each do |base|
      [true, false].each do |checksum|
        compressed = Zstd.compress(base[:data], 3, checksum)
        limit = base[:data].size * 4 + 4096
        positions = [0, 1, 2, 3, 4, 5, compressed.size // 2,
                     compressed.size - 4, compressed.size - 2, compressed.size - 1]
        rng = Random.new(0xBEEF_u64 + compressed.size.to_u64)
        8.times { positions << rng.rand(compressed.size) }
        positions.uniq.each do |pos|
          next if pos < 0 || pos >= compressed.size
          [0x01_u8, 0xFF_u8].each do |mask|
            mutated = compressed.dup
            mutated[pos] ^= mask
            zstd_rt_assert_decodes_or_raises(mutated, limit)
          end
        end
      end
    end
  end

  it "rejects random garbage bytes with a zstd error" do
    sizes = [0, 1, 2, 3, 4, 5, 7, 8, 15, 16, 31, 64, 128, 256, 1024]
    sizes.each_with_index do |size, idx|
      garbage = random_bytes(size, 9000_u64 + idx.to_u64)
      assert_raises(Zstd::Error) { Zstd.decompress(garbage) }
    end
    assert_raises(Zstd::Error) { Zstd.decompress(Bytes.new(32, 0_u8)) }
  end
end
