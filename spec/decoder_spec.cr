require "./spec_helper"

module ZstdDecoderSpecHelpers
  def zstd_decoder_hello_frame : Bytes
    Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x29, 0x00,
      0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0xa3, 0x6d, 0x9f, 0x88]
  end

  def zstd_decoder_empty_cli_frame : Bytes
    Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x00, 0x01, 0x00,
      0x00, 0x99, 0xe9, 0xd8, 0x51]
  end

  def zstd_decoder_join(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end

  def zstd_decoder_block_frame(block_type : UInt8, content : Bytes,
                               declared_size : Int32? = nil,
                               last : Bool = true,
                               descriptor : UInt8 = 0x00_u8,
                               window_descriptor : UInt8 = 0x58_u8) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte(descriptor)
    io.write_byte(window_descriptor)
    size = declared_size || content.size
    header = (size.to_u32 << 3) | (block_type.to_u32 << 1) | (last ? 1_u32 : 0_u32)
    io.write_byte((header & 0xFF).to_u8)
    io.write_byte(((header >> 8) & 0xFF).to_u8)
    io.write_byte(((header >> 16) & 0xFF).to_u8)
    io.write(content)
    io.to_slice.dup
  end

  def zstd_decoder_raw(payload : Bytes, window_descriptor : UInt8 = 0x58_u8) : Bytes
    zstd_decoder_block_frame(0_u8, payload, window_descriptor: window_descriptor)
  end

  def zstd_decoder_rle(byte : UInt8, count : Int32) : Bytes
    zstd_decoder_block_frame(1_u8, Bytes[byte], declared_size: count)
  end

  def zstd_decoder_raw_single(payload : Bytes, declared_fcs : Int32 = payload.size) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x20])
    io.write_byte(declared_fcs.to_u8)
    header = (payload.size.to_u32 << 3) | 1_u32
    io.write_byte((header & 0xFF).to_u8)
    io.write_byte(((header >> 8) & 0xFF).to_u8)
    io.write_byte(((header >> 16) & 0xFF).to_u8)
    io.write(payload)
    io.to_slice.dup
  end

  def zstd_decoder_multi_raw(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58])
    parts.each_with_index do |part, index|
      last = index == parts.size - 1
      header = (part.size.to_u32 << 3) | (last ? 1_u32 : 0_u32)
      io.write_byte((header & 0xFF).to_u8)
      io.write_byte(((header >> 8) & 0xFF).to_u8)
      io.write_byte(((header >> 16) & 0xFF).to_u8)
      io.write(part)
    end
    io.to_slice.dup
  end

  def zstd_decoder_skippable(payload : Bytes, variant : UInt8 = 0_u8) : Bytes
    io = IO::Memory.new
    magic = 0x184D2A50_u32 | variant.to_u32
    io.write_bytes(magic, IO::ByteFormat::LittleEndian)
    io.write_bytes(payload.size.to_u32, IO::ByteFormat::LittleEndian)
    io.write(payload)
    io.to_slice.dup
  end

  def zstd_decoder_did(did_flag : UInt8, id_bytes : Bytes, payload : Bytes) : Bytes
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

  def zstd_decoder_cli_inputs : Array(NamedTuple(name: String, data: Bytes))
    inputs = [] of NamedTuple(name: String, data: Bytes)
    inputs << {name: "empty", data: Bytes.empty}
    inputs << {name: "hello", data: bytes_of("hello")}
    inputs << {name: "repetitive", data: ("abc123" * 600).to_slice.dup}
    inputs << {name: "text", data: ("The quick brown fox jumps over the lazy dog. " * 1200).to_slice.dup}
    inputs << {name: "binary", data: Bytes.new(256) { |i| (i % 256).to_u8 }}
    inputs
  end
end

class Minitest::Spec
  include ZstdDecoderSpecHelpers
end

describe Zstd::Decoder do
  it "decodes handcrafted raw frames" do
    frame = zstd_decoder_raw(bytes_of("hello"))
    assert_equal bytes_of("hello"), Zstd::Decoder.new.decompress(frame)
    assert_equal bytes_of("hello"), Zstd.decompress(frame)
    empty = zstd_decoder_raw(Bytes.empty)
    assert_equal Bytes.empty, Zstd::Decoder.new.decompress(empty)
    single = zstd_decoder_raw_single(bytes_of("abc"))
    assert_equal bytes_of("abc"), Zstd::Decoder.new.decompress(single)
    multi = zstd_decoder_multi_raw([bytes_of("abc"), bytes_of("def"), Bytes.empty])
    assert_equal bytes_of("abcdef"), Zstd::Decoder.new.decompress(multi)
  end

  it "decodes handcrafted RLE frames" do
    frame = zstd_decoder_rle('A'.ord.to_u8, 200)
    expected = ("A" * 200).to_slice.dup
    assert_equal expected, Zstd::Decoder.new.decompress(frame)
    zero = zstd_decoder_rle('Z'.ord.to_u8, 0)
    assert_equal Bytes.empty, Zstd::Decoder.new.decompress(zero)
  end

  it "decodes the known hello frame with checksum" do
    frame = zstd_decoder_hello_frame
    assert_equal bytes_of("hello"), Zstd::Decoder.new.decompress(frame)
    assert_equal bytes_of("hello"), Zstd.decompress(frame)
    assert_equal Bytes.empty, Zstd::Decoder.new.decompress(zstd_decoder_empty_cli_frame)
  end

  it "rejects empty input" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(Bytes.empty)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress_to_io(Bytes.empty, IO::Memory.new)
    end
  end

  it "decodes handcrafted compressed blocks without sequences" do
    raw_literals = Bytes[0x18, 0x61, 0x62, 0x63, 0x00]
    assert_equal bytes_of("abc"),
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, raw_literals))
    rle_literals = Bytes[0x51, 'Z'.ord.to_u8, 0x00]
    assert_equal ("Z" * 10).to_slice.dup,
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, rle_literals))
    long_literals = bytes_of("abcdefghijklmnopqrstuvwxyz0123456789ABCD")
    content = IO::Memory.new
    content.write(Bytes[0x84, 0x02])
    content.write(long_literals)
    content.write(Bytes[0x00])
    assert_equal long_literals,
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, content.to_slice.dup))
  end

  it "decodes zero-bit sequence transitions from RLE tables" do
    # Raw literals "aa", then 2 sequences using RLE LL/OF/ML tables
    # (modes 0x54, symbols LL=1 OF=0 ML=0) and a sentinel-only
    # bitstream (0x01): every state transition reads 0 bits.
    payload = Bytes[0x10, 'a'.ord.to_u8, 'a'.ord.to_u8,
      0x02, 0x54, 0x01, 0x00, 0x00, 0x01]
    expected = ("a" * 8).to_slice.dup
    assert_equal expected,
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, payload))
  end

  it "decodes CLI-generated frames for common inputs and levels" do
    skip "zstd CLI not installed" unless zstd_cli
    zstd_decoder_cli_inputs.each do |input|
      data = input[:data]
      args_list = [[] of String, ["--no-check"], ["-1"], ["-3"], ["-9"], ["-19"],
                   ["--content-size", "--stream-size=#{data.size}"],
                   ["--no-check", "--content-size", "--stream-size=#{data.size}"]]
      args_list.each do |args|
        frame = zstd_cli_compress(data, args)
        assert_equal data, Zstd::Decoder.new.decompress(frame),
          "input=#{input[:name]} args=#{args.inspect}"
        if args.includes?("--content-size")
          assert_equal data.size.to_u64, Zstd.frame_info(frame).frame_content_size,
            "input=#{input[:name]} args=#{args.inspect} FCS"
        end
      end
    end
  end

  it "decodes CLI frames across sizes and block boundaries" do
    skip "zstd CLI not installed" unless zstd_cli
    [0, 1, 2, 31, 100, 1024, 4096, 131_071, 131_072, 131_073, 200_000, 300_000].each do |size|
      data = if size >= 4096
               Bytes.new(size) { |i| ((i // 13) % 251).to_u8 }
             else
               Bytes.new(size) { |i| ((i * 37 + 11) % 256).to_u8 }
             end
      [["-3"], ["-3", "--content-size", "--stream-size=#{size}"], ["--no-check"]].each do |args|
        frame = zstd_cli_compress(data, args)
        assert_equal data, Zstd::Decoder.new.decompress(frame),
          "size=#{size} args=#{args.inspect}"
        if args.includes?("--content-size")
          assert_equal size.to_u64, Zstd.frame_info(frame).frame_content_size,
            "size=#{size} args=#{args.inspect} FCS"
        end
      end
    end
    random = random_bytes(70_000, 88_u64)
    frame = zstd_cli_compress(random, ["-3", "--content-size", "--stream-size=#{random.size}"])
    assert_equal random, Zstd::Decoder.new.decompress(frame)
    assert_equal random.size.to_u64, Zstd.frame_info(frame).frame_content_size,
      "random content size"
  end

  it "decodes CLI frames without checksums" do
    skip "zstd CLI not installed" unless zstd_cli
    data = bytes_of("no checksum content " * 500)
    frame = zstd_cli_compress(data, ["--no-check"])
    refute Zstd.frame_info(frame).content_checksum?
    assert_equal data, Zstd::Decoder.new.decompress(frame)
    assert_equal data, Zstd::Decoder.new(verify_checksum: true).decompress(frame)
  end

  it "decodes concatenated raw and RLE frames" do
    a = zstd_decoder_raw(bytes_of("first"))
    b = zstd_decoder_rle('B'.ord.to_u8, 15)
    c = zstd_decoder_raw_single(bytes_of("third"))
    expected = zstd_decoder_join([bytes_of("first"), ("B" * 15).to_slice.dup, bytes_of("third")])
    assert_equal expected, Zstd::Decoder.new.decompress(zstd_decoder_join([a, b, c]))
  end

  it "decodes concatenated CLI frames with skippable frames" do
    skip "zstd CLI not installed" unless zstd_cli
    a = bytes_of("alpha frame " * 100)
    b = bytes_of("beta frame " * 150)
    frame_a = zstd_cli_compress(a, ["-3"])
    frame_b = zstd_cli_compress(b, ["--no-check"])
    skip_one = zstd_decoder_skippable(bytes_of("metadata"))
    skip_empty = zstd_decoder_skippable(Bytes.empty, 15_u8)
    expected = zstd_decoder_join([a, b])
    assert_equal expected,
      Zstd::Decoder.new.decompress(zstd_decoder_join([frame_a, skip_one, frame_b]))
    assert_equal expected,
      Zstd::Decoder.new.decompress(
        zstd_decoder_join([skip_one, frame_a, frame_b, skip_empty]))
  end

  it "skips skippable frames and rejects truncated skippable data" do
    raw = zstd_decoder_raw(bytes_of("data"))
    skip = zstd_decoder_skippable(bytes_of("meta"), 7_u8)
    assert_equal bytes_of("data"),
      Zstd::Decoder.new.decompress(zstd_decoder_join([skip, raw, skip]))
    only_skip = zstd_decoder_skippable(bytes_of("only"))
    assert_equal Bytes.empty, Zstd::Decoder.new.decompress(only_skip)
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(skip[0, 7])
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(skip[0, skip.size - 1])
    end
    bad_skip = skip.dup
    bad_skip[4] = 0xFF_u8
    bad_skip[5] = 0xFF_u8
    bad_skip[6] = 0xFF_u8
    bad_skip[7] = 0xFF_u8
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(bad_skip)
    end
  end

  it "writes decoded frames to an IO and returns the total size" do
    decoder = Zstd::Decoder.new
    io = IO::Memory.new
    written = decoder.decompress_to_io(zstd_decoder_hello_frame, io)
    assert_equal 5_u64, written
    assert_equal bytes_of("hello"), io.to_slice.dup
    combined = zstd_decoder_join([
      zstd_decoder_raw(bytes_of("abc")),
      zstd_decoder_skippable(bytes_of("x")),
      zstd_decoder_rle('z'.ord.to_u8, 4),
    ])
    io2 = IO::Memory.new
    written2 = decoder.decompress_to_io(combined, io2)
    assert_equal 7_u64, written2
    assert_equal bytes_of("abczzzz"), io2.to_slice.dup
    io3 = IO::Memory.new
    written3 = Zstd.decompress_to_io(zstd_decoder_raw(bytes_of("hi")), io3)
    assert_equal 2_u64, written3
    assert_equal bytes_of("hi"), io3.to_slice.dup
  end

  it "verifies checksums and can skip verification" do
    frame = zstd_decoder_hello_frame
    bad = frame.dup
    bad[bad.size - 1] ^= 0xFF_u8
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(bad)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(bad)
    end
    assert_equal bytes_of("hello"), Zstd::Decoder.new(verify_checksum: false).decompress(bad)
    assert_equal bytes_of("hello"), Zstd.decompress(bad, verify_checksum: false)
    changed = frame.dup
    changed[9] ^= 0x01_u8
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(changed)
    end
    assert_equal bytes_of("iello"), Zstd::Decoder.new(verify_checksum: false).decompress(changed)
    next_frame = zstd_decoder_raw(bytes_of("next"))
    assert_equal bytes_of("hellonext"),
      Zstd::Decoder.new(verify_checksum: false).decompress(
        zstd_decoder_join([bad, next_frame]))
  end

  it "enforces max_size across frames" do
    frame = zstd_decoder_hello_frame
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: 4).decompress(frame)
    end
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: 0).decompress(frame)
    end
    assert_equal bytes_of("hello"), Zstd::Decoder.new(max_size: 5).decompress(frame)
    assert_equal bytes_of("hello"), Zstd.decompress(frame, max_size: 5)
    joined = zstd_decoder_join([zstd_decoder_raw(bytes_of("abc")), zstd_decoder_raw(bytes_of("def"))])
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: 5).decompress(joined)
    end
    assert_equal bytes_of("abcdef"), Zstd::Decoder.new(max_size: 6).decompress(joined)
    empty = zstd_decoder_raw_single(Bytes.empty)
    assert_equal Bytes.empty, Zstd::Decoder.new(max_size: 0).decompress(empty)
    fcs_declared = zstd_decoder_raw_single(bytes_of("hello"), declared_fcs: 5)
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: 4).decompress(fcs_declared)
    end
    io = IO::Memory.new
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: 5).decompress_to_io(joined, io)
    end
  end

  it "rejects negative max_size uniformly for empty frames and entry points" do
    skippable = zstd_decoder_skippable(Bytes.empty, 15_u8)
    standard = zstd_decoder_raw_single(Bytes.empty)
    assert_raises(Zstd::LimitError) { Zstd::Decoder.new(max_size: -1) }
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: -1).decompress(skippable)
    end
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: -1).decompress(standard)
    end
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(skippable, max_size: -1)
    end
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(standard, max_size: -1)
    end
    io = IO::Memory.new
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: -1).decompress_to_io(skippable, io)
    end
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: -1).decompress_to_io(standard, io)
    end
    assert_raises(Zstd::LimitError) do
      Zstd.decompress_to_io(skippable, io, max_size: -1)
    end
  end

  it "enforces max_window_size" do
    hello = zstd_decoder_hello_frame
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_window_size: 1024_u64).decompress(hello)
    end
    assert_equal bytes_of("hello"),
      Zstd::Decoder.new(max_window_size: 2_u64 * 1024_u64 * 1024_u64).decompress(hello)
    small = zstd_decoder_raw(bytes_of("hello"), window_descriptor: 0x00_u8)
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_window_size: 1023_u64).decompress(small)
    end
    assert_equal bytes_of("hello"),
      Zstd::Decoder.new(max_window_size: 1024_u64).decompress(small)
    single = zstd_decoder_raw_single(bytes_of("hello"))
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_window_size: 4_u64).decompress(single)
    end
    assert_equal bytes_of("hello"),
      Zstd::Decoder.new(max_window_size: 5_u64).decompress(single)
    empty = zstd_decoder_raw_single(Bytes.empty)
    assert_equal Bytes.empty, Zstd::Decoder.new(max_window_size: 0_u64).decompress(empty)
  end

  it "rejects nonzero dictionary ids and allows zero dictionary ids" do
    payload = bytes_of("dict payload")
    assert_raises(Zstd::UnsupportedError) do
      Zstd::Decoder.new.decompress(zstd_decoder_did(1_u8, Bytes[0x07], payload))
    end
    assert_raises(Zstd::UnsupportedError) do
      Zstd::Decoder.new.decompress(zstd_decoder_did(2_u8, Bytes[0x07, 0x01], payload))
    end
    assert_raises(Zstd::UnsupportedError) do
      Zstd::Decoder.new.decompress(
        zstd_decoder_did(3_u8, Bytes[0x01, 0x00, 0x00, 0x00], payload))
    end
    assert_equal payload,
      Zstd::Decoder.new.decompress(zstd_decoder_did(1_u8, Bytes[0x00], payload))
    assert_equal payload,
      Zstd::Decoder.new.decompress(zstd_decoder_did(2_u8, Bytes[0x00, 0x00], payload))
    assert_equal payload,
      Zstd::Decoder.new.decompress(
        zstd_decoder_did(3_u8, Bytes[0x00, 0x00, 0x00, 0x00], payload))
  end

  it "rejects truncated frames" do
    hello = zstd_decoder_hello_frame
    (0...hello.size).each do |len|
      assert_raises(Zstd::CorruptionError) do
        Zstd::Decoder.new.decompress(hello[0, len])
      end
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(0_u8, bytes_of("abc"), declared_size: 10))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(Bytes[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58])
    end
  end

  it "rejects corrupted frames" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(bytes_of("junk"))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(
        zstd_decoder_join([zstd_decoder_raw(bytes_of("ok")), bytes_of("junk")]))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(3_u8, Bytes[0x41]))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(
        zstd_decoder_block_frame(0_u8, bytes_of("x"), descriptor: 0x08_u8))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_raw_single(bytes_of("abcdef"), declared_fcs: 5))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_raw_single(bytes_of("abc"), declared_fcs: 5))
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_raw_single(bytes_of("abcdef"), declared_fcs: 3))
    end
    bad_modes = Bytes[0x00, 0x01, 0x01]
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, bad_modes))
    end
    trailing_seq = Bytes[0x00, 0x00, 0x00]
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, trailing_seq))
    end
    treeless = Bytes[0x03, 0x40, 0x00, 0x01, 0x00]
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, treeless))
    end
    empty_block = Bytes.empty
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(zstd_decoder_block_frame(2_u8, empty_block))
    end
  end
end
