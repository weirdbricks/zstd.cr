require "./spec_helper"
require "./decoder_regression_support"

describe "zstd decoder dictionary fast path" do
  it "mixes dictionary-prefix, exact seed-boundary, and overlapping buffer matches" do
    dict = Bytes.new(2048) { |i| ((i * 7 + 3) % 251).to_u8 }
    literals = bytes_of("XYZ")
    sequences = [
      {2, 8, 2053}, # offset 2050 == available_history (first dictionary byte)
      {0, 6, 1037}, # offset 1034 == buffer_position at the seed boundary
      {1, 10, 6},   # offset 3, overlapping match inside decoded output
    ]
    payload = drs_block_payload(literals, sequences)
    frame = drs_frame([
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8) # 1 KiB window; dictionary is 2 KiB
    expected = drs_expected_output(dict, [{literals, sequences}])
    assert_equal expected,
      Zstd.decompress(frame, dictionary: dict, max_size: expected.size)
    assert_equal expected,
      Zstd::Decoder.new(dictionary: dict, max_size: expected.size).decompress(frame)
    assert_equal expected,
      drs_streaming_decode(frame, dictionary: dict, input_chunk: 5, output_size: 7)
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(frame, dictionary: dict, max_size: expected.size - 1)
    end
  end

  it "copies a dictionary-prefix run in one chunk across the seed boundary" do
    dict = Bytes.new(2048) { |i| ((i * 11 + 5) % 251).to_u8 }
    literals = Bytes.empty
    sequences = [{0, 20, 1033}] # offset 1030: 6 prefix bytes + 14 seed bytes
    payload = drs_block_payload(literals, sequences)
    frame = drs_frame([
      {2_u8, payload.size, payload, true},
    ], window_descriptor: 0x00_u8)
    expected = drs_expected_output(dict, [{literals, sequences}])
    assert_equal dict[1018, 20], expected
    assert_equal expected, Zstd.decompress(frame, dictionary: dict)
    assert_equal expected,
      drs_streaming_decode(frame, dictionary: dict, input_chunk: 3, output_size: 4)
  end

  it "keeps dictionary frames past the window on the packed fast path with correct limits" do
    dict = Bytes.new(4096) { |i| (((i * 13) + 7) % 251).to_u8 }
    chunk = dict[dict.size - 900, 900]
    builder = IO::Memory.new
    while builder.size < 300_000
      builder.write(chunk)
      builder.write(bytes_of("interleaved dictionary filler "))
    end
    data = builder.to_slice[0, 300_000].dup

    encoder = Zstd::StreamingEncoder.new(level: 3, window_size: 1024_u64,
      dictionary: dict)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output, chunk_size: 4096)
    stream_frame = output.to_slice.dup
    assert_nil Zstd.frame_info(stream_frame).frame_content_size
    assert_equal data,
      Zstd.decompress(stream_frame, dictionary: dict, max_size: data.size)
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(stream_frame, dictionary: dict, max_size: data.size - 1)
    end

    # Single-segment (FCS present) one-shot encoder frame seeded by the
    # same dictionary: limits must count decoded bytes, not the seed.
    one_shot = Zstd.compress(data, level: 1, dictionary: dict)
    assert_equal data.size.to_u64,
      Zstd.frame_info(one_shot).frame_content_size
    assert_equal data,
      Zstd.decompress(one_shot, dictionary: dict, max_size: data.size)
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(one_shot, dictionary: dict, max_size: data.size - 1)
    end
  end
end
