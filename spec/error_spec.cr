require "./spec_helper"

module ZstdErrorSpecHelpers
  def zstd_error_hello_frame : Bytes
    Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x29, 0x00,
      0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0xa3, 0x6d, 0x9f, 0x88]
  end

  def zstd_error_join(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end

  def zstd_error_raw_frame(payload : Bytes, descriptor : UInt8 = 0x00_u8,
                           window_descriptor : UInt8 = 0x58_u8,
                           block_header : UInt32? = nil) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte(descriptor)
    io.write_byte(window_descriptor)
    header = block_header || ((payload.size.to_u32 << 3) | 1_u32)
    io.write_byte((header & 0xFF).to_u8)
    io.write_byte(((header >> 8) & 0xFF).to_u8)
    io.write_byte(((header >> 16) & 0xFF).to_u8)
    io.write(payload)
    io.to_slice.dup
  end

  def zstd_error_did_frame(did_flag : UInt8, id_bytes : Bytes,
                           payload : Bytes = bytes_of("hi")) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte(did_flag)
    io.write_byte(0x58_u8)
    io.write(id_bytes)
    header = (payload.size.to_u32 << 3) | 1_u32
    io.write_byte((header & 0xFF).to_u8)
    io.write_byte(((header >> 8) & 0xFF).to_u8)
    io.write_byte(((header >> 16) & 0xFF).to_u8)
    io.write(payload)
    io.to_slice.dup
  end

  # Frame header plus raw non-final blocks only (no Last_Block=1), so
  # the returned bytes end exactly on a flushed non-final block
  # boundary. Appending a final raw block makes a complete frame.
  def zstd_error_open_raw_prefix(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58])
    parts.each do |part|
      header = (part.size.to_u32 << 3) | 0_u32
      io.write_byte((header & 0xFF).to_u8)
      io.write_byte(((header >> 8) & 0xFF).to_u8)
      io.write_byte(((header >> 16) & 0xFF).to_u8)
      io.write(part)
    end
    io.to_slice.dup
  end

  def zstd_error_final_raw_block(part : Bytes) : Bytes
    io = IO::Memory.new
    header = (part.size.to_u32 << 3) | 1_u32
    io.write_byte((header & 0xFF).to_u8)
    io.write_byte(((header >> 8) & 0xFF).to_u8)
    io.write_byte(((header >> 16) & 0xFF).to_u8)
    io.write(part)
    io.to_slice.dup
  end
end

class Minitest::Spec
  include ZstdErrorSpecHelpers
end

describe "zstd decoder errors" do
  it "rejects empty input" do
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(Bytes.empty) }
  end

  it "rejects invalid magic bytes" do
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(bytes_of("this is not zstd"))
    end
    assert_raises(Zstd::Error) do
      Zstd.decompress(Bytes[0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
    end
  end

  it "rejects every truncated prefix of a valid small frame" do
    frame = zstd_error_hello_frame
    (0...frame.size).each do |len|
      assert_raises(Zstd::Error) do
        Zstd.decompress(frame[0, len])
      end
    end
  end

  it "rejects a frame header with the reserved descriptor bit set" do
    frame = zstd_error_raw_frame(bytes_of("hello"), descriptor: 0x08_u8)
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
  end

  it "rejects a reserved block type" do
    block_header = (1_u32 << 3) | (3_u32 << 1) | 1_u32
    frame = zstd_error_raw_frame(bytes_of("A"), block_header: block_header)
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
  end

  it "rejects a raw block whose content is truncated" do
    block_header = (10_u32 << 3) | 1_u32
    frame = zstd_error_raw_frame(bytes_of("abc"), block_header: block_header)
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
  end

  it "rejects a frame with header but no block header" do
    frame = Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58]
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
  end

  it "rejects checksum mismatches when verification is enabled" do
    frame = zstd_error_hello_frame

    bad_checksum = frame.dup
    bad_checksum[bad_checksum.size - 1] ^= 0xFF_u8
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(bad_checksum)
    end
    assert_equal bytes_of("hello"),
      Zstd.decompress(bad_checksum, verify_checksum: false)

    bad_content = frame.dup
    bad_content[9] ^= 0x01_u8
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(bad_content)
    end
    assert_equal bytes_of("iello"),
      Zstd.decompress(bad_content, verify_checksum: false)

    decoder = Zstd::Decoder.new(verify_checksum: false)
    assert_equal bytes_of("hello"), decoder.decompress(bad_checksum)
    strict = Zstd::Decoder.new(verify_checksum: true)
    assert_raises(Zstd::CorruptionError) { strict.decompress(bad_checksum) }
  end

  it "enforces max_size" do
    frame = zstd_error_hello_frame
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(frame, max_size: 4)
    end
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(frame, max_size: 0)
    end
    assert_equal bytes_of("hello"), Zstd.decompress(frame, max_size: 5)
    decoder = Zstd::Decoder.new(max_size: 4)
    assert_raises(Zstd::LimitError) { decoder.decompress(frame) }
  end

  it "enforces max_window_size" do
    frame = zstd_error_hello_frame
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(frame, max_window_size: 1024_u64)
    end
    assert_equal bytes_of("hello"),
      Zstd.decompress(frame, max_window_size: 2_u64 * 1024_u64 * 1024_u64)

    small_window = zstd_error_raw_frame(bytes_of("hello"), window_descriptor: 0x00_u8)
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(small_window, max_window_size: 1023_u64)
    end
    assert_equal bytes_of("hello"),
      Zstd.decompress(small_window, max_window_size: 1024_u64)

    decoder = Zstd::Decoder.new(max_window_size: 1024_u64)
    assert_raises(Zstd::LimitError) { decoder.decompress(frame) }
  end

  it "rejects frames declaring a nonzero dictionary id" do
    assert_raises(Zstd::UnsupportedError) do
      Zstd.decompress(zstd_error_did_frame(1_u8, Bytes[0x07]))
    end
    assert_raises(Zstd::UnsupportedError) do
      Zstd.decompress(zstd_error_did_frame(2_u8, Bytes[0x07, 0x01]))
    end
    assert_raises(Zstd::UnsupportedError) do
      Zstd.decompress(zstd_error_did_frame(3_u8, Bytes[0x01, 0x00, 0x00, 0x00]))
    end
  end

  it "rejects trailing garbage after a valid frame" do
    frame = zstd_error_hello_frame
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(zstd_error_join([frame, bytes_of("garbage")]))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(zstd_error_join([frame, Bytes[0x00]]))
    end
    raw_frame = zstd_error_raw_frame(bytes_of("hello"))
    assert_equal bytes_of("hello"), Zstd.decompress(raw_frame)
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(zstd_error_join([raw_frame, Bytes[0x01]]))
    end
  end

  it "rejects a flushed open frame cut exactly at a non-final block boundary" do
    first = bytes_of("first block data")
    second = bytes_of("second block data")
    tail = bytes_of("tail")
    open = zstd_error_open_raw_prefix([first, second])
    # Sanity: appending a final block completes the same fixture.
    full = zstd_error_join([open, zstd_error_final_raw_block(tail)])
    assert_equal zstd_error_join([first, second, tail]), Zstd.decompress(full)

    ex = assert_raises(Zstd::CorruptionError) { Zstd.decompress(open) }
    assert_includes ex.message.to_s, "truncated"
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(open)
    end
    io = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress_to_io(open, io)
    end
    assert_equal Bytes.empty, io.to_slice.dup,
      "open frame writes nothing to IO"
  end

  it "pins the default 128 MiB max window size and enforces it on the default path" do
    assert_equal 128_u64 * 1024_u64 * 1024_u64, Zstd::DEFAULT_MAX_WINDOW_SIZE
    assert_equal Zstd::DEFAULT_MAX_WINDOW_SIZE, Zstd::Decoder.new.max_window_size

    # Non-single-segment frame header declaring a 256 MiB window
    # (descriptor 0x90: exponent 18 -> 2^28), no FCS, no blocks.
    oversized = Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x90]
    assert_raises(Zstd::LimitError) { Zstd.decompress(oversized) }
    assert_raises(Zstd::LimitError) { Zstd::Decoder.new.decompress(oversized) }
    io = IO::Memory.new
    assert_raises(Zstd::LimitError) do
      Zstd.decompress_to_io(oversized, io)
    end
    assert_equal Bytes.empty, io.to_slice.dup

    # With an explicit larger limit the same header is accepted and
    # fails later on the missing block header (CorruptionError). This
    # also keeps the fixture header-only (no huge allocation).
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(oversized,
        max_window_size: 256_u64 * 1024_u64 * 1024_u64)
    end

    # Exactly 128 MiB window (descriptor 0x88: exponent 17 -> 2^27)
    # passes the default window check and fails on truncation instead.
    at_limit = Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x88]
    ex = assert_raises(Zstd::CorruptionError) { Zstd.decompress(at_limit) }
    assert_includes ex.message.to_s, "truncated"
  end

  it "rejects invalid frame_info input" do
    assert_raises(Zstd::CorruptionError) do
      Zstd.frame_info(Bytes.empty)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd.frame_info(bytes_of("nope"))
    end
  end
end
