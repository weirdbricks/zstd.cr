require "./spec_helper"
require "../src/zstd/streaming_decoder"
require "../src/zstd/streaming_encoder"

# Issue #25: streaming multi-frame and skippable-frame handling.
#
# These specs pin the `StreamingDecoder` frame-boundary contract that
# the complete-frame `Decoder` already implements: concatenated
# standard frames decode in order with all per-frame state reset,
# skippable frames are skipped incrementally at any byte boundary,
# `FrameComplete` is reported when a frame ends inside a single input
# chunk (and decoding can continue with the next frame in the same or
# a later chunk), and an open (flushed, never-finalized) frame is
# cleanly distinguished from a complete frame followed by a new one
# via `end_input`/`close`.
module StreamingMultiframeSpecHelpers
  MF_INPUT_CHUNKS = [1, 2, 7, 4095, 16_383, 16_384]
  MF_OUTPUT_SIZES = [1, 7, 64]

  # Builds a skippable frame directly from its magic value
  # (0x184D2A50..0x184D2A5F), 4-byte little-endian payload size, and
  # payload, independent of the library's own frame construction.
  def mf_skippable(magic : UInt32, payload : Bytes) : Bytes
    io = IO::Memory.new
    io.write_bytes(magic, IO::ByteFormat::LittleEndian)
    io.write_bytes(payload.size.to_u32, IO::ByteFormat::LittleEndian)
    io.write(payload)
    io.to_slice.dup
  end

  # Deterministic semi-compressible payload: skewed word choices so
  # Huffman literals and FSE sequence tables are exercised.
  def mf_word_payload(size : Int32, seed : UInt64) : Bytes
    words = ["the", "quick", "brown", "fox", "zstd", "frame", "stream",
             "block", "literal", "offset", "repeat", "huffman", "fse"]
    rng = Random.new(seed)
    io = IO::Memory.new
    while io.size < size
      io.write(words[rng.rand(words.size)].to_slice)
      io.write_byte(32_u8)
    end
    io.to_slice[0, size].dup
  end

  # Decodes `compressed` with a fresh decoder fed in `input_chunk`
  # pieces into `output_size` buffers, expecting strict `finish` at
  # the end. Returns the decoded bytes.
  def mf_decode(stream : Bytes, input_chunk : Int32, output_size : Int32,
                max_size : Int32? = nil,
                verify_checksum : Bool = true) : Bytes
    decoder = Zstd::StreamingDecoder.new(max_size: max_size,
      verify_checksum: verify_checksum)
    collected = IO::Memory.new
    offset = 0
    while offset < stream.size
      take = Math.min(input_chunk, stream.size - offset)
      chunk = stream[offset, take]
      consumed = 0
      while consumed < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(chunk[consumed, chunk.size - consumed], buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        consumed += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "mf decoder stalled at offset #{offset + consumed}"
        end
      end
      offset += take
    end
    loop do
      buffer = Bytes.new(output_size)
      result = decoder.finished? ? decoder.finish(buffer) : mf_drain_or_finish(decoder, buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      if result.needs_input? && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "mf decoder did not finish"
      end
    end
    collected.to_slice.dup
  end

  def mf_drain_or_finish(decoder : Zstd::StreamingDecoder, buffer : Bytes) : Zstd::StreamingDecoder::Result
    if decoder.pending_output_size > 0
      decoder.next_output(buffer)
    else
      decoder.finish(buffer)
    end
  end

  # Feeds all of `data` to `decoder` until consumed (re-presenting any
  # unconsumed tail), collecting output into `collected`.
  def mf_feed_all(decoder : Zstd::StreamingDecoder, data : Bytes,
                  output_size : Int32, collected : IO::Memory) : Zstd::StreamingDecoder::Result
    offset = 0
    last = Zstd::StreamingDecoder::Result.new(0, 0, Zstd::StreamingDecoder::Status::NeedsInput)
    while offset < data.size
      buffer = Bytes.new(output_size)
      last = decoder.feed(data[offset, data.size - offset], buffer)
      collected.write(buffer[0, last.output_produced]) if last.output_produced > 0
      offset += last.input_consumed
      if last.input_consumed == 0 && last.output_produced == 0
        flunk "mf feed stalled at offset #{offset}/#{data.size}"
      end
    end
    last
  end

  # Drains pending output into `collected`; returns the last result.
  def mf_drain(decoder : Zstd::StreamingDecoder, output_size : Int32,
               collected : IO::Memory) : Zstd::StreamingDecoder::Result
    last = Zstd::StreamingDecoder::Result.new(0, 0, Zstd::StreamingDecoder::Status::NeedsInput)
    while decoder.pending_output_size > 0
      buffer = Bytes.new(output_size)
      last = decoder.next_output(buffer)
      collected.write(buffer[0, last.output_produced]) if last.output_produced > 0
      flunk "mf drain stalled" if last.output_produced == 0
    end
    last
  end

  def mf_concat(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end

  # Block type bytes (0 raw, 1 RLE, 2 compressed) of a one-shot frame.
  def mf_block_types(frame : Bytes) : Array(UInt8)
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

  # Encodes `parts` as separate complete StreamingEncoder frames
  # (feed + finish each), reusing one encoder across frames via
  # `reset`, and returns the concatenated stream.
  def mf_streaming_encoder_frames(parts : Array(Bytes), output_size : Int32 = 64) : Bytes
    encoder = Zstd::StreamingEncoder.new
    io = IO::Memory.new
    parts.each do |part|
      offset = 0
      while offset < part.size
        buffer = Bytes.new(output_size)
        result = encoder.feed(part[offset, part.size - offset], buffer)
        io.write(buffer[0, result.output_written]) if result.output_written > 0
        offset += result.input_consumed
        flunk "mf encoder feed stalled" if result.input_consumed == 0 && result.output_written == 0
      end
      loop do
        buffer = Bytes.new(output_size)
        result = encoder.finish(buffer)
        io.write(buffer[0, result.output_written]) if result.output_written > 0
        break if result.frame_complete?
        flunk "mf encoder finish stalled" if result.output_written == 0
      end
      encoder.reset
    end
    io.to_slice.dup
  end

  # Encodes `data` as one open (never-finalized) streaming frame:
  # feed + flush + close, with no final block or checksum.
  def mf_open_frame(data : Bytes, output_size : Int32 = 64) : Bytes
    encoder = Zstd::StreamingEncoder.new
    io = IO::Memory.new
    offset = 0
    while offset < data.size
      buffer = Bytes.new(output_size)
      result = encoder.feed(data[offset, data.size - offset], buffer)
      io.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "mf open encoder feed stalled" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.flush(buffer)
      io.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "mf open encoder flush stalled" if result.output_written == 0
    end
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.close(buffer)
      io.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.closed? || result.frame_complete?
      flunk "mf open encoder close stalled" if result.output_written == 0
    end
    io.to_slice.dup
  end
end

class Minitest::Spec
  include StreamingMultiframeSpecHelpers
end

describe "streaming multiframe concatenated standard frames" do
  it "matches Decoder for concatenated frames across chunk and buffer sizes" do
    rng_data = random_bytes(5_000, 2501_u64)
    parts = [
      bytes_of("first concatenated frame payload"),
      Bytes.empty,
      mf_word_payload(3_000, 2502_u64),
      rng_data,
      Bytes.new(70_000, 65_u8),
      bytes_of("last frame"),
    ]
    frames = parts.map { |part| Zstd.compress(part) }
    stream = mf_concat(frames)
    expected = Zstd.decompress(stream)
    assert_equal mf_concat(parts), expected, "Decoder baseline is the concatenated plaintext"
    MF_INPUT_CHUNKS.each do |chunk|
      MF_OUTPUT_SIZES.each do |out_size|
        actual = mf_decode(stream, chunk, out_size)
        assert_equal expected, actual, "input_chunk=#{chunk} output=#{out_size}"
      end
    end
  end

  it "matches Decoder for mixed checksum levels and block types" do
    rng_data = random_bytes(4_000, 2511_u64)
    entropy = mf_word_payload(20_000, 2512_u64)
    rle_data = Bytes.new(70_000, 90_u8)
    frames = [
      Zstd.compress(entropy, level: 19, checksum: true),
      Zstd.compress(rng_data, level: 1, checksum: false),
      Zstd.compress(rle_data, level: 3, checksum: true),
      Zstd.compress(Bytes.empty, level: 3, checksum: false),
      Zstd.compress(bytes_of("tail frame"), level: 9, checksum: true),
    ]
    assert mf_block_types(frames[0]).includes?(2_u8), "level-19 frame should carry a compressed block"
    assert mf_block_types(frames[1]).includes?(0_u8), "random frame should carry a raw block"
    assert mf_block_types(frames[2]).includes?(1_u8), "repeated frame should carry an RLE block"
    stream = mf_concat(frames)
    expected = Zstd.decompress(stream)
    assert_equal entropy + rng_data + rle_data + bytes_of("tail frame"), expected
    MF_INPUT_CHUNKS.each do |chunk|
      [1, 64].each do |out_size|
        actual = mf_decode(stream, chunk, out_size)
        assert_equal expected, actual, "mixed input_chunk=#{chunk} output=#{out_size}"
      end
    end
  end

  it "decodes concatenated streaming-encoder frames" do
    parts = [mf_word_payload(5_000, 2521_u64), Bytes.empty,
             random_bytes(2_000, 2522_u64), bytes_of("encoder tail")]
    stream = mf_streaming_encoder_frames(parts, output_size: 13)
    expected = Zstd.decompress(stream)
    assert_equal mf_concat(parts), expected, "Decoder baseline for encoder frames"
    MF_INPUT_CHUNKS.each do |chunk|
      actual = mf_decode(stream, chunk, 7)
      assert_equal expected, actual, "streaming-encoder frames input_chunk=#{chunk}"
    end
  end

  it "decodes three frames fed in a single feed call" do
    parts = [bytes_of("alpha frame one "), mf_word_payload(2_000, 2531_u64),
             bytes_of("omega frame three")]
    stream = mf_concat(parts.map { |part| Zstd.compress(part) })
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    buffer = Bytes.new(mf_concat(parts).size + 1024)
    result = decoder.feed(stream, buffer)
    collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
    assert_equal stream.size, result.input_consumed, "single feed consumes every concatenated frame"
    assert result.frame_complete?, "single feed of whole frames reports FrameComplete, got #{result.status}"
    assert_equal 3, decoder.frames_completed, "three frames completed in one feed"
    assert_equal mf_concat(parts), collected.to_slice, "single-feed output"
    refute decoder.finished?, "FrameComplete from feed does not seal the decoder"
  end

  it "reports FrameComplete at an exact frame boundary in one feed" do
    first_part = bytes_of("boundary frame one")
    first = Zstd.compress(first_part)
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(1024)
    result = decoder.feed(first, buffer)
    assert_equal first.size, result.input_consumed, "exact-boundary feed consumes the whole frame"
    assert_equal first_part.size, result.output_produced, "exact-boundary output"
    assert result.frame_complete?, "exact-boundary feed reports FrameComplete, got #{result.status}"
    assert_equal Zstd::StreamingDecoder::ParserState::FrameMagic, decoder.parser_state,
      "parser sits at a clean frame boundary"
    assert_nil decoder.frame_info, "frame info cleared at the boundary"
    assert_nil decoder.frame_header, "frame header cleared at the boundary"
    assert_equal 0, decoder.history_size, "history released at the boundary"
    assert_equal 0_u64, decoder.current_window_size, "no current window between frames"
    assert_equal 0_u64, decoder.current_frame_decoded, "frame counter resets at the boundary"
    assert_equal 1, decoder.frames_completed, "one frame completed"
    # The decoder stays open: an empty drain just needs more input, and
    # the next frame can be fed right after.
    drained = decoder.next_output(Bytes.new(8))
    assert drained.needs_input?, "drain at a boundary needs input, got #{drained.status}"
    second_part = bytes_of("boundary frame two")
    second_buffer = Bytes.new(1024)
    second = decoder.feed(Zstd.compress(second_part), second_buffer)
    assert second.frame_complete?, "second exact-boundary feed completes, got #{second.status}"
    assert_equal second_part, second_buffer[0, second.output_produced].dup, "second frame output"
    assert_equal 2, decoder.frames_completed, "both frames counted"
  end

  it "continues past FrameComplete within one chunk with a tiny output buffer" do
    parts = [mf_word_payload(600, 2541_u64), mf_word_payload(900, 2542_u64)]
    stream = mf_concat(parts.map { |part| Zstd.compress(part) })
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    # One presentation of the whole two-frame stream; the caller
    # re-presents only the unconsumed tail after each call.
    offset = 0
    saw_output_full = false
    until offset >= stream.size && decoder.pending_output_size == 0 &&
          decoder.parser_state == Zstd::StreamingDecoder::ParserState::FrameMagic
      buffer = Bytes.new(7)
      result = if offset < stream.size
                 decoder.feed(stream[offset, stream.size - offset], buffer)
               else
                 decoder.next_output(buffer)
               end
      saw_output_full ||= result.output_full?
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      offset += result.input_consumed
      if result.input_consumed == 0 && result.output_produced == 0 && decoder.pending_output_size == 0
        flunk "tiny-buffer multi-frame feed stalled at offset #{offset}"
      end
    end
    assert saw_output_full, "tiny buffer should report OutputFull while draining"
    assert_equal mf_concat(parts), collected.to_slice, "tiny-buffer two-frame output"
    assert_equal 2, decoder.frames_completed, "both frames completed across drains"
    # Draining after the boundary is safe and needs input again.
    tail_result = decoder.feed(Bytes.empty, Bytes.new(8))
    assert tail_result.needs_input?, "post-boundary empty feed needs input, got #{tail_result.status}"
  end

  it "crosses frame boundaries at every split offset of the boundary region" do
    first = Zstd.compress(bytes_of("split boundary first frame"))
    second = Zstd.compress(mf_word_payload(800, 2551_u64), level: 9)
    stream = first + second
    expected = Zstd.decompress(stream)
    boundary = first.size
    ((boundary - 6)..(boundary + 6)).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      mf_feed_all(decoder, stream[0, split], 11, collected)
      mf_feed_all(decoder, stream[split, stream.size - split], 11, collected)
      loop do
        buffer = Bytes.new(11)
        result = decoder.finished? ? decoder.finish(buffer) : mf_drain_or_finish(decoder, buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        break if decoder.finished?
        flunk "no finish progress at split #{split}" if result.needs_input? && result.output_produced == 0 && decoder.pending_output_size == 0
      end
      assert_equal expected, collected.to_slice, "boundary split #{split}"
      assert_equal 2, decoder.frames_completed, "frames at split #{split}"
    end
  end

  it "verifies each frame checksum independently across frames" do
    good = Zstd.compress(bytes_of("checksummed first frame"))
    bad_frame = Zstd.compress(bytes_of("checksummed second frame"))
    corrupted = bad_frame.dup
    corrupted[corrupted.size - 1] = (corrupted[corrupted.size - 1] ^ 0xFF_u8)
    stream = good + corrupted
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(stream) }
    decoder = Zstd::StreamingDecoder.new
    error = assert_raises(Zstd::CorruptionError) do
      mf_decode(stream, 4096, 64)
    end
    assert error.message.to_s.includes?("checksum"), "checksum error named: #{error.message}"
    _ = decoder
    # With verification disabled the same stream decodes fully.
    actual = mf_decode(stream, 4096, 64, verify_checksum: false)
    assert_equal bytes_of("checksummed first framechecksummed second frame"), actual,
      "verify_checksum false still consumes checksum bytes identically"
  end

  it "enforces max_size cumulatively across concatenated frames" do
    first = Zstd.compress(bytes_of("0123456789"))
    second = Zstd.compress(bytes_of("x"))
    stream = first + second
    assert_equal bytes_of("0123456789x"), Zstd.decompress(stream, max_size: 11)
    assert_raises(Zstd::LimitError) { Zstd.decompress(stream, max_size: 10) }
    assert_raises(Zstd::LimitError) { mf_decode(stream, 4096, 64, max_size: 10) }
    actual = mf_decode(stream, 3, 4, max_size: 11)
    assert_equal bytes_of("0123456789x"), actual, "exact cumulative budget succeeds"
  end

  it "decompress_chunk reassembles a multi-frame stream fed in pieces" do
    parts = [bytes_of("chunk api first "), Bytes.empty, mf_word_payload(1_500, 2561_u64)]
    stream = mf_concat(parts.map { |part| Zstd.compress(part) })
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    while offset < stream.size
      piece = stream[offset, Math.min(17, stream.size - offset)]
      collected.write(decoder.decompress_chunk(piece, max_output: 5))
      offset += piece.size
    end
    loop do
      buffer = Bytes.new(5)
      result = decoder.finished? ? decoder.finish(buffer) : mf_drain_or_finish(decoder, buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      flunk "decompress_chunk finish stalled" if result.needs_input? && result.output_produced == 0 && decoder.pending_output_size == 0
    end
    assert_equal mf_concat(parts), collected.to_slice, "decompress_chunk multi-frame output"
    assert_equal 3, decoder.frames_completed, "decompress_chunk counts every frame"
  end
end

describe "streaming multiframe skippable frames" do
  it "accepts the skippable magic range boundaries and rejects neighbours" do
    payload = bytes_of("boundary payload")
    [0x184D2A50_u32, 0x184D2A5F_u32, 0x184D2A55_u32].each do |magic|
      skipped = mf_skippable(magic, payload)
      standard = Zstd.compress(bytes_of("after boundary skippable"))
      stream = skipped + standard
      actual = mf_decode(stream, 3, 7)
      assert_equal bytes_of("after boundary skippable"), actual,
        "magic 0x#{magic.to_s(16)} skipped"
      assert Zstd.skippable_frame?(magic), "magic 0x#{magic.to_s(16)} is skippable"
    end
    [0x184D2A4F_u32, 0x184D2A60_u32].each do |magic|
      assert_raises(Zstd::CorruptionError) { Zstd.decompress(mf_skippable(magic, payload)) }
      assert_raises(Zstd::CorruptionError) { mf_decode(mf_skippable(magic, payload), 4096, 64) }
    end
  end

  it "skips an empty-payload skippable frame at boundary magics" do
    [0x184D2A50_u32, 0x184D2A5F_u32].each do |magic|
      skipped = mf_skippable(magic, Bytes.empty)
      assert_equal 8, skipped.size, "empty skippable frame is magic plus zero size"
      stream = skipped + Zstd.compress(bytes_of("kept"))
      MF_INPUT_CHUNKS.each do |chunk|
        actual = mf_decode(stream, chunk, 2)
        assert_equal bytes_of("kept"), actual, "empty skip magic #{magic.to_s(16)} chunk #{chunk}"
      end
    end
  end

  it "splits a skippable frame at every byte of the surrounding stream" do
    first = Zstd.compress(bytes_of("before the skipped frame"))
    skipped = mf_skippable(0x184D2A53_u32, bytes_of("payload that must never appear"))
    last = Zstd.compress(bytes_of("after the skipped frame"))
    stream = first + skipped + last
    expected = bytes_of("before the skipped frameafter the skipped frame")
    assert_equal expected, Zstd.decompress(stream), "Decoder baseline skips payload"
    skipped_start = first.size
    skipped_end = skipped_start + skipped.size
    (0..stream.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      mf_feed_all(decoder, stream[0, split], 6, collected)
      mf_drain(decoder, 6, collected)
      if split >= skipped_start + 4 && split < skipped_start + 8
        assert_equal Zstd::StreamingDecoder::ParserState::SkippableSize, decoder.parser_state,
          "skippable size state at split #{split}"
        assert_nil decoder.frame_info, "no standard frame info inside skippable at split #{split}"
      elsif split >= skipped_start + 8 && split < skipped_end
        assert_equal Zstd::StreamingDecoder::ParserState::SkippablePayload, decoder.parser_state,
          "skippable payload state at split #{split}"
        assert_nil decoder.frame_info, "no standard frame info inside skippable at split #{split}"
      end
      mf_feed_all(decoder, stream[split, stream.size - split], 6, collected)
      loop do
        buffer = Bytes.new(6)
        result = decoder.finished? ? decoder.finish(buffer) : mf_drain_or_finish(decoder, buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        break if decoder.finished?
        flunk "no finish progress at split #{split}" if result.needs_input? && result.output_produced == 0 && decoder.pending_output_size == 0
      end
      assert_equal expected, collected.to_slice, "split #{split}"
      assert_equal 3, decoder.frames_completed, "frames at split #{split}"
      refute collected.to_slice.includes?(bytes_of("payload that must never appear")), "payload leaked at split #{split}"
    end
  end

  it "skips leading between and trailing skippable frames in every position" do
    first = Zstd.compress(bytes_of("one"))
    second = Zstd.compress(bytes_of("two"))
    skip = mf_skippable(0x184D2A50_u32, bytes_of("SKIP"))
    empty_skip = mf_skippable(0x184D2A5F_u32, Bytes.empty)
    streams = [
      {skip + first + second, bytes_of("onetwo")},
      {first + skip + second, bytes_of("onetwo")},
      {first + second + skip, bytes_of("onetwo")},
      {skip + skip + first + empty_skip + second + skip + skip, bytes_of("onetwo")},
    ]
    streams.each_with_index do |(stream, expected), index|
      assert_equal expected, Zstd.decompress(stream), "Decoder baseline position #{index}"
      MF_INPUT_CHUNKS.each do |chunk|
        actual = mf_decode(stream, chunk, 3)
        assert_equal expected, actual, "position #{index} chunk #{chunk}"
      end
    end
  end

  it "handles a skippable frame followed by a standard frame in one chunk" do
    skipped = mf_skippable(0x184D2A5E_u32, bytes_of("one chunk skip"))
    standard_part = mf_word_payload(1_200, 2571_u64)
    standard = Zstd.compress(standard_part)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    buffer = Bytes.new(4096)
    result = decoder.feed(skipped + standard, buffer)
    collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
    assert_equal skipped.size + standard.size, result.input_consumed,
      "one feed consumes skippable plus standard frame"
    assert result.frame_complete?, "standard frame completes in same chunk, got #{result.status}"
    assert_equal 2, decoder.frames_completed, "skippable and standard both counted"
    assert_equal standard_part, collected.to_slice, "skipped payload not emitted"
  end

  it "finishes a skippable-only stream with empty output" do
    stream = mf_skippable(0x184D2A50_u32, bytes_of("only skippable")) +
             mf_skippable(0x184D2A5F_u32, Bytes.empty)
    assert_equal Bytes.empty, Zstd.decompress(stream), "Decoder baseline skippable-only"
    MF_INPUT_CHUNKS.each do |chunk|
      actual = mf_decode(stream, chunk, 4)
      assert_equal Bytes.empty, actual, "skippable-only chunk #{chunk}"
    end
    # finish and end_input both accept it as a clean boundary (never
    # OpenEnded: no standard frame was ever opened).
    [true, false].each do |use_end_input|
      decoder = Zstd::StreamingDecoder.new
      decoder.feed(stream, Bytes.new(16))
      buffer = Bytes.new(16)
      result = use_end_input ? decoder.end_input(buffer) : decoder.finish(buffer)
      assert result.frame_complete?, "skippable-only #{use_end_input ? "end_input" : "finish"} completes, got #{result.status}"
      assert decoder.finished?, "skippable-only finished"
      refute decoder.open_ended?, "skippable-only is not open-ended"
      assert_equal 2, decoder.frames_completed, "both skippable frames counted"
    end
  end

  it "skips a 100 KiB skippable payload with tiny chunks and buffers" do
    payload = random_bytes(100_000, 2581_u64)
    skipped = mf_skippable(0x184D2A51_u32, payload)
    standard = Zstd.compress(bytes_of("after the big skip"))
    stream = skipped + standard + skipped
    expected = bytes_of("after the big skip")
    actual = mf_decode(stream, 1_024, 7)
    assert_equal expected, actual, "100 KiB skippable payload skipped"
    actual = mf_decode(stream, 16_383, 4096)
    assert_equal expected, actual, "100 KiB skippable payload skipped at 16383 chunks"
  end

  it "does not emit skippable payload bytes that look like frames" do
    # Payload deliberately embeds a standard-frame magic and text; it
    # must be consumed by length, never parsed or emitted.
    inner = Zstd.compress(bytes_of("inner frame text"))
    payload = inner + bytes_of("trailing payload bytes")
    skipped = mf_skippable(0x184D2A5F_u32, payload)
    stream = skipped + Zstd.compress(bytes_of("real frame"))
    actual = mf_decode(stream, 2, 5)
    assert_equal bytes_of("real frame"), actual, "frame-like skippable payload stays skipped"
  end

  it "rejects a truncated trailing skippable frame at finish and end_input" do
    first = Zstd.compress(bytes_of("complete before truncated skip"))
    skipped = mf_skippable(0x184D2A50_u32, bytes_of("never fully arrives"))
    stream = first + skipped
    [first.size + 2, first.size + 5, first.size + 8, stream.size - 1].each do |cut|
      [true, false].each do |use_end_input|
        decoder = Zstd::StreamingDecoder.new
        collected = IO::Memory.new
        mf_feed_all(decoder, stream[0, cut], 32, collected)
        assert_equal bytes_of("complete before truncated skip"), collected.to_slice,
          "complete frame output survives cut #{cut}"
        error = assert_raises(Zstd::CorruptionError) do
          buffer = Bytes.new(32)
          use_end_input ? decoder.end_input(buffer) : decoder.finish(buffer)
        end
        assert(error.message.to_s.includes?("skippable") || error.message.to_s.includes?("truncated"),
          "truncation named at cut #{cut}: #{error.message}")
      end
    end
  end
end

describe "streaming multiframe per-frame state reset" do
  it "resets repeat offsets history and tables between independent frames" do
    # First frame is large, multi-block and match-heavy: it builds up
    # repeat offsets, Huffman/FSE tables, and a long history in the
    # decoder. The second frame is independently encoded and must
    # decode from pristine per-frame state; both the one-shot Decoder
    # and an independent single-frame streaming decode must agree.
    first_part = mf_word_payload(300_000, 2591_u64)
    first = Zstd.compress(first_part, level: 19, checksum: true)
    second_part = bytes_of("independent second frame with its own repeats " * 40)
    second = Zstd.compress(second_part, level: 3, checksum: false)
    stream = first + second
    expected = Zstd.decompress(stream)
    assert_equal first_part + second_part, expected, "Decoder baseline independent frames"
    actual = mf_decode(stream, 16_383, 4096)
    assert_equal expected, actual, "streaming concatenated independent frames"
    second_alone = mf_decode(second, 7, 64)
    assert_equal second_part, second_alone, "second frame alone"
    assert_equal second_alone, actual[first_part.size, second_part.size],
      "second frame output identical after a stateful first frame"
  end

  it "resets checksum and FCS state when checksum flags differ between frames" do
    first_part = mf_word_payload(2_000, 2592_u64)
    second_part = mf_word_payload(2_000, 2593_u64)
    checksummed = Zstd.compress(first_part, checksum: true)
    plain = Zstd.compress(second_part, checksum: false)
    assert Zstd.frame_info(checksummed).content_checksum?, "first frame checksummed"
    refute Zstd.frame_info(plain).content_checksum?, "second frame unchecksummed"
    headers = [Zstd.frame_info(checksummed).frame_content_size,
               Zstd.frame_info(plain).frame_content_size]
    assert_equal [first_part.size.to_u64, second_part.size.to_u64], headers, "independent FCS values"
    stream = checksummed + plain
    actual = mf_decode(stream, 13, 29)
    assert_equal first_part + second_part, actual, "mixed checksum flags decode independently"
    # And in the reverse order.
    actual = mf_decode(plain + checksummed, 13, 29)
    assert_equal second_part + first_part, actual, "reverse checksum order decodes independently"
  end

  it "clears history and current-frame counters at each frame boundary" do
    first_part = ("history reset pattern " * 400).to_slice.dup
    first = Zstd.compress(first_part)
    second_part = bytes_of("second frame after history reset")
    second = Zstd.compress(second_part)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    # Feed the first frame in two pieces; after its header the frame
    # is current, and after completion everything resets.
    halfway = first.size / 2
    header_size = Zstd.frame_info(first).header_size
    mf_feed_all(decoder, first[0, header_size + 3], 64, collected)
    assert decoder.current_frame?, "first frame current after its header"
    assert_equal Zstd.frame_info(first).window_size, decoder.current_window_size,
      "window exposed mid-frame"
    mf_feed_all(decoder, first[header_size + 3, first.size - header_size - 3], 64, collected)
    mf_drain(decoder, 64, collected)
    assert_equal first_part, collected.to_slice, "first frame output before reset assertions"
    assert_equal 0, decoder.history_size, "history cleared at boundary"
    assert_equal 0_u64, decoder.current_window_size, "window cleared at boundary"
    assert_equal 0_u64, decoder.current_frame_decoded, "decoded counter cleared at boundary"
    assert_nil decoder.frame_info, "frame info cleared at boundary"
    refute decoder.current_frame?, "no current frame at boundary"
    assert_equal first_part.size.to_u64, decoder.total_produced, "stream total survives the reset"
    # Second frame exposes its own header independently.
    mf_feed_all(decoder, second[0, Zstd.frame_info(second).header_size], 64, collected)
    assert decoder.current_frame?, "second frame current after its header"
    assert_equal Zstd.frame_info(second).window_size, decoder.current_window_size,
      "second frame window replaces the first"
    assert_equal second_part.size.to_u64, decoder.frame_info.try(&.content_size),
      "second frame content size replaces the first"
    mf_feed_all(decoder, second[Zstd.frame_info(second).header_size,
      second.size - Zstd.frame_info(second).header_size], 64, collected)
    mf_drain(decoder, 64, collected)
    assert_equal first_part + second_part, collected.to_slice, "both frames after reset walk"
    _ = halfway
  end

  it "does not leak matches across frames for independent encodings" do
    # The second frame's matches are all internal to itself; if the
    # decoder leaked the first frame's history, an independent decode
    # would still agree only because the bytes coincide -- so also
    # decode the concatenation with the complete Decoder and require
    # byte equality with an independently encoded second frame whose
    # plaintext shares long substrings with the first frame.
    first_part = bytes_of("shared substring source " * 200)
    second_part = bytes_of("shared substring source " * 200)
    first = Zstd.compress(first_part)
    second = Zstd.compress(second_part)
    stream = first + second
    actual = mf_decode(stream, 4095, 4096)
    assert_equal Zstd.decompress(stream), actual, "identical plaintext frames decode identically"
    assert_equal first_part + second_part, actual, "no cross-frame history in output"
    assert_equal 2, actual.size / first_part.size, "two copies emitted"
  end
end

describe "streaming multiframe open frame versus complete frames" do
  it "reports OpenEnded for a flush-only open frame via end_input" do
    data = mf_word_payload(4_000, 2601_u64)
    open_bytes = mf_open_frame(data, output_size: 31)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, open_bytes, 17, collected)
    mf_drain(decoder, 17, collected)
    assert_equal data, collected.to_slice, "open frame decodes incrementally"
    assert_equal Zstd::StreamingDecoder::ParserState::BlockHeader, decoder.parser_state,
      "open frame rests at a block boundary awaiting more blocks"
    result = decoder.end_input(Bytes.new(16))
    assert result.open_ended?, "end_input reports OpenEnded, got #{result.status}"
    assert decoder.open_ended?, "decoder records the open end"
    assert decoder.finished?, "decoder finished after open end"
    assert_equal data, collected.to_slice, "open frame output complete"
  end

  it "rejects the same open frame under strict finish" do
    data = bytes_of("open frame strict finish payload " * 30)
    open_bytes = mf_open_frame(data, output_size: 64)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, open_bytes, 64, collected)
    mf_drain(decoder, 64, collected)
    assert_equal data, collected.to_slice, "open frame output before strict finish"
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(16)) }
  end

  it "treats a complete frame followed by a new frame as FrameComplete not OpenEnded" do
    first = Zstd.compress(bytes_of("complete first frame"))
    second = Zstd.compress(bytes_of("complete second frame"))
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, first + second, 4096, collected)
    mf_drain(decoder, 4096, collected)
    assert_equal bytes_of("complete first framecomplete second frame"), collected.to_slice
    result = decoder.end_input(Bytes.new(16))
    assert result.frame_complete?, "two complete frames end FrameComplete, got #{result.status}"
    refute decoder.open_ended?, "complete frames are never open-ended"
    assert decoder.finished?, "decoder finished"
    assert_equal 2, decoder.frames_completed, "both complete frames counted"
    # Repeating end_input (and finish) after the successful end returns
    # the same terminal status with no counts.
    again = decoder.end_input(Bytes.new(16))
    assert again.frame_complete?, "repeated end_input stays FrameComplete"
    assert_equal 0, again.output_produced, "repeated end_input produces nothing"
    strict = decoder.finish(Bytes.new(16))
    assert strict.frame_complete?, "finish after end_input reports FrameComplete"
    refute decoder.open_ended?, "still not open-ended after finish"
  end

  it "treats a complete frame then a header-only open frame as OpenEnded" do
    first_part = bytes_of("complete frame before open tail")
    first = Zstd.compress(first_part)
    # Header slice of a real frame: a parsed frame with no blocks yet
    # is an accepted open end (see end_input docs).
    tail_frame = Zstd.compress(bytes_of("open tail frame payload"))
    header_size = Zstd.frame_info(tail_frame).header_size
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, first + tail_frame[0, header_size], 128, collected)
    mf_drain(decoder, 128, collected)
    assert_equal first_part, collected.to_slice, "only the complete frame produced output"
    assert decoder.current_frame?, "header-only tail frame is current"
    result = decoder.end_input(Bytes.new(16))
    assert result.open_ended?, "header-only open tail ends OpenEnded, got #{result.status}"
    assert_equal 1, decoder.frames_completed, "only the complete frame counted"
  end

  it "ends a complete frame plus a full open frame as OpenEnded with both outputs" do
    first_part = bytes_of("leading complete frame ")
    first = Zstd.compress(first_part)
    open_data = mf_word_payload(3_000, 2611_u64)
    open_bytes = mf_open_frame(open_data, output_size: 47)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, first + open_bytes, 13, collected)
    mf_drain(decoder, 13, collected)
    assert_equal first_part + open_data, collected.to_slice, "complete plus open output"
    result = decoder.end_input(Bytes.new(16))
    assert result.open_ended?, "trailing open frame makes the end OpenEnded, got #{result.status}"
    assert_equal 1, decoder.frames_completed, "only the complete frame counted as completed"
  end

  it "refuses new frame bytes after an open end until reset" do
    open_data = bytes_of("open then attempt to continue " * 20)
    open_bytes = mf_open_frame(open_data, output_size: 64)
    complete = Zstd.compress(bytes_of("must not append after open end"))
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, open_bytes, 64, collected)
    mf_drain(decoder, 64, collected)
    result = decoder.end_input(Bytes.new(16))
    assert result.open_ended?, "open stream ends OpenEnded"
    # Feeding more bytes (a would-be next frame) is refused: the open
    # frame has no final block, so there is no frame boundary to
    # continue from without reset.
    assert_raises(Zstd::Error) { decoder.feed(complete, Bytes.new(64)) }
    assert_raises(Zstd::Error) { decoder.next_output(Bytes.new(64)) }
    again = decoder.end_input(Bytes.new(16))
    assert again.open_ended?, "repeated end_input after open end stays OpenEnded"
    decoder.reset
    refute decoder.finished?, "reset clears finished"
    refute decoder.open_ended?, "reset clears open-ended"
    assert_equal 0, decoder.frames_completed, "reset clears frame count"
    buffer = Bytes.new(256)
    reused = decoder.feed(complete, buffer)
    assert reused.frame_complete?, "reused decoder completes a fresh frame"
    assert_equal bytes_of("must not append after open end"),
      buffer[0, reused.output_produced].dup, "fresh frame after reset"
  end

  it "rejects bytes appended directly after an open frame without end_input" do
    # An open frame never writes a final block, so concatenating a
    # standard frame's bytes directly after it is not a frame
    # boundary: the bytes are read as further blocks of the open
    # frame and (for this encoder output) fail block validation.
    # The only supported continuation is end_input (OpenEnded) or
    # continuing the same open frame with more of its own blocks.
    open_data = mf_word_payload(2_000, 2621_u64)
    open_bytes = mf_open_frame(open_data, output_size: 128)
    complete = Zstd.compress(bytes_of("appended complete frame"))
    combined = open_bytes + complete
    assert_raises(Zstd::CorruptionError) do
      mf_decode(combined, 4096, 4096)
    end
    # Sanity: each part alone is fine (the open part via end_input).
    decoder = Zstd::StreamingDecoder.new
    open_collected = IO::Memory.new
    mf_feed_all(decoder, open_bytes, 128, open_collected)
    mf_drain(decoder, 128, open_collected)
    assert_equal open_data, open_collected.to_slice, "open part alone decodes"
    assert decoder.end_input(Bytes.new(16)).open_ended?, "open part alone ends open"
    complete_alone = mf_decode(complete, 128, 64)
    assert_equal bytes_of("appended complete frame"), complete_alone, "complete part alone decodes"
  end

  it "keeps a trailing skippable frame from looking open-ended" do
    first = Zstd.compress(bytes_of("frame before trailing skip"))
    skipped = mf_skippable(0x184D2A5F_u32, bytes_of("trailing skip payload"))
    stream = first + skipped
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    mf_feed_all(decoder, stream, 4096, collected)
    mf_drain(decoder, 4096, collected)
    assert_equal bytes_of("frame before trailing skip"), collected.to_slice
    result = decoder.end_input(Bytes.new(16))
    assert result.frame_complete?, "complete frame plus trailing skippable ends complete, got #{result.status}"
    refute decoder.open_ended?, "trailing skippable is not an open frame"
    assert_equal 2, decoder.frames_completed, "standard plus skippable counted"
  end

  it "rejects end_input and finish on a partial next frame after a complete frame" do
    first = Zstd.compress(bytes_of("complete then partial"))
    second = Zstd.compress(bytes_of("partial second frame payload"))
    [3, 5].each do |cut|
      [true, false].each do |use_end_input|
        decoder = Zstd::StreamingDecoder.new
        collected = IO::Memory.new
        mf_feed_all(decoder, first + second[0, cut], 128, collected)
        mf_drain(decoder, 128, collected)
        assert_equal bytes_of("complete then partial"), collected.to_slice,
          "first frame intact at cut #{cut}"
        assert_raises(Zstd::CorruptionError) do
          buffer = Bytes.new(16)
          use_end_input ? decoder.end_input(buffer) : decoder.finish(buffer)
        end
      end
    end
  end
end

describe "streaming multiframe CLI concatenation" do
  it "decodes concatenated CLI frames matching Decoder" do
    skip "zstd CLI not installed" unless zstd_cli
    parts = [mf_word_payload(6_000, 2631_u64), random_bytes(3_000, 2632_u64),
             Bytes.empty, bytes_of("cli tail frame")]
    frames = parts.map { |part| zstd_cli_compress(part) }
    stream = mf_concat(frames)
    expected = Zstd.decompress(stream)
    assert_equal mf_concat(parts), expected, "Decoder baseline for CLI concatenation"
    MF_INPUT_CHUNKS.each do |chunk|
      actual = mf_decode(stream, chunk, 7)
      assert_equal expected, actual, "CLI concatenation chunk #{chunk}"
    end
  end

  it "decodes CLI frames at level 19 followed by default-level frames" do
    skip "zstd CLI not installed" unless zstd_cli
    strong_part = mf_word_payload(30_000, 2641_u64)
    plain_part = mf_word_payload(5_000, 2642_u64)
    strong = zstd_cli_compress(strong_part, ["-19"])
    plain = zstd_cli_compress(plain_part, ["-1", "--no-check"])
    assert mf_block_types(strong).includes?(2_u8), "CLI level 19 should carry compressed blocks"
    stream = strong + plain
    expected = Zstd.decompress(stream)
    assert_equal strong_part + plain_part, expected, "Decoder baseline CLI levels"
    actual = mf_decode(stream, 4095, 4096)
    assert_equal expected, actual, "CLI level-19 then level-1 frames"
    actual = mf_decode(stream, 1, 1)
    assert_equal expected, actual, "CLI levels byte-at-a-time"
  end

  it "skips CLI-produced stream with an interleaved skippable frame" do
    skip "zstd CLI not installed" unless zstd_cli
    first = zstd_cli_compress(bytes_of("cli frame one"))
    second = zstd_cli_compress(bytes_of("cli frame two"))
    skipped = mf_skippable(0x184D2A50_u32, bytes_of("interop skip"))
    stream = first + skipped + second
    actual = mf_decode(stream, 2, 7)
    assert_equal bytes_of("cli frame onecli frame two"), actual, "CLI frames around a skippable frame"
  end
end
