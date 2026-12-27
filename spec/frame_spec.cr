require "./spec_helper"

module ZstdFrameSpecHelpers
  def zstd_frame_spec_hello : Bytes
    Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x29, 0x00,
      0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0xa3, 0x6d, 0x9f, 0x88]
  end

  def zstd_frame_spec_empty : Bytes
    Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x00, 0x01, 0x00,
      0x00, 0x99, 0xe9, 0xd8, 0x51]
  end

  def zstd_frame_spec_raw(payload : Bytes, descriptor : UInt8 = 0x00_u8,
                          window_descriptor : UInt8 = 0x58_u8) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte(descriptor)
    io.write_byte(window_descriptor)
    header = (payload.size.to_u32 << 3) | 1_u32
    io.write_byte((header & 0xFF).to_u8)
    io.write_byte(((header >> 8) & 0xFF).to_u8)
    io.write_byte(((header >> 16) & 0xFF).to_u8)
    io.write(payload)
    io.to_slice.dup
  end

  def zstd_frame_spec_did_fcs(payload : Bytes) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte(0xA3_u8)
    io.write_bytes(0x11223344_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(1234_u32, IO::ByteFormat::LittleEndian)
    io.write(payload)
    io.to_slice.dup
  end

  # Builds a magic+descriptor frame header with raw content-size field
  # bytes, optionally followed by a window descriptor for
  # non-single-segment frames.
  def zstd_frame_spec_fcs_header(descriptor : UInt8, fcs_bytes : Bytes,
                                 window_descriptor : UInt8? = nil) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte(descriptor)
    if window = window_descriptor
      io.write_byte(window)
    end
    io.write(fcs_bytes)
    io.to_slice.dup
  end
end

class Minitest::Spec
  include ZstdFrameSpecHelpers
end

describe Zstd::FrameHeader do
  it "parses the known hello frame header" do
    header = Zstd::FrameHeader.parse(zstd_frame_spec_hello)
    assert_equal 6, header.header_size
    assert_equal 2_u64 * 1024_u64 * 1024_u64, header.window_size
    assert_nil header.frame_content_size
    assert_nil header.dictionary_id
    refute header.single_segment?
    assert header.content_checksum?
    assert header.checksum?
    assert_equal 0_u8, header.frame_content_size_flag
    assert_equal 0_u8, header.dictionary_id_flag
  end

  it "parses the known empty single-segment frame header" do
    header = Zstd::FrameHeader.parse(zstd_frame_spec_empty)
    assert_equal 6, header.header_size
    assert_equal 0_u64, header.window_size
    assert_equal 0_u64, header.frame_content_size
    assert_nil header.dictionary_id
    assert header.single_segment?
    assert header.content_checksum?
  end

  it "parses window descriptors into window sizes" do
    one_k = Zstd::FrameHeader.parse(
      zstd_frame_spec_raw(bytes_of("a"), window_descriptor: 0x00_u8))
    assert_equal 1024_u64, one_k.window_size
    assert_equal 0_u8, one_k.descriptor
    two_meg = Zstd::FrameHeader.parse(zstd_frame_spec_raw(bytes_of("a")))
    assert_equal 2_u64 * 1024_u64 * 1024_u64, two_meg.window_size
    assert_equal 6, two_meg.header_size
  end

  it "parses dictionary id and frame content size fields" do
    header = Zstd::FrameHeader.parse(zstd_frame_spec_did_fcs(bytes_of("payload")))
    assert_equal 13, header.header_size
    assert_equal 0x11223344_u32, header.dictionary_id
    assert_equal 1234_u64, header.frame_content_size
    assert_equal 1234_u64, header.window_size
    assert header.single_segment?
    refute header.content_checksum?
    assert_equal 2_u8, header.frame_content_size_flag
    assert_equal 3_u8, header.dictionary_id_flag
  end

  it "recognises skippable frame magic values" do
    assert Zstd::FrameHeader.skippable_magic?(0x184D2A50_u32)
    assert Zstd::FrameHeader.skippable_magic?(0x184D2A5A_u32)
    assert Zstd::FrameHeader.skippable_magic?(0x184D2A5F_u32)
    refute Zstd::FrameHeader.skippable_magic?(0x184D2A4F_u32)
    refute Zstd::FrameHeader.skippable_magic?(0x184D2A60_u32)
    refute Zstd::FrameHeader.skippable_magic?(0xFD2FB528_u32)
  end

  it "rejects skippable magic as a standard frame header" do
    skippable = Bytes[0x50, 0x2a, 0x4d, 0x18, 0x00, 0x00, 0x00, 0x00]
    ex = assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(skippable)
    end
    assert_includes ex.message.to_s, "magic"
  end

  it "rejects invalid magic" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(bytes_of("not a zstd frame"))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(Bytes[0x28, 0xb5, 0x2f, 0x00])
    end
  end

  it "rejects a reserved descriptor bit" do
    frame = zstd_frame_spec_raw(bytes_of("hello"), descriptor: 0x08_u8)
    ex = assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(frame)
    end
    assert_includes ex.message.to_s, "reserved"
  end

  it "rejects truncated headers" do
    hello = zstd_frame_spec_hello
    (0...6).each do |len|
      assert_raises(Zstd::CorruptionError) do
        Zstd::FrameHeader.parse(hello[0, len])
      end
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(Bytes.empty)
    end
  end

  it "rejects near-maximum parse offsets without overflow" do
    hello = zstd_frame_spec_hello
    [Int32::MAX, Int32::MAX - 1, Int32::MAX - 2, Int32::MAX - 3,
     Int32::MAX - 4].each do |offset|
      ex = assert_raises(Zstd::CorruptionError) do
        Zstd::FrameHeader.parse(hello, offset)
      end
      assert_includes ex.message.to_s, "truncated"
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(hello, -1)
    end
    assert_equal 6, Zstd::FrameHeader.parse(hello, 0).header_size
  end

  it "parses FCS exact boundary values and the two-byte bias" do
    # 1-byte FCS field (single-segment): maximum representable value.
    one = Zstd::FrameHeader.parse(
      zstd_frame_spec_fcs_header(0x20_u8, Bytes[0xFF_u8]))
    assert_equal 255_u64, one.frame_content_size
    assert_equal 255_u64, one.window_size
    assert_equal 0_u8, one.frame_content_size_flag

    # 2-byte FCS field stores value - 256 (minimum 256, max 65,791).
    {
      {Bytes[0x00_u8, 0x00_u8], 256_u64},
      {Bytes[0x01_u8, 0x00_u8], 257_u64},
      {Bytes[0xFF_u8, 0xFF_u8], 65_791_u64},
    }.each do |fcs_bytes, expected|
      header = Zstd::FrameHeader.parse(
        zstd_frame_spec_fcs_header(0x60_u8, fcs_bytes))
      assert_equal expected, header.frame_content_size,
        "single-segment 2-byte FCS #{fcs_bytes.inspect}"
      assert_equal expected, header.window_size
      assert_equal 1_u8, header.frame_content_size_flag
    end
    non_single = Zstd::FrameHeader.parse(
      zstd_frame_spec_fcs_header(0x40_u8, Bytes[0x00_u8, 0x00_u8], 0x00_u8))
    assert_equal 256_u64, non_single.frame_content_size
    assert_equal 1024_u64, non_single.window_size
    refute non_single.single_segment?

    # 4-byte FCS field has no +256 bias; 65,592 crosses into it.
    {
      {Bytes[0xFF_u8, 0xFF_u8, 0x00_u8, 0x00_u8], 65_535_u64},
      {Bytes[0x00_u8, 0x00_u8, 0x01_u8, 0x00_u8], 65_536_u64},
      {Bytes[0x00_u8, 0x01_u8, 0x01_u8, 0x00_u8], 65_792_u64},
      {Bytes[0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8], 4_294_967_295_u64},
    }.each do |fcs_bytes, expected|
      header = Zstd::FrameHeader.parse(
        zstd_frame_spec_fcs_header(0xA0_u8, fcs_bytes))
      assert_equal expected, header.frame_content_size,
        "single-segment 4-byte FCS #{fcs_bytes.inspect}"
      assert_equal expected, header.window_size
      assert_equal 2_u8, header.frame_content_size_flag
    end

    # 8-byte FCS field at 2^32 and the UInt64 maximum.
    {
      {Bytes[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x01_u8, 0x00_u8,
        0x00_u8, 0x00_u8], 4_294_967_296_u64},
      {Bytes[0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8,
        0xFF_u8, 0xFF_u8], UInt64::MAX},
    }.each do |fcs_bytes, expected|
      header = Zstd::FrameHeader.parse(
        zstd_frame_spec_fcs_header(0xE0_u8, fcs_bytes))
      assert_equal expected, header.frame_content_size,
        "8-byte FCS #{fcs_bytes.inspect}"
      assert_equal expected, header.window_size
      assert_equal 3_u8, header.frame_content_size_flag
    end
  end

  it "rejects truncated optional header fields" do
    descriptor_only = Bytes[0x28, 0xb5, 0x2f, 0xfd, 0xA3]
    assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(descriptor_only)
    end
    did_only = Bytes[0x28, 0xb5, 0x2f, 0xfd, 0xA3, 0x44, 0x33, 0x22, 0x11, 1, 2, 3]
    assert_raises(Zstd::CorruptionError) do
      Zstd::FrameHeader.parse(did_only)
    end
  end
end
