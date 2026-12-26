require "./spec_helper"

module ZstdEncoderSpecHelpers
  def zstd_encoder_payloads : Array(NamedTuple(name: String, data: Bytes))
    sentence = "The quick brown fox jumps over the lazy dog. "
    payloads = [] of NamedTuple(name: String, data: Bytes)
    payloads << {name: "empty", data: Bytes.empty}
    payloads << {name: "one", data: "a".to_slice.dup}
    payloads << {name: "hello", data: "hello zstd".to_slice.dup}
    payloads << {name: "repetitive", data: ("abc" * 10_000).to_slice.dup}
    payloads << {name: "rle", data: ("q" * 50_000).to_slice.dup}
    payloads << {name: "text", data: (sentence * 2_000).to_slice.dup}
    rng = Random.new(42_u64)
    payloads << {name: "random_50k", data: Bytes.new(50_000) { rng.rand(256).to_u8 }}
    payloads << {name: "binary", data: Bytes.new(256, &.to_u8)}
    payloads << {name: "block_131071", data: Bytes.new(131_071) { |i| ((i // 13) % 256).to_u8 }}
    payloads << {name: "block_131072", data: Bytes.new(131_072) { |i| ((i // 11) % 256).to_u8 }}
    payloads << {name: "block_131073", data: Bytes.new(131_073) { |i| ((i // 17) % 256).to_u8 }}
    payloads << {name: "cross_200k", data: Bytes.new(200_000) { |i| ((i % 200) + (i // 900) % 50).to_u8 }}
    payloads << {name: "cross_300k", data: Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 }}
    rng2 = Random.new(7_u64)
    payloads << {name: "low_entropy", data: Bytes.new(100_000) { rng2.rand(16).to_u8 }}
    payloads
  end

  def zstd_encoder_first_block_header(frame : Bytes) : UInt32
    info = Zstd.frame_info(frame)
    Zstd.read_u24_le(frame, info.header_size)
  end

  def zstd_de_bruijn_sequence(k : Int32, n : Int32) : Array(Int32)
    a = Array(Int32).new(k * n, 0)
    seq = [] of Int32
    zstd_de_bruijn_step(1, 1, k, n, a, seq)
    seq
  end

  def zstd_de_bruijn_step(t : Int32, p : Int32, k : Int32, n : Int32,
                          a : Array(Int32), seq : Array(Int32)) : Nil
    if t > n
      if n % p == 0
        (1..p).each { |i| seq << a[i] }
      end
    else
      a[t] = a[t - p]
      zstd_de_bruijn_step(t + 1, p, k, n, a, seq)
      j = a[t - p] + 1
      while j < k
        a[t] = j
        zstd_de_bruijn_step(t + 1, t, k, n, a, seq)
        j += 1
      end
    end
  end
end

class Minitest::Spec
  include ZstdEncoderSpecHelpers
end

describe Zstd::Encoder do
  it "roundtrips payloads in process with and without checksum" do
    zstd_encoder_payloads.each do |payload|
      [true, false].each do |checksum|
        encoder = Zstd::Encoder.new(3, checksum)
        compressed = encoder.compress(payload[:data])
        decoder = Zstd::Decoder.new(verify_checksum: checksum)
        decoded = decoder.decompress(compressed)
        assert_equal payload[:data], decoded, "payload=#{payload[:name]} checksum=#{checksum}"
      end
    end
  end

  it "roundtrips every tiny size from 0 to 48 bytes" do
    (0..48).each do |size|
      rng = Random.new(2000_u64 + size.to_u64)
      data = Bytes.new(size) { rng.rand(256).to_u8 }
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert_equal data, Zstd.decompress(compressed), "size=#{size}"
    end
  end

  it "roundtrips across compression levels" do
    data = ("level tuning sample " * 2000).to_slice.dup
    [-5, -1, 1, 3, 9, 19, 22].each do |level|
      compressed = Zstd::Encoder.new(level, true).compress(data)
      assert_equal data, Zstd.decompress(compressed), "level=#{level}"
    end
  end

  it "rejects compression levels outside the allowed range" do
    assert_raises(ArgumentError) { Zstd::Encoder.new(Zstd::MAX_LEVEL + 1) }
    assert_raises(ArgumentError) { Zstd::Encoder.new(Zstd::MIN_LEVEL - 1) }
  end

  it "compresses repetitive and text data to much smaller frames" do
    repetitive = ("abc" * 10_000).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(repetitive)
    assert compressed.size < repetitive.size // 100
    assert_equal repetitive, Zstd.decompress(compressed)

    text = ("The quick brown fox jumps over the lazy dog. " * 2000).to_slice.dup
    text_frame = Zstd::Encoder.new(3, true).compress(text)
    assert text_frame.size < text.size // 10
    assert_equal text, Zstd.decompress(text_frame)
  end

  it "encodes a repeated single byte as an RLE block" do
    data = ("z" * 50_000).to_slice.dup
    compressed = Zstd::Encoder.new(3, false).compress(data)
    assert_equal data, Zstd.decompress(compressed)
    header = zstd_encoder_first_block_header(compressed)
    assert_equal Zstd::BlockType::RLE, ((header >> 1) & 3_u32).to_u8
    assert_equal 1_u32, header & 1_u32
    assert_equal 50_000, (header >> 3).to_i32
    assert compressed.size < 32
  end

  it "writes minimal frame headers with matching content sizes" do
    [0, 1, 255, 256, 1000, 65_791, 65_792, 131_072].each do |size|
      data = Bytes.new(size, 0_u8)
      frame = Zstd::Encoder.new(3, true).compress(data)
      assert_equal Zstd::MAGIC, Zstd.read_u32_le(frame, 0), "size=#{size}"
      info = Zstd.frame_info(frame)
      assert_equal size.to_u64, info.frame_content_size, "size=#{size}"
      assert info.content_checksum?, "size=#{size}"
      assert info.single_segment?, "size=#{size}"
      assert_equal size.to_u64, info.window_size, "size=#{size}"
      expected_flag = size <= 255 ? 0_u8 : (size <= 65_791 ? 1_u8 : 2_u8)
      assert_equal expected_flag, info.frame_content_size_flag, "size=#{size}"
      assert_equal data, Zstd.decompress(frame), "size=#{size}"

      no_check = Zstd::Encoder.new(3, false).compress(data)
      refute Zstd.frame_info(no_check).content_checksum?, "size=#{size}"
      assert_equal data, Zstd.decompress(no_check), "size=#{size}"
    end
  end

  it "appends the optional content checksum" do
    data = "checksum check payload".to_slice.dup
    with_sum = Zstd::Encoder.new(3, true).compress(data)
    without_sum = Zstd::Encoder.new(3, false).compress(data)
    assert_equal without_sum.size + 4, with_sum.size
    assert Zstd.frame_info(with_sum).content_checksum?
    refute Zstd.frame_info(without_sum).content_checksum?
    assert_equal data, Zstd.decompress(with_sum)
    assert_equal data, Zstd.decompress(without_sum)
  end

  it "accepts String input directly" do
    text = "string encoder input " * 50
    compressed = Zstd::Encoder.new(3, true).compress(text)
    assert_equal text.to_slice.dup, Zstd.decompress(compressed)
  end

  it "is deterministic for identical inputs and settings" do
    data = ("deterministic sample " * 1500).to_slice.dup
    first = Zstd::Encoder.new(3, true).compress(data)
    second = Zstd::Encoder.new(3, true).compress(data)
    assert_equal first, second
  end

  it "produces frames the zstd CLI decodes" do
    skip "zstd CLI not installed" unless zstd_cli
    zstd_encoder_payloads.each do |payload|
      [true, false].each do |checksum|
        compressed = Zstd.compress(payload[:data], 3, checksum)
        assert_equal payload[:data], zstd_cli_decompress(compressed),
          "payload=#{payload[:name]} checksum=#{checksum}"
      end
    end
  end

  it "produces CLI-decodable frames at several levels" do
    skip "zstd CLI not installed" unless zstd_cli
    data = ("cli level sample " * 3000).to_slice.dup
    [-5, -1, 1, 3, 9, 19, 22].each do |level|
      compressed = Zstd.compress(data, level, true)
      assert_equal data, zstd_cli_decompress(compressed), "level=#{level}"
    end
  end

  it "uses Huffman literals for low-repetition ASCII data" do
    rng = Random.new(123_u64)
    alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,\n"
    data = Bytes.new(60_000) { alphabet.byte_at(rng.rand(alphabet.bytesize)).to_u8 }
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size < data.size
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = compressed[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "emits single-stream Huffman literals for small skewed literal blocks" do
    sequence = zstd_de_bruijn_sequence(8, 3)
    prefix = Bytes.new(400) { |i| (97 + sequence[i]).to_u8 }
    io = IO::Memory.new
    6.times { io.write(prefix) }
    data = io.to_slice.dup
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size < prefix.size
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = compressed[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8
    assert_equal 0_u8, (first_literal_byte >> 2) & 3_u8
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "emits a non-single-segment frame above eight MiB" do
    data = Bytes.new(8 * 1024 * 1024 + 17) { |i| (i % 256).to_u8 }
    compressed = Zstd.compress(data)
    info = Zstd.frame_info(compressed)
    refute info.single_segment?
    assert_equal 8_u64 * 1024_u64 * 1024_u64, info.window_size
    assert_equal data.size.to_u64, info.frame_content_size
    assert_equal data, Zstd.decompress(compressed)
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end
end
