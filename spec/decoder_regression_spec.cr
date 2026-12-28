require "./spec_helper"
require "./decoder_regression_support"

describe "zstd decoder match copier slack invariant" do
  it "reserves at least 64 bytes of trailing slack past logical capacity" do
    assert(Zstd::Decoder::FrameState::COPY_SLACK >= 64_i64,
      "COPY_SLACK must exceed the 31-byte maximum word-copy overshoot by a wide margin")
    assert(Zstd::Decoder::FrameState::COPY_SLACK > 31_i64,
      "COPY_SLACK must exceed 31-byte copy_match_wide overshoot")
  end

  it "decodes matches of every wide-copier size ending at the buffer budget boundary" do
    [3, 16, 17, 32, 33, 64].each do |match_len|
      literals = bytes_of("A")
      sequences = [{1, match_len, 4}]
      payload = drs_block_payload(literals, sequences)
      frame = drs_frame([{2_u8, payload.size, payload, true}],
        window_descriptor: 0x00_u8)
      expected = Bytes.new(1 + match_len, 'A'.ord.to_u8)
      assert_equal expected, Zstd.decompress(frame, max_size: expected.size),
        "match_len=#{match_len} at exact budget boundary"
      assert_equal expected,
        Zstd.decompress(frame, max_size: expected.size + 4096),
        "match_len=#{match_len} with spare capacity"
      assert_raises(Zstd::LimitError) do
        Zstd.decompress(frame, max_size: expected.size - 1)
      end
    end
  end
end

describe "zstd decoder offset equals window boundary" do
  it "accepts offset == window in plain, ll-RLE0, and dictionary decode paths" do
    first = Bytes.new(1024) { |i| ((i * 3 + 1) % 251).to_u8 }
    compressed_payload = drs_block_payload(
      bytes_of("b"),
      [{1, 3, 1027}], # offset_value 1027 -> offset 1024 == window
      1_u8, 1_u8, 1_u8,
      Bytes[0x01, 0x0A, 0x00],
      Zstd::FSE::DecodeTable.rle(1),
      Zstd::FSE::DecodeTable.rle(10),
      Zstd::FSE::DecodeTable.rle(0))
    frame = drs_frame([
      {0_u8, first.size, first, false},
      {2_u8, compressed_payload.size, compressed_payload, true},
    ], window_descriptor: 0x00_u8)
    expected = drs_join([first, bytes_of("b"), first[1, 3]])
    assert_equal expected, Zstd::Decoder.new.decompress(frame)
    assert_equal expected, Zstd.decompress(frame)
    io = IO::Memory.new
    Zstd.decompress_to_io(frame, io)
    assert_equal expected, io.to_slice.dup
    assert_equal expected, drs_streaming_decode(frame)

    # Same boundary through the specialized ll-RLE0 fast path
    # (LL RLE symbol 0, ll_len == 0, offset_value 1027 -> offset 1024).
    ll_rle0_payload = drs_block_payload(
      Bytes.empty,
      [{0, 3, 1027}],
      1_u8, 1_u8, 1_u8,
      Bytes[0x00, 0x0A, 0x00],
      Zstd::FSE::DecodeTable.rle(0),
      Zstd::FSE::DecodeTable.rle(10),
      Zstd::FSE::DecodeTable.rle(0))
    ll_rle0_frame = drs_frame([
      {0_u8, first.size, first, false},
      {2_u8, ll_rle0_payload.size, ll_rle0_payload, true},
    ], window_descriptor: 0x00_u8)
    ll_rle0_expected = drs_join([first, first[0, 3]])
    assert_equal ll_rle0_expected, Zstd::Decoder.new.decompress(ll_rle0_frame)
    assert_equal ll_rle0_expected, Zstd.decompress(ll_rle0_frame)
    assert_equal ll_rle0_expected, drs_streaming_decode(ll_rle0_frame)

    # A dictionary frame whose seed is the full 1 KiB window and whose
    # match points exactly window bytes back (into the dictionary seed).
    dict = Bytes.new(1024) { |i| ((i * 5 + 7) % 251).to_u8 }
    dict_payload = drs_block_payload(
      bytes_of("b"),
      [{1, 3, 1027}],
      1_u8, 1_u8, 1_u8,
      Bytes[0x01, 0x0A, 0x00],
      Zstd::FSE::DecodeTable.rle(1),
      Zstd::FSE::DecodeTable.rle(10),
      Zstd::FSE::DecodeTable.rle(0))
    dict_frame = drs_frame([
      {2_u8, dict_payload.size, dict_payload, true},
    ], window_descriptor: 0x00_u8)
    dict_expected = drs_join([bytes_of("b"), dict[1, 3]])
    assert_equal dict_expected,
      Zstd.decompress(dict_frame, dictionary: dict)
    assert_equal dict_expected,
      drs_streaming_decode(dict_frame, dictionary: dict)
  end

  it "rejects offset == window + 1 in both one-shot and streaming decoders" do
    first = Bytes.new(1024) { |i| ((i * 3 + 1) % 251).to_u8 }
    payload = drs_block_payload(
      bytes_of("b"),
      [{1, 3, 1028}], # offset_value 1028 -> offset 1025 == window + 1
      1_u8, 1_u8, 1_u8,
      Bytes[0x01, 0x0A, 0x00],
      Zstd::FSE::DecodeTable.rle(1),
      Zstd::FSE::DecodeTable.rle(10),
      Zstd::FSE::DecodeTable.rle(0))
    frame = drs_frame([
      {0_u8, first.size, first, false},
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8)
    ex = assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    assert_includes ex.message.to_s, "invalid match offset 1025"
    ex2 = assert_raises(Zstd::CorruptionError) { drs_streaming_decode(frame) }
    assert_includes ex2.message.to_s, "invalid match offset 1025"
  end
end

describe "zstd decoder unknown-size frame allocation guard" do
  it "decodes a 16 MiB FCS-less frame without repeated doubling churn" do
    block_size = Zstd::MAX_BLOCK_SIZE
    total_size = 16 * 1024 * 1024
    block_count = total_size // block_size
    blocks = Array({UInt8, Int32, Bytes, Bool}).new(block_count)
    byte = 'A'.ord.to_u8
    block_count.times do |i|
      blocks << {1_u8, block_size, Bytes[byte], i == block_count - 1}
    end
    frame = drs_frame(blocks, window_descriptor: 0x58_u8)

    GC.collect
    before = GC.stats.total_bytes
    result = Zstd.decompress(frame)
    after = GC.stats.total_bytes
    assert_equal total_size, result.size
    assert_equal byte, result[0]
    assert_equal byte, result[result.size - 1]
    assert after >= before, "GC total_bytes moved backwards"
    allocated = after - before
    limit = 3_u64 * total_size.to_u64
    assert allocated <= limit,
      "16 MiB unknown-size frame allocated #{allocated} bytes (limit #{limit})"
  end
end
