require "./spec_helper"

# Raw-content dictionary specs (issue #23), plus core coverage for
# formatted dictionaries (issue #24; detailed formatted-dictionary
# tests live in formatted_dictionary_spec.cr). Raw dictionaries are
# raw history bytes preceding frame output: never emitted, never
# counted in FCS/max_size/checksum, and only usable (per RFC 8878
# section 5) while decoded output has not surpassed the window.
# Formatted dictionaries are implemented: parsed into content,
# entropy tables, repeat offsets, and dictionary ID; decoders seed
# per-frame state from them and validate nonzero frame dictionary IDs
# (no dictionary supplied -> UnsupportedError, supplied-but-wrong ->
# CorruptionError).
module DictionarySpecHelpers
  def dict_text : Bytes
    "The quick brown fox jumps over the lazy dog. ".to_slice.dup
  end

  def dict_payload : Bytes
    ("The quick brown fox jumps over the lazy dog. " \
     "Hello dictionary world! " \
     "The quick brown fox jumps over the lazy dog.").to_slice.dup
  end

  # Feeds `compressed` through a fresh StreamingDecoder configured
  # with `dictionary`, in fixed input chunks into fixed output
  # buffers, and returns the reassembled output. Raises on no-progress.
  def dict_streaming_decode(compressed : Bytes, dictionary : Bytes?,
                            input_chunk : Int32 = 7,
                            output_size : Int32 = 16,
                            max_size : Int32? = nil) : Bytes
    decoder = Zstd::StreamingDecoder.new(dictionary: dictionary,
      max_size: max_size)
    dict_complete_stream(decoder, compressed, input_chunk, output_size)
  end

  # Feeds all of `compressed` to an existing decoder in fixed input
  # chunks / output buffers, drains pending output, then finishes a
  # complete frame stream, returning all produced bytes.
  def dict_complete_stream(decoder : Zstd::StreamingDecoder,
                           compressed : Bytes, input_chunk : Int32 = 7,
                           output_size : Int32 = 16) : Bytes
    collected = IO::Memory.new
    collected.write(dict_feed_all(decoder, compressed, input_chunk, output_size))
    loop do
      buffer = Bytes.new(output_size)
      result = decoder.finish(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      if result.output_produced == 0 && decoder.pending_output_size == 0
        flunk "streaming decoder did not finish"
      end
    end
    collected.to_slice.dup
  end

  # Feeds all of `compressed` to `decoder` (in fixed input chunks into
  # fixed output buffers) and drains pending output, without ending
  # the stream. Used for open-ended and reset lifecycle specs.
  def dict_feed_all(decoder : Zstd::StreamingDecoder, compressed : Bytes,
                    input_chunk : Int32 = 7,
                    output_size : Int32 = 16) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < compressed.size
      end_pos = Math.min(offset + input_chunk, compressed.size)
      chunk = compressed[offset, end_pos - offset]
      in_chunk = 0
      while in_chunk < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(chunk[in_chunk, chunk.size - in_chunk], buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        in_chunk += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder made no progress"
        end
      end
      offset = end_pos
    end
    while decoder.pending_output_size > 0
      buffer = Bytes.new(output_size)
      result = decoder.next_output(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      flunk "streaming decoder made no progress draining" if result.output_produced == 0
    end
    collected.to_slice.dup
  end

  # Drains `decoder` through end_input/close in tiny buffers until the
  # open or complete end is accepted, returning produced bytes.
  def dict_end_input_collect(decoder : Zstd::StreamingDecoder,
                             output_size : Int32 = 16,
                             use_close : Bool = false) : Bytes
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(output_size)
      result = use_close ? decoder.close(buffer) : decoder.end_input(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      if result.needs_input? && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "streaming decoder made no progress ending input"
      end
    end
    collected.to_slice.dup
  end

  # Streams `data` through a fresh StreamingEncoder configured with
  # `dictionary`, in fixed input chunks into fixed output buffers, and
  # finishes the frame.
  def dict_streaming_encode(data : Bytes, dictionary : Bytes?,
                            input_chunk : Int32 = 4096,
                            output_size : Int32 = 4096) : Bytes
    encoder = Zstd::StreamingEncoder.new(dictionary: dictionary)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + input_chunk, data.size)
      chunk = data[offset, end_pos - offset]
      in_chunk = 0
      while in_chunk < chunk.size
        buffer = Bytes.new(output_size)
        result = encoder.feed(chunk[in_chunk, chunk.size - in_chunk], buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        in_chunk += result.input_consumed
        flunk "streaming encoder made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset = end_pos
    end
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "streaming encoder did not finish" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  # Streams `data` with an explicit per-call output cap through a fresh
  # encoder configured with `dictionary` (feed/finish capped at `cap`).
  def dict_capped_streaming_encode(data : Bytes, dictionary : Bytes?,
                                   cap : Int32) : Bytes
    encoder = Zstd::StreamingEncoder.new(dictionary: dictionary)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      buffer = Bytes.new(cap)
      result = encoder.feed(data[offset, data.size - offset], buffer)
      assert result.output_written <= cap, "cap #{cap} respected"
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "capped encoder made no progress" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      buffer = Bytes.new(cap)
      result = encoder.finish(buffer)
      assert result.output_written <= cap, "finish cap #{cap} respected"
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "capped finish made no progress" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  # Block type bytes (0 raw, 1 RLE, 2 compressed) of a single frame.
  def dict_block_types(frame : Bytes) : Array(UInt8)
    types = [] of UInt8
    pos = Zstd.frame_info(frame).header_size
    loop do
      value = Zstd.read_u24_le(frame, pos)
      pos += 3
      btype = ((value >> 1) & 3_u32).to_u8
      size = (value >> 3).to_i32
      types << btype
      pos += btype == 1_u8 ? 1 : size
      break if (value & 1_u32) != 0
    end
    types
  end

  # Runs the zstd CLI with `-D dictfile` plus `args`, feeding `input`
  # on stdin and returning stdout. Raises on CLI failure.
  def dict_cli_run(dict : Bytes, input : Bytes, args : Array(String)) : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    dict_path = File.tempname("zstd_dict", ".bin")
    begin
      File.write(dict_path, String.new(dict))
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(exe, ["-q", "-c", "-D", dict_path] + args,
        input: IO::Memory.new(input), output: output, error: error)
      raise "zstd CLI failed (#{status.exit_code}): #{error}" unless status.success?
      output.to_slice.dup
    ensure
      File.delete(dict_path) if File.exists?(dict_path)
    end
  end
end

class Minitest::Spec
  include DictionarySpecHelpers
end

describe "zstd raw dictionary complete roundtrip" do
  it "roundtrips with a dictionary shorter than the window" do
    dict = dict_text
    data = dict_payload
    frame = Zstd.compress(data, dictionary: dict)
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "complete dictionary roundtrip")
    assert_equal(frame, Zstd.compress(data, dictionary: dict),
      "dictionary compression is deterministic")
  end

  it "compresses smaller with a dictionary than without" do
    dict = dict_text
    data = dict_payload
    with_dict = Zstd.compress(data, dictionary: dict)
    without = Zstd.compress(data)
    assert(with_dict.size < without.size,
      "dictionary frame smaller: #{with_dict.size} < #{without.size}")
    assert_equal(data, Zstd.decompress(with_dict, dictionary: dict),
      "ratio frame still decodes to the input")
  end

  it "roundtrips across checksum and FCS combinations" do
    dict = dict_text
    data = dict_payload
    [
      {true, "checksum on, FCS present (single-segment)"},
      {false, "checksum off, FCS present (single-segment)"},
    ].each do |checksum, label|
      frame = Zstd.compress(data, checksum: checksum, dictionary: dict)
      header = Zstd.frame_info(frame)
      assert(header.single_segment?, "#{label}: single-segment")
      assert_equal(data.size.to_u64, header.frame_content_size,
        "#{label}: FCS covers input only")
      assert_equal(checksum, header.content_checksum?, "#{label}: checksum flag")
      assert_equal(data, Zstd.decompress(frame, dictionary: dict),
        "#{label}: decodes with dictionary")
    end

    big = bytes_of("zstd dictionary streaming payload. " * 4000)
    [
      {true, "checksum on, unknown FCS via streaming"},
      {false, "checksum off, unknown FCS via streaming"},
    ].each do |checksum, label|
      encoder = Zstd::StreamingEncoder.new(checksum: checksum, dictionary: dict)
      output = IO::Memory.new
      encoder.compress_to_io(IO::Memory.new(big), output)
      frame = output.to_slice.dup
      header = Zstd.frame_info(frame)
      assert_nil(header.frame_content_size, "#{label}: no FCS field")
      assert_equal(big, Zstd.decompress(frame, dictionary: dict),
        "#{label}: decodes with dictionary")
    end
  end

  it "roundtrips large inputs spanning multiple blocks" do
    dict = dict_text
    data = bytes_of("The quick brown fox jumps over the lazy dog. " * 5000)
    frame = Zstd.compress(data, dictionary: dict)
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "multi-block dictionary roundtrip")
  end

  it "emits no dictionary id flag for raw dictionaries" do
    frame = Zstd.compress(dict_payload, dictionary: dict_text)
    header = Zstd.frame_info(frame)
    assert_equal(0_u8, header.dictionary_id_flag & 0x03_u8,
      "dictionary id flag absent")
    assert_nil(header.dictionary_id, "no dictionary id field")
  end

  it "treats an empty dictionary exactly like no dictionary" do
    data = dict_payload
    plain = Zstd.compress(data)
    empty = Zstd.compress(data, dictionary: Bytes.empty)
    assert_equal(plain, empty, "empty dictionary emits the plain frame")
    assert_equal(data, Zstd.decompress(empty), "empty-dict frame needs no dict")
    assert_equal(data, Zstd.decompress(empty, dictionary: Bytes.empty),
      "empty dictionary accepted on decode")
  end

  it "copies dictionary bytes so caller mutation cannot affect codecs" do
    caller_dict = dict_text
    data = dict_payload
    encoder = Zstd::Encoder.new(dictionary: caller_dict)
    decoder = Zstd::Decoder.new(dictionary: caller_dict)
    frame64 = Zstd.compress(data, dictionary: dict_text)
    caller_dict[0] = 0x58_u8
    assert_equal(data, decoder.decompress(frame64),
      "decoder unaffected by caller mutation")
    assert_equal(data, Zstd.decompress(encoder.compress(data),
      dictionary: dict_text), "encoder unaffected by caller mutation")
  end

  it "does not count dictionary bytes in max_size output" do
    dict = dict_text
    data = dict_payload
    frame = Zstd.compress(data, dictionary: dict)
    assert_equal(data, Zstd.decompress(frame, dictionary: dict,
      max_size: data.size), "max_size bounds frame output only")
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(frame, dictionary: dict, max_size: data.size - 1)
    end
  end
end

describe "zstd raw dictionary missing and wrong dictionary errors" do
  it "raises a clear CorruptionError when the dictionary is missing" do
    frame = Zstd.compress(dict_payload, dictionary: dict_text)
    error = assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    assert(error.message.to_s.includes?("dictionary"),
      "missing-dictionary message names the dictionary: #{error.message}")
    error2 = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: Bytes.empty)
    end
    assert(error2.message.to_s.includes?("dictionary"),
      "empty-dictionary message names the dictionary: #{error2.message}")
  end

  it "raises CorruptionError for a too-short wrong dictionary" do
    frame = Zstd.compress(dict_payload, dictionary: dict_text)
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: bytes_of("short"))
    end
  end

  it "fails checksum verification with a same-length wrong dictionary" do
    dict = dict_text
    wrong = dict.dup
    wrong[0] = 'x'.ord.to_u8
    frame = Zstd.compress(dict_payload, dictionary: dict)
    error = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: wrong)
    end
    assert(error.message.to_s.includes?("checksum") ||
           error.message.to_s.includes?("dictionary"),
      "wrong-dictionary error is clear: #{error.message}")
  end

  it "still rejects nonzero dictionary ids with a raw dictionary configured" do
    # Single-segment frame with dictionary-id flag 1 and id 0xAB,
    # then one raw last block (mirrors decoder_spec's nonzero-id case).
    # Issue #24: a supplied-but-wrong (raw) dictionary is a
    # CorruptionError dictionary-ID mismatch; with no dictionary at
    # all the pre-existing UnsupportedError is preserved (see
    # formatted_dictionary_spec).
    io = IO::Memory.new
    io.write_bytes(Zstd::MAGIC, IO::ByteFormat::LittleEndian)
    io.write_byte(0x21_u8) # FCS flag 0 + single-segment + did flag 1
    io.write_byte(0xAB_u8) # dictionary id
    io.write_byte(5_u8)    # frame content size
    io.write_byte(0x29_u8) # last raw block header, size 5
    io.write("hello".to_slice)
    error = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(io.to_slice.dup, dictionary: dict_text)
    end
    assert(error.message.to_s.includes?("dictionary ID mismatch"),
      "raw-dictionary mismatch message: #{error.message}")
    assert_raises(Zstd::UnsupportedError) do
      Zstd.decompress(io.to_slice.dup)
    end
  end
end

describe "zstd raw dictionary larger than window" do
  it "bounded tail: streaming roundtrip with window_size 1024 and a larger dictionary" do
    dict = bytes_of("zstd-window-tail-seed " * 200)
    data = bytes_of("zstd-window-tail-seed " * 40 + "tail-user " * 30)
    encoder = Zstd::StreamingEncoder.new(window_size: 1024_u64, dictionary: dict)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output)
    frame = output.to_slice.dup
    header = Zstd.frame_info(frame)
    assert_equal(1024_u64, header.window_size, "declared window is 1 KiB")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "dict larger than window roundtrips (tail usable)")
    assert_equal(data, dict_streaming_decode(frame, dict),
      "streaming dict larger than window roundtrips")
  end

  it "streams multi-block frames with a dictionary larger than the window" do
    dict = Bytes.new(4096) { |i| (((i * 13) + 7) % 251).to_u8 }
    chunk = dict[dict.size - 900, 900]
    builder = IO::Memory.new
    while builder.size < 260_000
      builder.write(chunk)
      builder.write(bytes_of("interleaved dictionary filler "))
    end
    data = builder.to_slice[0, 260_000].dup
    encoder = Zstd::StreamingEncoder.new(level: 9, window_size: 1024_u64,
      dictionary: dict)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output, chunk_size: 4096)
    frame = output.to_slice.dup
    assert_equal 1024_u64, Zstd.frame_info(frame).window_size,
      "declared window is 1 KiB"
    assert(dict_block_types(frame).size >= 2, "fixture spans multiple blocks")
    assert_equal data, Zstd.decompress(frame, dictionary: dict),
      "one-shot decode with large dictionary and small window"
    assert_equal data,
      dict_streaming_decode(frame, dict, input_chunk: 13, output_size: 89),
      "streaming multi-block decode with large dictionary and small window"
  end

  it "decodes a frame whose offset exceeds the window via early dictionary addressing" do
    # CLI-produced single-segment frame (window == FCS == 40) whose
    # first match refers 10033 bytes back into a 10033-byte raw
    # dictionary: legal per RFC 8878 section 5 while decoded output
    # (40) has not surpassed the window, and the CLI decodes it too.
    frame = Bytes[0x28_u8, 0xb5_u8, 0x2f_u8, 0xfd_u8, 0x24_u8, 0x28_u8,
      0x75_u8, 0x00_u8, 0x00_u8, 0x38_u8, 0x20_u8, 0x73_u8,
      0x75_u8, 0x66_u8, 0x66_u8, 0x69_u8, 0x78_u8, 0x01_u8,
      0x00_u8, 0x35_u8, 0x67_u8, 0xac_u8, 0x40_u8, 0x23_u8,
      0xbf_u8, 0x01_u8, 0x2b_u8]
    dict = bytes_of("UNIQUE_PHRASE_START_OF_DICT_12345" + "-" + "A" * 10_000)
    data = bytes_of("UNIQUE_PHRASE_START_OF_DICT_12345 suffix")
    header = Zstd.frame_info(frame)
    assert(header.single_segment?, "frame is single-segment")
    assert_equal(40_u64, header.window_size, "window equals FCS (40)")
    assert(dict.size.to_u64 > header.window_size, "dictionary exceeds window")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "offset beyond window decodes while output <= window (RFC 8878 s5)")
    assert_equal(data, dict_streaming_decode(frame, dict),
      "streaming early dictionary addressing")
  end
end

describe "zstd raw dictionary streaming" do
  it "roundtrips complete streaming encode and decode with a dictionary" do
    dict = dict_text
    data = dict_payload
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output, chunk_size: 4096)
    frame = output.to_slice.dup
    assert(frame.size < Zstd.compress(data).size,
      "streaming dictionary frame beats no-dictionary size")
    assert_equal(data, dict_streaming_decode(frame, dict),
      "streaming dictionary roundtrip")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "streaming frame also decodes one-shot")
  end

  it "decodes dictionary matches with arbitrary chunk splits and tiny outputs" do
    dict = dict_text
    data = dict_payload
    frame = Zstd.compress(data, dictionary: dict)
    [1, 3, 7, 64].each do |chunk|
      [1, 5, 16].each do |out_size|
        decoded = dict_streaming_decode(frame, dict, input_chunk: chunk,
          output_size: out_size)
        assert_equal(data, decoded,
          "chunk=#{chunk} out=#{out_size} dictionary decode")
      end
    end
  end

  it "raises CorruptionError on streaming decode without the dictionary" do
    frame = Zstd.compress(dict_payload, dictionary: dict_text)
    error = assert_raises(Zstd::CorruptionError) do
      dict_streaming_decode(frame, nil)
    end
    assert(error.message.to_s.includes?("dictionary"),
      "streaming missing-dictionary message: #{error.message}")
  end

  it "reset re-seeds the streaming encoder dictionary for the next frame" do
    dict = dict_text
    data = dict_payload
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    first = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), first)
    encoder.reset
    assert_equal(dict.size.to_i32, encoder.history_size,
      "reset restores the dictionary seed")
    second = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), second)
    assert_equal(first.to_slice.dup, second.to_slice.dup,
      "second frame after reset matches the first")
    assert_equal(data, Zstd.decompress(second.to_slice.dup, dictionary: dict),
      "post-reset frame decodes with the dictionary")
  end

  it "decodes concatenated dictionary frames in one stream" do
    dict = dict_text
    data = dict_payload
    frame = Zstd.compress(data, dictionary: dict)
    joined = Bytes.new(frame.size * 2)
    joined[0, frame.size].copy_from(frame)
    joined[frame.size, frame.size].copy_from(frame)
    expected = Bytes.new(data.size * 2)
    expected[0, data.size].copy_from(data)
    expected[data.size, data.size].copy_from(data)
    assert_equal(expected, Zstd.decompress(joined, dictionary: dict),
      "concatenated frames each re-seed the dictionary")
    assert_equal(expected, dict_streaming_decode(joined, dict),
      "streaming concatenated dictionary frames")
  end

  it "seeds streaming decoder history_size from the dictionary tail" do
    dict = dict_text
    frame = Zstd.compress(dict_payload, dictionary: dict)
    decoder = Zstd::StreamingDecoder.new(dictionary: dict)
    buffer = Bytes.new(4)
    decoder.feed(frame[0, 6], buffer)
    assert(decoder.history_size <= decoder.current_window_size.to_i32,
      "retained history never exceeds the window")
    assert(decoder.history_size > 0, "dictionary seed retained in history")
  end
end

describe "zstd raw dictionary CLI interop" do
  it "decodes a CLI dictionary frame and CLI decodes our dictionary frame" do
    skip "zstd CLI not installed" unless zstd_cli
    dict = dict_text
    data = dict_payload
    cli_frame = dict_cli_run(dict, data, [] of String)
    assert_equal(data, Zstd.decompress(cli_frame, dictionary: dict),
      "ours decodes CLI -D frame")
    ours = Zstd.compress(data, dictionary: dict)
    cli_out = dict_cli_run(dict, ours, ["-d"])
    assert_equal(data, cli_out, "CLI -D decodes our dictionary frame")
  end

  it "handles checksum off and single-segment CLI dictionary frames" do
    skip "zstd CLI not installed" unless zstd_cli
    dict = dict_text
    data = dict_payload
    [
      {["--no-check"], false, "CLI no-check"},
      {[] of String, true, "CLI checksum"},
    ].each do |args, checksum, label|
      frame = dict_cli_run(dict, data, args)
      header = Zstd.frame_info(frame)
      assert_equal(checksum, header.content_checksum?, "#{label}: checksum flag")
      assert_equal(data, Zstd.decompress(frame, dictionary: dict),
        "#{label}: decodes with dictionary")
    end
  end
end

describe "zstd raw dictionary LibZstd compat" do
  it "roundtrips through CCtx and Dctx with a dictionary" do
    dict = dict_text
    data = dict_payload
    cctx = Zstd::LibZstd.create_cctx(dictionary: dict)
    assert_equal(dict, cctx.dictionary, "CCtx retains the dictionary")
    out_data = Bytes.new(8192)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(data)
    remaining = 1
    guard = 0
    while remaining != 0
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf, inn,
        Zstd::LibZstd::EndDirective::End)
      guard += 1
      flunk "CCtx end loop did not terminate" if guard > 10_000
    end
    frame = out_data[0, out_buf.pos].dup
    cctx.free
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "CCtx dictionary frame decodes one-shot")
    dctx = Zstd::LibZstd.create_dctx(dictionary: dict)
    assert_equal(dict, dctx.dictionary, "Dctx retains the dictionary")
    dout_data = Bytes.new(8192)
    dout_buf = Zstd::LibZstd::OutBuffer.new(dout_data)
    dinn = Zstd::LibZstd::InBuffer.new(frame)
    result = dctx.decompress_stream(dout_buf, dinn)
    assert(result.frame_complete?, "Dctx frame complete with dictionary")
    assert_equal(data, dout_data[0, dout_buf.pos], "Dctx dictionary decode")
    refute(Zstd::LibZstd.is_error(dctx.last_error), "no Dctx error recorded")
    dctx.free
  end

  it "records a clear error on Dctx decode without the dictionary" do
    frame = Zstd.compress(dict_payload, dictionary: dict_text)
    dctx = Zstd::LibZstd.create_dctx
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(8192))
    inn = Zstd::LibZstd::InBuffer.new(frame)
    assert_raises(Zstd::CorruptionError) do
      dctx.decompress_stream(out_buf, inn)
    end
    assert(Zstd::LibZstd.is_error(dctx.last_error), "Dctx recorded the error")
    dctx.free
  end
end

describe "zstd dictionary window crossing regression" do
  it "decodes small-offset matches after output surpasses the window" do
    # Regression: with a dictionary configured, matches whose offset
    # points inside recent decoded data must stay legal once decoded
    # output exceeds the frame window (RFC 8878 section 5); only
    # offsets beyond the window are restricted after the crossing.
    pattern = "0123456789abcdef"
    dict = bytes_of(pattern * 200)
    data = bytes_of(pattern * 4096)
    encoder = Zstd::StreamingEncoder.new(window_size: 1024_u64, dictionary: dict)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output)
    frame = output.to_slice.dup
    header = Zstd.frame_info(frame)
    assert_equal(1024_u64, header.window_size, "declared window is 1 KiB")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "one-shot decode crosses the window with a dictionary")
    assert_equal(data, dict_streaming_decode(frame, dict),
      "streaming decode crosses the window with a dictionary")
  end
end

describe "zstd raw dictionary streaming multi-block lifecycle" do
  it "streams multi-block raw dictionary encode and decode with tiny buffers" do
    dict = dict_text
    rng = Random.new(74_001_u64)
    builder = IO::Memory.new
    while builder.size < 300_000
      builder.write(dict_payload)
      builder.write_byte((97 + rng.rand(16)).to_u8)
    end
    data = builder.to_slice[0, 300_000].dup
    frame = dict_streaming_encode(data, dict, input_chunk: 4099,
      output_size: 97)
    types = dict_block_types(frame)
    assert types.size >= 3, "expected multi-block frame, got #{types.size} blocks"
    assert types.includes?(Zstd::BlockType::COMPRESSED),
      "expected compressed blocks under dictionary: #{types.inspect}"
    assert_equal data, Zstd.decompress(frame, dictionary: dict),
      "one-shot decode of multi-block streaming dictionary frame"
    assert_nil Zstd.frame_info(frame).frame_content_size,
      "streaming frame has unknown content size"
    assert_equal data, dict_streaming_decode(frame, dict, input_chunk: 5,
      output_size: 7), "multi-block streaming dictionary decode"
  end

  it "reset re-seeds a raw dictionary for the streaming decoder" do
    dict = dict_text
    first = bytes_of("dictionary reset first payload " * 30)
    second = bytes_of("dictionary reset second payload " * 25)
    frame1 = Zstd.compress(first, dictionary: dict)
    frame2 = Zstd.compress(second, dictionary: dict)
    decoder = Zstd::StreamingDecoder.new(dictionary: dict)
    assert_equal first, dict_complete_stream(decoder, frame1, 3, 5),
      "first frame before reset"
    assert decoder.finished?, "first frame finished"
    decoder.reset
    refute decoder.finished?, "reset clears finished"
    assert_equal 0, decoder.history_size, "history cleared between frames"
    assert_equal dict, decoder.dictionary, "raw dictionary retained across reset"
    assert_equal second, dict_complete_stream(decoder, frame2, 5, 7),
      "second frame re-seeds the raw dictionary after reset"
  end

  it "enforces streaming max_size against actual output with a raw dictionary" do
    dict = dict_text
    data = dict_payload
    frame = Zstd.compress(data, dictionary: dict)
    assert_equal data, dict_streaming_decode(frame, dict, input_chunk: 3,
      output_size: 5, max_size: data.size),
      "max_size equal to frame output succeeds with dictionary"
    assert_raises(Zstd::LimitError) do
      dict_streaming_decode(frame, dict, input_chunk: 3, output_size: 5,
        max_size: data.size - 1)
    end
    joined = IO::Memory.new
    joined.write(frame)
    joined.write(frame)
    expected = IO::Memory.new
    expected.write(data)
    expected.write(data)
    assert_equal expected.to_slice.dup,
      dict_streaming_decode(joined.to_slice.dup, dict, input_chunk: 7,
        output_size: 3, max_size: data.size * 2),
      "concatenated dictionary frames share an output-only budget"
    assert_raises(Zstd::LimitError) do
      dict_streaming_decode(joined.to_slice.dup, dict,
        max_size: data.size * 2 - 1)
    end
  end

  it "streams capped output with a raw dictionary identically to unlimited" do
    dict = dict_text
    data = bytes_of("The quick brown fox jumps over the lazy dog. " * 4000)
    expected = dict_streaming_encode(data, dict, input_chunk: 8192,
      output_size: 1 << 20)
    [1, 7, 16_383].each do |cap|
      capped = dict_capped_streaming_encode(data, dict, cap)
      assert_equal expected, capped, "cap #{cap} matches unlimited dictionary frame"
      assert_equal data, Zstd.decompress(capped, dictionary: dict),
        "cap #{cap} dictionary frame decodes"
    end
    # Explicit max_output budgets leave the remainder of the caller's
    # buffer untouched and still complete a valid dictionary frame.
    short = dict_payload
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    collected = IO::Memory.new
    offset = 0
    while offset < short.size
      buffer = Bytes.new(64) { 0xA5_u8 }
      result = encoder.feed_into(short[offset, short.size - offset], buffer, 16)
      assert result.output_written <= 16, "feed_into cap respected"
      (result.output_written...buffer.size).each do |i|
        assert_equal 0xA5_u8, buffer[i], "bytes past explicit feed cap untouched"
      end
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "explicit cap stalled" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      buffer = Bytes.new(64) { 0xA5_u8 }
      result = encoder.finish_into(buffer, 13)
      assert result.output_written <= 13, "finish_into cap respected"
      (result.output_written...buffer.size).each do |i|
        assert_equal 0xA5_u8, buffer[i], "bytes past explicit finish cap untouched"
      end
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "explicit finish stalled" if result.output_written == 0
    end
    assert_equal short, Zstd.decompress(collected.to_slice.dup, dictionary: dict),
      "explicit max_output dictionary frame decodes"
  end

  it "interleaves raw and RLE blocks with compressed blocks under a raw dictionary" do
    dict = dict_text
    rng = Random.new(74_002_u64)
    compressed_part = bytes_of("The quick brown fox jumps over the lazy dog. " * 20)
    rle_part = Bytes.new(500, 'A'.ord.to_u8)
    raw_part = Bytes.new(512) { rng.rand(256).to_u8 }
    tail_part = bytes_of("The quick brown fox jumps over the lazy dog. " * 50)
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    collected = IO::Memory.new
    buffer = Bytes.new(4096)
    states = [] of {Int32, Int32, Int32}
    [compressed_part, rle_part, raw_part].each do |part|
      offset = 0
      while offset < part.size
        result = encoder.feed(part[offset, part.size - offset], buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        offset += result.input_consumed
        flunk "mixed encoder feed stalled" if result.input_consumed == 0 && result.output_written == 0
      end
      loop do
        result = encoder.flush(buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        break unless result.needs_more_output?
        flunk "mixed encoder flush stalled" if result.output_written == 0
      end
      states << encoder.repeat_offsets
    end
    assert_equal states[0], states[1], "RLE block leaves repeat offsets untouched"
    assert_equal states[1], states[2], "raw block leaves repeat offsets untouched"
    offset = 0
    while offset < tail_part.size
      result = encoder.feed(tail_part[offset, tail_part.size - offset], buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "mixed encoder tail feed stalled" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "mixed encoder finish stalled" if result.output_written == 0
    end
    frame = collected.to_slice.dup
    types = dict_block_types(frame)
    assert_equal [Zstd::BlockType::COMPRESSED, Zstd::BlockType::RLE,
                  Zstd::BlockType::RAW, Zstd::BlockType::COMPRESSED], types,
      "encoder block types for mixed dictionary frame"
    expected = IO::Memory.new
    [compressed_part, rle_part, raw_part, tail_part].each { |part| expected.write(part) }
    assert_equal expected.to_slice.dup, Zstd.decompress(frame, dictionary: dict),
      "mixed block dictionary frame decodes one-shot"
    assert_equal expected.to_slice.dup,
      dict_streaming_decode(frame, dict, input_chunk: 11, output_size: 9),
      "mixed block dictionary frame decodes streaming"
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
  end

  it "accepts open-ended raw dictionary streams via end_input and close" do
    dict = dict_text
    first = bytes_of("The quick brown fox jumps over the lazy dog. " * 30)
    second = bytes_of("second flushed dictionary open stream part " * 25)
    expected = first + second
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    collected = IO::Memory.new
    buffer = Bytes.new(128)
    [first, second].each do |part|
      offset = 0
      while offset < part.size
        result = encoder.feed(part[offset, part.size - offset], buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        offset += result.input_consumed
        flunk "open dictionary feed stalled" if result.input_consumed == 0 && result.output_written == 0
      end
      loop do
        result = encoder.flush(buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        break unless result.needs_more_output?
        flunk "open dictionary flush stalled" if result.output_written == 0
      end
    end
    loop do
      result = encoder.close(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.closed? || result.frame_complete?
      flunk "open dictionary close stalled" if result.output_written == 0
    end
    open_frame = collected.to_slice.dup
    strict = Zstd::StreamingDecoder.new(dictionary: dict)
    assert_equal expected, dict_feed_all(strict, open_frame, 5, 7),
      "open dictionary prefix decodes incrementally"
    assert_raises(Zstd::CorruptionError) { strict.finish(Bytes.new(16)) }
    refute strict.finished?, "rejected strict finish stays unfinished"
    [false, true].each do |use_close|
      decoder = Zstd::StreamingDecoder.new(dictionary: dict)
      opened = IO::Memory.new
      opened.write(dict_feed_all(decoder, open_frame, 3, 5))
      opened.write(dict_end_input_collect(decoder, 5, use_close: use_close))
      assert_equal expected, opened.to_slice.dup,
        "open dictionary stream decodes via #{use_close ? "close" : "end_input"}"
      assert decoder.open_ended?, "open dictionary stream is open-ended"
    end
  end
end
