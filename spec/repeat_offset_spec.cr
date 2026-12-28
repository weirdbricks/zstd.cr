require "./spec_helper"
require "./decoder_regression_support"

describe "zstd decoder repeat offset matrix" do
  it "resolves ll==0 code 1/2/3 and ll>0 repeat/normal codes identically in both decoders" do
    literals = bytes_of("ABCDEFGHIJKL")
    sequences = [
      {8, 4, 8}, # normal offset 5; r1=5,r2=1,r3=4
      {0, 3, 1}, # ll==0 code 1 -> r2 (=1); r1=1,r2=5,r3=4
      {0, 3, 2}, # ll==0 code 2 -> r3 (=4); r1=4,r2=1,r3=5
      {0, 3, 3}, # ll==0 code 3 -> r1-1 (=3); r1=3,r2=4,r3=1
      {0, 3, 3}, # ll==0 code 3 -> r1-1 (=2); r1=2,r2=3,r3=4
      {1, 3, 1}, # ll>0 code 1 -> r1 (=2); repeats unchanged
      {1, 3, 2}, # ll>0 code 2 -> r2 (=3); r1=3,r2=2,r3=4
      {1, 3, 3}, # ll>0 code 3 -> r3 (=4); r1=4,r2=3,r3=2
      {1, 3, 6}, # normal offset 3; r1=3,r2=4,r3=3
    ]
    payload = drs_block_payload(literals, sequences)
    frame = drs_frame([
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8)
    expected = drs_expected_output(Bytes.empty, [{literals, sequences}])
    assert_equal expected, Zstd::Decoder.new.decompress(frame)
    assert_equal expected, Zstd.decompress(frame)
    io = IO::Memory.new
    Zstd.decompress_to_io(frame, io)
    assert_equal expected, io.to_slice.dup
    assert_equal expected,
      drs_streaming_decode(frame, input_chunk: 3, output_size: 4)
  end

  it "resolves ll==0 repeat codes in the specialized ll-RLE0 fast path" do
    raw = bytes_of("ABCDEFGHIJKLMNOP")
    sequences = [
      {0, 3, 6}, # normal offset 3; r1=3,r2=1,r3=4
      {0, 3, 1}, # ll==0 code 1 -> r2 (=1)
      {0, 3, 2}, # ll==0 code 2 -> r3 (=4)
      {0, 3, 3}, # ll==0 code 3 -> r1-1 (=3)
    ]
    ll_rle0 = Zstd::FSE::DecodeTable.rle(0)
    payload = drs_block_payload(
      Bytes.empty, sequences,
      1_u8, 0_u8, 0_u8,
      Bytes[0x00],
      ll_rle0,
      Zstd::FSE::DecodeTable.predefined_offset,
      Zstd::FSE::DecodeTable.predefined_match_length)
    frame = drs_frame([
      {0_u8, raw.size, raw, false},
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8)
    expected = drs_expected_output(Bytes.empty, [
      {raw, [] of {Int32, Int32, Int32}},
      {Bytes.empty, sequences},
    ])
    assert_equal expected, Zstd::Decoder.new.decompress(frame)
    assert_equal expected,
      drs_streaming_decode(frame, input_chunk: 5, output_size: 3)
  end

  it "rejects ll==0 code 3 when r1 <= 1 in both decoders" do
    payload = drs_block_payload(
      Bytes.empty,
      [{0, 3, 3}],
      0_u8, 0_u8, 0_u8)
    frame = drs_frame([
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8)
    ex = assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    assert_includes ex.message.to_s, "invalid repeat offset"
    ex2 = assert_raises(Zstd::CorruptionError) { drs_streaming_decode(frame) }
    assert_includes ex2.message.to_s, "invalid repeat offset"
  end
end

describe "zstd decoder FSE sequence table parity" do
  it "decodes predefined, custom, RLE, and repeat table frames identically in both decoders" do
    literals = bytes_of("hellohello")
    sequences = [{5, 4, 6}, {0, 3, 5}]
    expected = drs_expected_output(Bytes.empty, [{literals, sequences}])

    predefined_payload = drs_block_payload(literals, sequences, 0_u8, 0_u8, 0_u8)
    predefined_frame = drs_frame([
      {2_u8, predefined_payload.size, predefined_payload, true},
    ], window_descriptor: 0x00_u8)
    assert_equal expected, Zstd::Decoder.new.decompress(predefined_frame)
    assert_equal expected,
      drs_streaming_decode(predefined_frame, input_chunk: 3, output_size: 4)

    custom_payload = drs_block_payload(literals, sequences, 2_u8, 2_u8, 2_u8,
      drs_predefined_descriptions)
    custom_frame = drs_frame([
      {2_u8, custom_payload.size, custom_payload, true},
    ], window_descriptor: 0x00_u8)
    assert_equal expected, Zstd::Decoder.new.decompress(custom_frame)
    assert_equal expected,
      drs_streaming_decode(custom_frame, input_chunk: 3, output_size: 4)

    rle_literals = bytes_of("a")
    rle_sequences = [{1, 3, 4}]
    rle_payload = drs_block_payload(
      rle_literals, rle_sequences,
      1_u8, 1_u8, 1_u8,
      Bytes[0x01, 0x02, 0x00],
      Zstd::FSE::DecodeTable.rle(1),
      Zstd::FSE::DecodeTable.rle(2),
      Zstd::FSE::DecodeTable.rle(0))
    rle_frame = drs_frame([
      {2_u8, rle_payload.size, rle_payload, true},
    ], window_descriptor: 0x00_u8)
    rle_expected = drs_expected_output(Bytes.empty, [{rle_literals, rle_sequences}])
    assert_equal rle_expected, Zstd::Decoder.new.decompress(rle_frame)
    assert_equal rle_expected,
      drs_streaming_decode(rle_frame, input_chunk: 1, output_size: 2)

    block1_literals = bytes_of("a")
    block1_sequences = [{1, 3, 4}]
    block1_payload = drs_block_payload(block1_literals, block1_sequences, 0_u8, 0_u8, 0_u8)
    block2_literals = bytes_of("b")
    block2_sequences = [{1, 3, 4}]
    block2_payload = drs_block_payload(block2_literals, block2_sequences, 3_u8, 3_u8, 3_u8)
    repeat_frame = drs_frame([
      {2_u8, block1_payload.size, block1_payload, false},
      {2_u8, block2_payload.size, block2_payload, true},
    ], window_descriptor: 0x00_u8)
    repeat_expected = drs_expected_output(Bytes.empty, [
      {block1_literals, block1_sequences},
      {block2_literals, block2_sequences},
    ])
    assert_equal repeat_expected, Zstd::Decoder.new.decompress(repeat_frame)
    assert_equal repeat_expected,
      drs_streaming_decode(repeat_frame, input_chunk: 2, output_size: 3)
  end

  it "rejects malformed custom FSE table descriptions in both decoders" do
    io = IO::Memory.new
    io.write(drs_raw_literals(bytes_of("a")))
    io.write_byte(1_u8)
    io.write_byte(0xA8_u8) # LL/OF/ML custom tables; truncated description below
    io.write_byte(0x00_u8)
    payload = io.to_slice.dup
    frame = drs_frame([
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8)
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    assert_raises(Zstd::CorruptionError) { drs_streaming_decode(frame) }
  end
end

describe "zstd decoder sequence bit reader behavior" do
  it "reads zero-length fields without consuming bits and rejects over-length reads" do
    zero_literals = bytes_of("a")
    zero_sequences = [{1, 3, 1}]
    zero_payload = drs_block_payload(
      zero_literals, zero_sequences,
      1_u8, 1_u8, 1_u8,
      Bytes[0x01, 0x00, 0x00],
      Zstd::FSE::DecodeTable.rle(1),
      Zstd::FSE::DecodeTable.rle(0),
      Zstd::FSE::DecodeTable.rle(0))
    zero_frame = drs_frame([
      {2_u8, zero_payload.size, zero_payload, true},
    ], window_descriptor: 0x00_u8)
    zero_expected = drs_expected_output(Bytes.empty, [{zero_literals, zero_sequences}])
    assert_equal zero_expected, Zstd.decompress(zero_frame)
    assert_equal zero_expected,
      drs_streaming_decode(zero_frame, input_chunk: 1, output_size: 1)

    # OF RLE symbol 5 demands 5 offset-extra bits; the bitstream only
    # carries its sentinel byte, so the reader must flag overread and
    # zero-fill, raising the same CorruptionError in both decoders.
    io = IO::Memory.new
    io.write(drs_raw_literals(bytes_of("a")))
    io.write_byte(1_u8)
    io.write_byte(0x54_u8) # LL/OF/ML RLE
    io.write(Bytes[0x01, 0x05, 0x00])
    io.write_byte(0x01_u8)
    over_payload = io.to_slice.dup
    over_frame = drs_frame([
      {2_u8, over_payload.size, over_payload, true},
    ], window_descriptor: 0x00_u8)
    ex = assert_raises(Zstd::CorruptionError) { Zstd.decompress(over_frame) }
    assert_includes ex.message.to_s, "sequence bitstream overread"
    ex2 = assert_raises(Zstd::CorruptionError) { drs_streaming_decode(over_frame) }
    assert_includes ex2.message.to_s, "sequence bitstream overread"
  end
end
