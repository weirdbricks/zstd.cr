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

  # Raw content-size field bytes for FCS flag 0..3; flag 1 applies the
  # specification's -256 bias, flags 2 and 3 are plain little-endian.
  def zstd_decoder_fcs_bytes(value : UInt64, flag : UInt8) : Bytes
    io = IO::Memory.new
    case flag
    when 0_u8
      io.write_byte((value & 0xFF_u64).to_u8)
    when 1_u8
      stored = (value - 256_u64).to_u16
      io.write_byte((stored & 0xFF_u16).to_u8)
      io.write_byte(((stored >> 8) & 0xFF_u16).to_u8)
    when 2_u8
      v = value.to_u32
      4.times { |i| io.write_byte(((v >> (8 * i)) & 0xFF_u32).to_u8) }
    else
      8.times { |i| io.write_byte(((value >> (8 * i)) & 0xFF_u64).to_u8) }
    end
    io.to_slice.dup
  end

  # Single-segment frame with one RLE block of `size` bytes and an
  # explicit FCS field width/flag. Used for known-answer FCS boundaries.
  def zstd_decoder_single_rle_fcs_frame(byte : UInt8, size : Int32,
                                        fcs_flag : UInt8,
                                        declared_fcs : UInt64? = nil) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte((0x20_u8 | (fcs_flag << 6)).to_u8)
    fcs = declared_fcs || size.to_u64
    io.write(zstd_decoder_fcs_bytes(fcs, fcs_flag))
    header = (size.to_u32 << 3) | (1_u32 << 1) | 1_u32
    3.times { |i| io.write_byte(((header >> (8 * i)) & 0xFF_u32).to_u8) }
    io.write_byte(byte)
    io.to_slice.dup
  end

  # Non-single-segment frame header with 1 KiB window and an explicit
  # FCS field, with no blocks; used to probe oversized FCS validation.
  def zstd_decoder_fcs_only_frame(fcs_flag : UInt8, value : UInt64) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x28, 0xb5, 0x2f, 0xfd])
    io.write_byte((fcs_flag << 6).to_u8)
    io.write_byte(0x00_u8)
    io.write(zstd_decoder_fcs_bytes(value, fcs_flag))
    io.to_slice.dup
  end

  # Raw/RLE literal section header matching RFC 8878 (size_format
  # 0/2 for <=31 bytes, 1 for <=4095, 3 for the 20-bit field).
  def zstd_decoder_raw_rle_literal_header(block_type : UInt8,
                                          regen : Int32) : Bytes
    io = IO::Memory.new
    if regen <= 31
      io.write_byte((block_type.to_u32 | (regen.to_u32 << 3)).to_u8)
    elsif regen <= 4095
      b0 = block_type.to_u32 | (1_u32 << 2) |
           ((regen & 0x0F).to_u32 << 4)
      b1 = ((regen >> 4) & 0xFF).to_u32
      io.write_byte(b0.to_u8)
      io.write_byte(b1.to_u8)
    else
      b0 = block_type.to_u32 | (3_u32 << 2) |
           ((regen & 0x0F).to_u32 << 4)
      b1 = ((regen >> 4) & 0xFF).to_u32
      b2 = ((regen >> 12) & 0xFF).to_u32
      io.write_byte(b0.to_u8)
      io.write_byte(b1.to_u8)
      io.write_byte(b2.to_u8)
    end
    io.to_slice.dup
  end

  # Builds a compressed literals section for `data` using the requested
  # Huffman size_format (0 single-stream; 1/2/3 four-stream) and a fresh
  # tree built from the data itself. Four-stream segments follow the
  # decoder's `(regen + 3) // 4` split, including zero-length final
  # segments for regen 6 and 9 (which encode as marker-only 0x01).
  def zstd_decoder_huffman_literals_section(data : Bytes,
                                            size_format : UInt8,
                                            lit_type : UInt8 = 2_u8) : Bytes
    enc = Zstd::Huffman::EncodeTable.build(data) ||
          raise "cannot build Huffman table for test data"
    tree = enc.tree_description
    regen = data.size
    stream_body = IO::Memory.new
    if size_format == 0_u8
      stream_body.write(enc.encode_stream(data))
    else
      segment = (regen + 3) // 4
      last = regen - 3 * segment
      streams = [
        enc.encode_stream(data[0, segment]),
        enc.encode_stream(data[segment, segment]),
        enc.encode_stream(data[2 * segment, segment]),
        enc.encode_stream(data[3 * segment, last]),
      ]
      3.times do |i|
        len = streams[i].size.to_u32
        stream_body.write_byte((len & 0xFF_u32).to_u8)
        stream_body.write_byte(((len >> 8) & 0xFF_u32).to_u8)
      end
      streams.each { |stream| stream_body.write(stream) }
    end
    comp = tree.size + stream_body.size
    io = IO::Memory.new
    case size_format
    when 0_u8, 1_u8
      value = lit_type.to_u32 | (size_format.to_u32 << 2) |
              ((regen.to_u32 & 0x3FF_u32) << 4) |
              ((comp.to_u32 & 0x3FF_u32) << 14)
      io.write_byte((value & 0xFF_u32).to_u8)
      io.write_byte(((value >> 8) & 0xFF_u32).to_u8)
      io.write_byte(((value >> 16) & 0xFF_u32).to_u8)
    when 2_u8
      value = lit_type.to_u32 | (2_u32 << 2) |
              ((regen.to_u32 & 0x3FFF_u32) << 4) |
              ((comp.to_u32 & 0x3FFF_u32) << 18)
      io.write_byte((value & 0xFF_u32).to_u8)
      io.write_byte(((value >> 8) & 0xFF_u32).to_u8)
      io.write_byte(((value >> 16) & 0xFF_u32).to_u8)
      io.write_byte(((value >> 24) & 0xFF_u32).to_u8)
    else
      value = lit_type.to_u64 | (3_u64 << 2) |
              ((regen.to_u64 & 0x3FFFF_u64) << 4) |
              ((comp.to_u64 & 0x3FFFF_u64) << 22)
      4.times do |i|
        io.write_byte(((value >> (8 * i)) & 0xFF_u64).to_u8)
      end
      io.write_byte(((value >> 32) & 0xFF_u64).to_u8)
    end
    io.write(tree)
    io.write(stream_body.to_slice)
    io.to_slice.dup
  end

  def zstd_decoder_streaming_feed(decoder : Zstd::StreamingDecoder,
                                  input : Bytes, collected : IO,
                                  input_chunk : Int32,
                                  output_size : Int32) : Nil
    offset = 0
    while offset < input.size
      end_pos = Math.min(offset + input_chunk, input.size)
      chunk = input[offset, end_pos - offset]
      consumed = 0
      while consumed < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(chunk[consumed, chunk.size - consumed], buffer)
        if result.output_produced > 0
          collected.write(buffer[0, result.output_produced])
        end
        consumed += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder made no progress"
        end
      end
      offset = end_pos
    end
  end

  def zstd_decoder_streaming_finish(decoder : Zstd::StreamingDecoder,
                                    collected : IO,
                                    output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = if decoder.pending_output_size > 0
                 decoder.next_output(buffer)
               else
                 decoder.finish(buffer)
               end
      if result.output_produced > 0
        collected.write(buffer[0, result.output_produced])
      end
      break if decoder.finished?
      if result.output_produced == 0 && decoder.pending_output_size == 0
        flunk "streaming decoder did not finish"
      end
    end
  end

  def zstd_decoder_streaming_decode(frame : Bytes, input_chunk : Int32 = 3,
                                    output_size : Int32 = 2) : Bytes
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    zstd_decoder_streaming_feed(decoder, frame, collected, input_chunk,
      output_size)
    zstd_decoder_streaming_finish(decoder, collected, output_size)
    collected.to_slice.dup
  end

  def zstd_decoder_decode_both(frame : Bytes, expected : Bytes,
                               input_chunk : Int32 = 3,
                               output_size : Int32 = 2) : Nil
    assert_equal expected, Zstd::Decoder.new.decompress(frame)
    assert_equal expected, Zstd.decompress(frame)
    io = IO::Memory.new
    assert_equal expected.size.to_u64, Zstd.decompress_to_io(frame, io)
    assert_equal expected, io.to_slice
    assert_equal expected,
      zstd_decoder_streaming_decode(frame, input_chunk, output_size)
    nil
  end

  def zstd_decoder_compressed_literals_frame(section : Bytes) : Bytes
    io = IO::Memory.new
    io.write(section)
    io.write_byte(0x00_u8) # empty sequences section
    zstd_decoder_block_frame(2_u8, io.to_slice.dup)
  end

  def zstd_decoder_raw_rle_literals_frame(block_type : UInt8,
                                          regen : Int32) : Bytes
    header = zstd_decoder_raw_rle_literal_header(block_type, regen)
    io = IO::Memory.new
    io.write(header)
    if block_type == 0_u8
      Bytes.new(regen) { |i| ((i * 37 + 11) & 0xFF).to_u8 }.each do |byte|
        io.write_byte(byte)
      end
    else
      io.write_byte(0x52_u8)
    end
    io.write_byte(0x00_u8) # empty sequences section
    zstd_decoder_block_frame(2_u8, io.to_slice.dup)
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

  it "decodes known-answer frames at FCS field boundaries" do
    cases = [
      {255, 0xFF_u8, 0_u8},
      {256, 'a'.ord.to_u8, 1_u8},
      {65_791, 'b'.ord.to_u8, 1_u8},
      {65_792, 'c'.ord.to_u8, 2_u8},
    ]
    cases.each do |size, byte, fcs_flag|
      frame = zstd_decoder_single_rle_fcs_frame(byte, size, fcs_flag)
      expected = Bytes.new(size) { byte }
      info = Zstd.frame_info(frame)
      assert_equal size.to_u64, info.frame_content_size,
        "size=#{size} FCS"
      assert_equal size.to_u64, info.window_size, "size=#{size} window"
      assert_equal expected, Zstd::Decoder.new.decompress(frame),
        "one-shot size=#{size}"
      assert_equal expected,
        zstd_decoder_streaming_decode(frame, 7, size <= 300 ? 1 : 4093),
        "streaming size=#{size}"
    end
  end

  it "parses 2^32 FCS boundaries and rejects oversized frame content sizes" do
    [
      {0xFFFF_FFFF_u64, 2_u8},
      {0x1_0000_0000_u64, 3_u8},
    ].each do |value, fcs_flag|
      frame = zstd_decoder_fcs_only_frame(fcs_flag, value)
      header = Zstd.frame_info(frame)
      assert_equal value, header.frame_content_size,
        "wire FCS value=#{value}"
      ex = assert_raises(Zstd::LimitError) do
        Zstd::Decoder.new.decompress(frame)
      end
      assert_includes ex.message.to_s, "frame content size",
        "value=#{value}"
    end
  end

  it "decodes raw and RLE literals at size-format boundaries" do
    expected_formats = {
        30 => 0_u8,
        31 => 2_u8,
        32 => 1_u8,
      4094 => 1_u8,
      4095 => 1_u8,
      4096 => 3_u8,
    }
    [0_u8, 1_u8].each do |block_type|
      expected_formats.each do |regen, expected_format|
        frame = zstd_decoder_raw_rle_literals_frame(block_type, regen)
        # The literals header starts at block payload offset 0.
        block_start = Zstd.frame_info(frame).header_size + 3
        header_byte = frame[block_start]
        actual_format = (header_byte >> 2) & 3_u8
        assert_equal expected_format, actual_format,
          "block_type=#{block_type} regen=#{regen}"
        expected = if block_type == 0_u8
                     Bytes.new(regen) { |i| ((i * 37 + 11) & 0xFF).to_u8 }
                   else
                     Bytes.new(regen, 0x52_u8)
                   end
        input_chunk = regen <= 64 ? 1 : 7
        output_size = regen <= 64 ? 1 : 17
        zstd_decoder_decode_both(frame, expected, input_chunk, output_size)
      end
    end
  end

  it "handles raw and RLE literals at the 128 KiB block limit" do
    max = Zstd::MAX_BLOCK_SIZE
    # RLE literals can regenerate a full block from a few header bytes.
    rle_frame = zstd_decoder_raw_rle_literals_frame(1_u8, max)
    rle_expected = Bytes.new(max, 0x52_u8)
    assert_equal rle_expected, Zstd::Decoder.new.decompress(rle_frame)
    assert_equal rle_expected,
      zstd_decoder_streaming_decode(rle_frame, 4093, 8191)

    # Raw literals fit exactly when header(3) + literals + seq(1) == max.
    raw_regen = max - 4
    raw_frame = zstd_decoder_raw_rle_literals_frame(0_u8, raw_regen)
    raw_expected = Bytes.new(raw_regen) { |i| ((i * 37 + 11) & 0xFF).to_u8 }
    assert_equal raw_expected, Zstd::Decoder.new.decompress(raw_frame)
    assert_equal raw_expected,
      zstd_decoder_streaming_decode(raw_frame, 1009, 8191)

    # One past the block limit is rejected (payload too large).
    over_raw = zstd_decoder_raw_rle_literals_frame(0_u8, raw_regen + 1)
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(over_raw)
    end
    # RLE literals keep a tiny payload but exceed the block maximum in
    # their regenerated size.
    over_rle = zstd_decoder_raw_rle_literals_frame(1_u8, max + 1)
    ex = assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(over_rle)
    end
    assert_includes ex.message.to_s, "literals size exceeds block maximum"
  end

  it "decodes compressed literal size formats 2 and 3 at boundaries" do
    [
      {2_u8, 31},
      {2_u8, 32},
      {2_u8, 4095},
      {2_u8, 4096},
      {2_u8, 16_383},
      {3_u8, 31},
      {3_u8, 32},
      {3_u8, 4095},
      {3_u8, 4096},
      {3_u8, 16_384},
    ].each do |size_format, regen|
      data = Bytes.new(regen) { |i| (0x61 + (i % 4)).to_u8 }
      section = zstd_decoder_huffman_literals_section(data, size_format)
      assert_equal size_format, (section[0] >> 2) & 3_u8,
        "header format regen=#{regen} format=#{size_format}"
      frame = zstd_decoder_compressed_literals_frame(section)
      tiny = regen <= 64
      zstd_decoder_decode_both(frame, data,
        tiny ? 1 : 13, tiny ? 1 : 127)
    end
  end

  it "handles compressed literals at the block limit and rejects beyond it" do
    max = Zstd::MAX_BLOCK_SIZE
    data = Bytes.new(max) { |i| (0x61 + (i % 4)).to_u8 }
    section = zstd_decoder_huffman_literals_section(data, 3_u8)
    frame = zstd_decoder_compressed_literals_frame(section)
    assert_equal data, Zstd::Decoder.new.decompress(frame)
    assert_equal data, zstd_decoder_streaming_decode(frame, 4099, 8191)

    over_data = Bytes.new(max + 1) { |i| (0x61 + (i % 4)).to_u8 }
    over_section = zstd_decoder_huffman_literals_section(over_data, 3_u8)
    over_frame = zstd_decoder_compressed_literals_frame(over_section)
    ex = assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress(over_frame)
    end
    assert_includes ex.message.to_s, "literals size exceeds block maximum"
  end

  it "decodes tiny four-stream Huffman literals including marker-only final streams" do
    (6..10).each do |regen|
      data = Bytes.new(regen) { |i| (0x61 + (i % 4)).to_u8 }
      segment = (regen + 3) // 4
      last = regen - 3 * segment
      enc = Zstd::Huffman::EncodeTable.build(data) ||
            flunk("cannot build Huffman table for regen #{regen}")
      if last == 0
        assert_equal Bytes[0x01_u8], enc.encode_stream(Bytes.empty),
          "regen=#{regen} final stream must be marker-only"
      end
      section = zstd_decoder_huffman_literals_section(data, 1_u8)
      assert_equal 1_u8, (section[0] >> 2) & 3_u8,
        "regen=#{regen} expected size_format 1"
      frame = zstd_decoder_compressed_literals_frame(section)
      assert_equal data, Zstd::Decoder.new.decompress(frame),
        "one-shot regen=#{regen}"
      assert_equal data, Zstd.decompress(frame), "module regen=#{regen}"
      io = IO::Memory.new
      Zstd.decompress_to_io(frame, io)
      assert_equal data, io.to_slice, "decompress_to_io regen=#{regen}"
      assert_equal data, zstd_decoder_streaming_decode(frame, 1, 1),
        "streaming bytewise regen=#{regen}"
      (0..frame.size).each do |split|
        decoder = Zstd::StreamingDecoder.new
        collected = IO::Memory.new
        zstd_decoder_streaming_feed(decoder, frame[0, split], collected, 1, 1)
        rest = frame[split, frame.size - split]
        zstd_decoder_streaming_feed(decoder, rest, collected, 1, 1)
        zstd_decoder_streaming_finish(decoder, collected, 1)
        assert_equal data, collected.to_slice,
          "regen=#{regen} split=#{split}"
      end
    end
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
