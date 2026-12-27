require "./spec_helper"
require "../src/zstd/streaming_encoder"
require "../src/zstd/streaming_decoder"
require "../src/zstd/libzstd_compat"

# openrsync-style wire tests (issue #16).
#
# openrsync keeps one persistent compression context for a whole
# transfer: it feeds file contents in chunks of at most
# MAX_DATA_COUNT (16,383) bytes, flushes after every file so the
# receiver can consume that file's data immediately, and never sends
# an end-of-frame marker -- the frame stays open (`Last_Block = 0`
# blocks only) until the transfer ends. The receiver keeps one
# persistent decoder across all files and only learns the stream is
# over when the connection closes. These specs pin that contract
# against the pure-Crystal `StreamingEncoder`/`StreamingDecoder` and
# the libzstd-shaped `LibZstd` adapter: shared contexts are reused
# across files (no per-file reset), compressed output is re-chunked
# arbitrarily (down to 1 byte) for the decoder, backpressure is
# forced with tiny output caps, and every file must round-trip
# byte-for-byte, in order, including empty/reference-only files.
module OpenrsyncWireSpecHelpers
  MAX_DATA_COUNT = 16_383

  # Deterministic incompressible payload (`Random.new(seed)`).
  def wire_random(size : Int32, seed : UInt64) : Bytes
    rng = Random.new(seed)
    Bytes.new(size) { rng.rand(256).to_u8 }
  end

  # Deterministic highly-compressible payload: a short period repeated
  # far past any window used here, so cross-file matches are possible.
  def wire_periodic(size : Int32, period : Int32 = 64) : Bytes
    Bytes.new(size) { |i| ((i % period) & 0xFF).to_u8 }
  end

  # Deterministic semi-compressible payload from a small alphabet.
  def wire_small_alphabet(size : Int32, seed : UInt64) : Bytes
    rng = Random.new(seed)
    alphabet = "abcdefgh".to_slice
    Bytes.new(size) { alphabet[rng.rand(8)] }
  end

  # Feeds `data` through `encoder` in slices of at most `input_chunk`,
  # draining into `output_cap`-byte buffers and appending every
  # produced byte to `wire`. Returns the wire bytes this call added.
  # Fails loudly on any stall so a dropped/duplicate byte cannot hide
  # behind a silently short stream.
  def wire_feed_all(encoder : Zstd::StreamingEncoder, data : Bytes,
                    input_chunk : Int32, output_cap : Int32,
                    wire : IO::Memory) : Bytes
    start = wire.size
    offset = 0
    while offset < data.size
      take = Math.min(input_chunk, data.size - offset)
      chunk = data[offset, take]
      consumed = 0
      while consumed < chunk.size
        buffer = Bytes.new(output_cap)
        result = encoder.feed(chunk[consumed, chunk.size - consumed], buffer)
        assert_equal result.input_consumed, result.resume_input_offset,
          "feed resume cursor equals consumed"
        assert result.output_written <= output_cap, "feed respects output cap"
        wire.write(buffer[0, result.output_written]) if result.output_written > 0
        consumed += result.input_consumed
        if result.input_consumed == 0 && result.output_written == 0
          flunk "encoder feed stalled (offset #{offset + consumed})"
        end
      end
      offset += take
    end
    # A feed never leaves output pending once its input is drained,
    # but drain defensively so `wire` is always at a block boundary
    # before a flush.
    loop do
      buffer = Bytes.new(output_cap)
      result = encoder.feed(Bytes.empty, buffer)
      wire.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "encoder drain stalled" if result.output_written == 0
    end
    assert_equal 0, encoder.pending_output_size, "no pending output after feed"
    wire.to_slice[start, wire.size - start].dup
  end

  # Flushes `encoder` (the openrsync per-file boundary) into
  # `output_cap`-byte buffers, appending to `wire`. Returns the wire
  # bytes this flush added (empty when there was nothing pending).
  def wire_flush_all(encoder : Zstd::StreamingEncoder, output_cap : Int32,
                     wire : IO::Memory) : Bytes
    start = wire.size
    loop do
      buffer = Bytes.new(output_cap)
      result = encoder.flush(buffer)
      assert_equal 0, result.input_consumed, "flush consumes no input"
      assert_equal 0, result.resume_input_offset, "flush resume cursor is zero"
      assert result.output_written <= output_cap, "flush respects output cap"
      wire.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "encoder flush stalled" if result.output_written == 0
    end
    assert_equal 0, encoder.pending_output_size, "no pending output after flush"
    assert_equal 0, encoder.pending_input_size, "no pending input after flush"
    wire.to_slice[start, wire.size - start].dup
  end

  # Finishes `encoder`'s frame into `wire`; returns the added bytes.
  def wire_finish_all(encoder : Zstd::StreamingEncoder, output_cap : Int32,
                      wire : IO::Memory) : Bytes
    start = wire.size
    loop do
      buffer = Bytes.new(output_cap)
      result = encoder.finish(buffer)
      assert_equal 0, result.resume_input_offset, "finish resume cursor is zero"
      assert result.output_written <= output_cap, "finish respects output cap"
      wire.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "encoder finish stalled" if result.output_written == 0
    end
    wire.to_slice[start, wire.size - start].dup
  end

  # Closes `encoder` (open end: flush + seal, no final block/checksum)
  # into `wire`; returns the added bytes.
  def wire_close_encoder(encoder : Zstd::StreamingEncoder, output_cap : Int32,
                         wire : IO::Memory) : Bytes
    start = wire.size
    loop do
      buffer = Bytes.new(output_cap)
      result = encoder.close(buffer)
      assert_equal 0, result.resume_input_offset, "close resume cursor is zero"
      assert result.output_written <= output_cap, "close respects output cap"
      wire.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.closed? || result.frame_complete?
      flunk "encoder close stalled" if result.output_written == 0
    end
    assert encoder.closed?, "encoder sealed after close"
    wire.to_slice[start, wire.size - start].dup
  end

  # Feeds one compressed slice through `decoder` in `input_chunk`
  # pieces into `output_cap`-byte buffers, draining pending output
  # before returning. Returns the decoded bytes this slice produced.
  def wire_decode_slice(decoder : Zstd::StreamingDecoder, slice : Bytes,
                        input_chunk : Int32, output_cap : Int32) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < slice.size
      take = Math.min(input_chunk, slice.size - offset)
      chunk = slice[offset, take]
      consumed = 0
      while consumed < chunk.size
        buffer = Bytes.new(output_cap)
        result = decoder.feed(chunk[consumed, chunk.size - consumed], buffer)
        assert result.output_produced <= output_cap, "decode respects output cap"
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        consumed += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "decoder stalled (offset #{offset + consumed})"
        end
      end
      offset += take
    end
    # Drain whatever the last blocks produced before the next slice.
    while decoder.pending_output_size > 0
      buffer = Bytes.new(output_cap)
      result = decoder.next_output(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      flunk "decoder drain stalled" if result.output_produced == 0
    end
    collected.to_slice.dup
  end

  # Ends decoder input (`end_input` by default, strict `finish` when
  # `strict`), draining into `output_cap`-byte buffers. Returns the
  # terminal result plus any bytes it produced, as {result, bytes}.
  def wire_end_decoder(decoder : Zstd::StreamingDecoder, output_cap : Int32,
                       strict : Bool = false) : {Zstd::StreamingDecoder::Result, Bytes}
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(output_cap)
      result = strict ? decoder.finish(buffer) : decoder.end_input(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      return {result, collected.to_slice.dup} unless result.output_full?
      flunk "decoder end stalled" if result.output_produced == 0
    end
  end

  # Splits `data` into consecutive slices of `size` bytes (the last
  # slice may be short); used to re-chunk a wire stream arbitrarily.
  def wire_slices(data : Bytes, size : Int32) : Array(Bytes)
    result = [] of Bytes
    offset = 0
    while offset < data.size
      take = Math.min(size, data.size - offset)
      result << data[offset, take].dup
      offset += take
    end
    result
  end

  def wire_concat(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end

  def wire_total_size(parts : Array(Bytes)) : Int32
    parts.sum(&.size)
  end

  def wire_magic_count(data : Bytes) : Int32
    return 0 if data.size < 4
    count = 0
    (0..data.size - 4).each do |i|
      count += 1 if Zstd.read_u32_le(data, i) == Zstd::MAGIC
    end
    count
  end

  # Block headers {last?, type, size} of a complete frame, parsed
  # with public helpers only. Only for finished (final-block) frames.
  def wire_block_headers(frame : Bytes) : Array({Bool, UInt8, Int32})
    headers = [] of {Bool, UInt8, Int32}
    pos = Zstd.frame_info(frame).header_size
    loop do
      value = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (value & 1_u32) != 0
      btype = ((value >> 1) & 3_u32).to_u8
      size = (value >> 3).to_i32
      headers << {last, btype, size}
      pos += btype == 1_u8 ? 1 : size
      break if last
    end
    headers
  end

  # Block headers of a possibly open (never-finalized) frame prefix.
  def wire_prefix_block_headers(prefix : Bytes) : Array({Bool, UInt8, Int32})
    headers = [] of {Bool, UInt8, Int32}
    pos = Zstd.frame_info(prefix).header_size
    while pos + 3 <= prefix.size
      value = Zstd.read_u24_le(prefix, pos)
      pos += 3
      last = (value & 1_u32) != 0
      btype = ((value >> 1) & 3_u32).to_u8
      size = (value >> 3).to_i32
      headers << {last, btype, size}
      pos += btype == 1_u8 ? 1 : size
      break if last || pos > prefix.size
    end
    headers
  end
end

class Minitest::Spec
  include OpenrsyncWireSpecHelpers
end

describe "openrsync wire shared encoder flush boundaries finished frame" do
  it "roundtrips many files through one encoder flushed after each file" do
    # One persistent encoder, one frame, flush after each "file";
    # the decoder is also persistent and only sees the finished
    # frame afterwards. Empty files contribute no blocks.
    files = [
      bytes_of("alpha file contents " * 40),
      Bytes.empty,
      wire_random(5_000, 11_u64),
      bytes_of("x"),
      wire_periodic(20_000),
      Bytes.empty,
      bytes_of("omega tail"),
    ]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    wire_slices_per_file = [] of Bytes
    files.each_with_index do |file, index|
      start = wire_io.size
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      added = wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
      wire_slices_per_file << wire_io.to_slice[start, wire_io.size - start].dup
      refute encoder.finished?, "shared encoder stays open after file #{index}"
      refute encoder.closed?, "shared encoder not closed after file #{index}"
      assert_equal wire_total_size(files[0..index]), encoder.total_input_size.to_i,
        "encoder total input after file #{index}"
      if file.empty?
        assert_equal 0, added.size, "empty file #{index} flush adds no bytes"
      else
        assert added.size > 0, "non-empty file #{index} flush emits bytes"
      end
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    assert encoder.finished?, "encoder finished at transfer end"
    wire = wire_io.to_slice.dup

    # Exactly one frame: one magic, at the very start.
    assert_equal 1, wire_magic_count(wire), "shared encoder emits a single frame"
    assert_equal Zstd::MAGIC, Zstd.read_u32_le(wire, 0), "frame magic at offset 0"

    # Decode the whole finished frame through a fresh persistent
    # decoder, re-chunked at 1,000 bytes in and 97 bytes out.
    decoder = Zstd::StreamingDecoder.new
    decoded = wire_decode_slice(decoder, wire, 1_000, 97)
    assert_equal wire_concat(files), decoded, "finished-frame roundtrip"
    result, tail = wire_end_decoder(decoder, 97, strict: true)
    assert result.frame_complete?, "strict finish completes finished frame"
    refute decoder.open_ended?, "finished frame is not open-ended"
    assert_equal Bytes.empty, tail, "no bytes left after finish"

    # And through the one-shot decoder for good measure.
    assert_equal wire_concat(files), Zstd.decompress(wire), "one-shot decode of shared frame"
  end

  it "preserves per-file boundaries when decoded incrementally between files" do
    # The openrsync receiver pattern: after each file's flush bytes
    # arrive, that file's plaintext is already fully decodable from
    # the same persistent decoder -- no waiting for later files.
    files = [
      wire_periodic(3_000),
      Bytes.empty,
      bytes_of("second file\n" * 120),
      wire_random(1_234, 23_u64),
    ]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    decoder = Zstd::StreamingDecoder.new
    wire_io = IO::Memory.new
    files.each_with_index do |file, index|
      start = wire_io.size
      wire_feed_all(encoder, file, MAX_DATA_COUNT, 4_096, wire_io)
      wire_flush_all(encoder, 4_096, wire_io)
      slice = wire_io.to_slice[start, wire_io.size - start].dup
      # Feed this file's wire slice in 7-byte pieces, 13-byte output.
      got = wire_decode_slice(decoder, slice, 7, 13)
      assert_equal file, got, "file #{index} decodable right after its flush"
      assert_equal 0, decoder.buffered_input_size, "no buffered input after file #{index}"
      assert_equal 0, decoder.pending_output_size, "no pending output after file #{index}"
      refute decoder.finished?, "decoder still open after file #{index}"
    end
    result, tail = wire_end_decoder(decoder, 64)
    assert result.open_ended?, "open transfer ends open-ended"
    assert decoder.open_ended?, "decoder reports open-ended"
    assert_equal Bytes.empty, tail, "nothing pending at open end"
  end
end

describe "openrsync wire open-ended never-finalized transfer" do
  it "decodes a flush-only stream with end_input and rejects strict finish" do
    files = [
      bytes_of("first file body " * 100),
      Bytes.empty,
      wire_random(4_000, 31_u64),
      bytes_of("last file"),
    ]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
    end
    # Never finish: the frame is an open prefix of non-final blocks.
    refute encoder.finished?, "encoder never finished"
    wire = wire_io.to_slice.dup
    headers = wire_prefix_block_headers(wire)
    assert headers.size >= 3, "at least one flushed block per non-empty file"
    assert headers.none? { |header| header[0] }, "no final block in open wire"
    assert_equal 1, wire_magic_count(wire), "single open frame"

    decoder = Zstd::StreamingDecoder.new
    decoded = wire_decode_slice(decoder, wire, MAX_DATA_COUNT, MAX_DATA_COUNT)
    assert_equal wire_concat(files), decoded, "open wire decodes incrementally"
    # Strict finish must reject the open frame ...
    assert_raises(Zstd::CorruptionError) do
      decoder.finish(Bytes.new(64))
    end
    # ... while end_input accepts it at the flushed block boundary.
    # (The rejected finish leaves no output behind but the decoder
    # is not finished, so end_input still applies on a fresh decoder
    # over the same wire for a clean assertion of both paths.)
    clean = Zstd::StreamingDecoder.new
    assert_equal wire_concat(files), wire_decode_slice(clean, wire, 999, 999),
      "clean decoder decodes open wire"
    result, tail = wire_end_decoder(clean, 999)
    assert result.open_ended?, "end_input reports open-ended"
    assert clean.open_ended?, "clean decoder open-ended flag"
    assert clean.finished?, "clean decoder finished after end_input"
    assert_equal Bytes.empty, tail, "no tail bytes at open end"
  end

  it "close seals the encoder open-ended and the prefix still decodes fully" do
    files = [
      wire_small_alphabet(6_000, 41_u64),
      Bytes.empty,
      bytes_of("tail file contents"),
    ]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: false)
    wire_io = IO::Memory.new
    files.each_with_index do |file, index|
      wire_feed_all(encoder, file, 1_000, 2_048, wire_io)
      if index < files.size - 1
        wire_flush_all(encoder, 2_048, wire_io)
      end
    end
    refute encoder.closed?, "encoder open before close"
    # close (not finish): flushes the last file non-finally and seals.
    wire_close_encoder(encoder, 2_048, wire_io)
    assert encoder.closed?, "encoder closed"
    assert encoder.finished?, "closed encoder is finished/sealed"
    assert_raises(Zstd::Error) { encoder.feed(bytes_of("nope"), Bytes.new(16)) }
    assert_raises(Zstd::Error) { encoder.flush(Bytes.new(16)) }
    assert_raises(Zstd::Error) { encoder.finish(Bytes.new(16)) }

    wire = wire_io.to_slice.dup
    headers = wire_prefix_block_headers(wire)
    assert headers.none? { |header| header[0] }, "close writes no final block"
    decoder = Zstd::StreamingDecoder.new
    assert_equal wire_concat(files), wire_decode_slice(decoder, wire, 511, 511),
      "closed open prefix decodes all files"
    result, _tail = wire_end_decoder(decoder, 511)
    assert result.open_ended?, "closed prefix ends open-ended"
  end

  it "flush with no pending input is a no-op at test boundaries" do
    # Leading, repeated, and trailing flushes (reference-only and
    # zero-length files) must not emit blocks, disturb totals, or
    # break the following files' boundaries.
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    leading = wire_flush_all(encoder, 4_096, wire_io)
    assert_equal 0, leading.size, "leading flush emits nothing"
    assert_equal 0_u64, encoder.total_input_size, "leading flush consumes nothing"

    first = wire_periodic(2_000)
    wire_feed_all(encoder, first, MAX_DATA_COUNT, 4_096, wire_io)
    wire_flush_all(encoder, 4_096, wire_io)
    snapshot = wire_io.to_slice.dup
    3.times do |i|
      extra = wire_flush_all(encoder, 4_096, wire_io)
      assert_equal 0, extra.size, "repeat flush #{i} emits nothing"
    end
    assert_equal snapshot, wire_io.to_slice.dup, "repeat flushes leave wire unchanged"

    second = bytes_of("after empty files")
    wire_feed_all(encoder, second, MAX_DATA_COUNT, 4_096, wire_io)
    wire_flush_all(encoder, 4_096, wire_io)
    trailing = wire_flush_all(encoder, 4_096, wire_io)
    assert_equal 0, trailing.size, "trailing flush emits nothing"
    wire_finish_all(encoder, 4_096, wire_io)

    assert_equal first + second, Zstd.decompress(wire_io.to_slice.dup),
      "empty-flush boundaries preserved"
  end

  it "empty-only transfer closes to no wire and is rejected as empty input" do
    # Every file is reference-only/zero-length and the encoder is
    # closed without ever feeding: no header is ever emitted, so
    # there is literally no stream. The decoder must reject
    # end-of-input on it (an empty stream is not an open frame),
    # exactly like a connection that sent nothing.
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    wire_io = IO::Memory.new
    3.times do
      wire_feed_all(encoder, Bytes.empty, MAX_DATA_COUNT, 4_096, wire_io)
      assert_equal 0, wire_flush_all(encoder, 4_096, wire_io).size,
        "empty file flush emits nothing"
      refute encoder.finished?, "encoder still open after empty files"
    end
    wire_close_encoder(encoder, 4_096, wire_io)
    assert_equal 0, wire_io.size, "close of untouched encoder emits no bytes"

    decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::CorruptionError) do
      decoder.end_input(Bytes.new(64))
    end
  end
end

describe "openrsync wire arbitrary chunking and backpressure" do
  it "roundtrips when compressed output is re-chunked at MAX_DATA_COUNT and below" do
    # Encode once (shared encoder, flush per file, finish at end),
    # then decode the same wire at many independent re-chunkings.
    files = [
      wire_random(40_000, 53_u64),
      bytes_of("middle file " * 300),
      wire_periodic(30_000),
    ]
    expected = wire_concat(files)
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    wire = wire_io.to_slice.dup
    assert wire.size > MAX_DATA_COUNT, "wire spans multiple MAX_DATA_COUNT chunks"

    [1, 3, 17, 1_024, MAX_DATA_COUNT, MAX_DATA_COUNT + 1].each do |in_chunk|
      [1, 7, 64, 1_000, MAX_DATA_COUNT].each do |out_cap|
        decoder = Zstd::StreamingDecoder.new
        decoded = wire_decode_slice(decoder, wire, in_chunk, out_cap)
        assert_equal expected, decoded,
          "re-chunked decode in=#{in_chunk} out=#{out_cap}"
        result, tail = wire_end_decoder(decoder, out_cap, strict: true)
        assert result.frame_complete?, "finished at in=#{in_chunk} out=#{out_cap}"
        assert_equal Bytes.empty, tail, "no tail at in=#{in_chunk} out=#{out_cap}"
      end
    end
  end

  it "encodes identically under tiny output caps across file boundaries" do
    # Backpressure must not drop or duplicate bytes at flush
    # boundaries: cap 1, 5 and 16,383 produce byte-identical wire,
    # and tiny-input re-chunking changes nothing either.
    files = [
      wire_random(50_000, 67_u64),
      Bytes.empty,
      wire_small_alphabet(50_000, 71_u64),
    ]
    expected = wire_concat(files)
    wires = {} of Int32 => Bytes
    [1, 5, MAX_DATA_COUNT].each do |cap|
      encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
      wire_io = IO::Memory.new
      files.each do |file|
        wire_feed_all(encoder, file, MAX_DATA_COUNT, cap, wire_io)
        wire_flush_all(encoder, cap, wire_io)
      end
      wire_finish_all(encoder, cap, wire_io)
      wires[cap] = wire_io.to_slice.dup
    end
    assert_equal wires[5], wires[1], "cap 1 wire equals cap 5 wire"
    assert_equal wires[MAX_DATA_COUNT], wires[1], "cap 16383 wire equals cap 1 wire"
    assert_equal expected, Zstd.decompress(wires[1]), "tiny-cap wire decodes"

    # Same chunking freedom on the input side: 1-byte feeds.
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    small = [bytes_of("one-byte fed file body " * 20), Bytes.empty, bytes_of("end")]
    small.each do |file|
      wire_feed_all(encoder, file, 1, 64, wire_io)
      wire_flush_all(encoder, 64, wire_io)
    end
    wire_finish_all(encoder, 64, wire_io)
    assert_equal wire_concat(small), Zstd.decompress(wire_io.to_slice.dup),
      "1-byte input feeds roundtrip"
  end

  it "stays byte-identical when wire slices are re-split at every size" do
    # Split one finished wire at every prefix length in a small
    # sweep (including cuts inside the header/block headers) and
    # decode each two-slice split with a fresh shared-file decoder.
    files = [wire_periodic(4_000), wire_random(3_000, 83_u64), bytes_of("third")]
    expected = wire_concat(files)
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    wire = wire_io.to_slice.dup

    splits = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 13, wire.size // 2, wire.size - 1]
    splits.each do |split|
      decoder = Zstd::StreamingDecoder.new
      first = wire_decode_slice(decoder, wire[0, split], 3, 5)
      second = wire_decode_slice(decoder, wire[split, wire.size - split], 3, 5)
      assert_equal expected, first + second, "two-slice decode split at #{split}"
      result, _tail = wire_end_decoder(decoder, 5, strict: true)
      assert result.frame_complete?, "split #{split} finishes"
    end
  end
end

describe "openrsync wire data shapes and windows" do
  it "roundtrips incompressible random data across flush boundaries" do
    # Random data barely compresses, so wire size tracks input size
    # and any dropped/duplicated byte at a chunk or flush boundary
    # breaks the exact comparison.
    files = [
      wire_random(MAX_DATA_COUNT, 97_u64),
      wire_random(MAX_DATA_COUNT + 1, 98_u64),
      wire_random(1, 99_u64),
      wire_random(70_000, 100_u64),
    ]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    wire = wire_io.to_slice.dup
    assert wire.size >= wire_total_size(files), "incompressible wire at least input size"
    assert_equal wire_concat(files), Zstd.decompress(wire), "random roundtrip one-shot"
    assert_equal wire_concat(files),
      wire_decode_slice(Zstd::StreamingDecoder.new, wire, MAX_DATA_COUNT, 8192),
      "random roundtrip streamed"
  end

  it "roundtrips highly compressible data with cross-file matches" do
    # The second file is a repeat of the first: with a shared
    # encoder the repeat compresses against history retained across
    # the flush boundary (tiny wire slice, history kept); contrast
    # with a reset encoder, which must pay full price again and
    # start a new frame.
    body = wire_periodic(30_000, 128)
    files = [body, body.dup, bytes_of("tail")]

    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    slices = [] of Bytes
    files.each_with_index do |file, index|
      start = wire_io.size
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
      slices << wire_io.to_slice[start, wire_io.size - start].dup
      assert_equal encoder.total_input_size.to_i, wire_total_size(files[0..index]),
        "shared totals after file #{index}"
      if index == 1
        assert encoder.history_size > 0, "history retained across flush boundary"
      end
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    shared_wire = wire_io.to_slice.dup
    assert_equal 1, wire_magic_count(shared_wire), "shared cross-file wire is one frame"
    assert slices[1].size < slices[0].size,
      "repeated file is smaller over shared history (#{slices[1].size} vs #{slices[0].size})"
    assert_equal wire_concat(files), Zstd.decompress(shared_wire), "shared repeat roundtrip"

    reset_encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    reset_io = IO::Memory.new
    reset_slices = [] of Bytes
    files.each_with_index do |file, index|
      reset_encoder.reset unless index == 0
      start = reset_io.size
      wire_feed_all(reset_encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, reset_io)
      wire_finish_all(reset_encoder, MAX_DATA_COUNT, reset_io)
      reset_slices << reset_io.to_slice[start, reset_io.size - start].dup
    end
    reset_wire = reset_io.to_slice.dup
    assert_equal 3, wire_magic_count(reset_wire), "per-file reset wire is three frames"
    assert reset_slices[1].size > slices[1].size,
      "reset loses cross-file history (#{reset_slices[1].size} vs #{slices[1].size})"
    assert_equal wire_concat(files), Zstd.decompress(reset_wire), "reset concatenated frames decode"
  end

  it "streams multi-block input larger than 128 KiB through one frame" do
    # 300_000 bytes forces multiple full 128 KiB blocks plus flushed
    # partial blocks; boundaries land inside the file, not only at
    # file edges.
    big = wire_periodic(300_000, 512)
    middle = wire_random(150_000, 103_u64)
    files = [big, middle, bytes_of("after big files")]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    wire = wire_io.to_slice.dup
    headers = wire_block_headers(wire)
    assert headers.size >= 4, "multi-block wire has several blocks (#{headers.size})"
    refute headers[0][0], "first block non-final"
    refute headers[-2][0], "penultimate block non-final"
    assert headers[-1][0], "final block last"
    assert_equal 1, wire_magic_count(wire), "multi-block single frame"

    decoder = Zstd::StreamingDecoder.new
    decoded = wire_decode_slice(decoder, wire, MAX_DATA_COUNT, MAX_DATA_COUNT)
    assert_equal wire_concat(files), decoded, "multi-block roundtrip streamed"
    result, _tail = wire_end_decoder(decoder, MAX_DATA_COUNT, strict: true)
    assert result.frame_complete?, "multi-block frame finishes"
  end

  it "streams data larger than a small declared window" do
    # 65_536-byte window, ~200 KiB of data: encoder history and
    # decoder history must both stay bounded by the window while
    # matches keep crossing chunk, block, and file boundaries.
    first = wire_periodic(120_000, 256)
    second = wire_periodic(80_000, 256)
    files = [first, second]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true, window_size: 65_536_u64)
    assert_equal 65_536_u64, encoder.window_size, "configured window"
    wire_io = IO::Memory.new
    files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, MAX_DATA_COUNT, wire_io)
      wire_flush_all(encoder, MAX_DATA_COUNT, wire_io)
      assert encoder.history_size <= 65_536, "retained history bounded by window"
    end
    wire_finish_all(encoder, MAX_DATA_COUNT, wire_io)
    wire = wire_io.to_slice.dup
    assert_equal 65_536_u64, Zstd.frame_info(wire).window_size, "declared window on wire"

    decoder = Zstd::StreamingDecoder.new
    decoded = wire_decode_slice(decoder, wire, MAX_DATA_COUNT, 4_096)
    assert_equal wire_concat(files), decoded, "small-window roundtrip"
    result, _tail = wire_end_decoder(decoder, 4_096, strict: true)
    assert result.frame_complete?, "small-window frame finishes"
    assert decoder.history_size <= 65_536 || decoder.finished?,
      "decoder history bounded after finish"
  end
end

describe "openrsync wire LibZstd persistent contexts" do
  it "ports the persistent CCtx and Dctx flush-per-file pattern" do
    # Mechanical port of openrsync's wrappers: one CCtx across
    # files (Continue in <=16,383-byte chunks, Flush per file),
    # one Dctx across the whole stream.
    files = [
      bytes_of("libzstd file one " * 300),
      Bytes.empty,
      wire_random(20_000, 107_u64),
      bytes_of("libzstd last file"),
    ]
    expected = wire_concat(files)

    cctx = Zstd::LibZstd.create_cctx(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each_with_index do |file, index|
      offset = 0
      while offset < file.size
        take = Math.min(MAX_DATA_COUNT, file.size - offset)
        inn = Zstd::LibZstd::InBuffer.new(file[offset, take])
        while inn.remaining_size > 0
          out_data = Bytes.new(101)
          out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
          cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Continue)
          wire_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
          if out_buf.pos == 0 && inn.remaining_size > 0
            flunk "CCtx Continue stalled on file #{index}"
          end
        end
        offset += take
      end
      loop do
        out_data = Bytes.new(101)
        out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
        remaining = cctx.compress_stream2(out_buf,
          Zstd::LibZstd::InBuffer.new(Bytes.empty),
          Zstd::LibZstd::EndDirective::Flush)
        wire_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break if remaining == 0
        flunk "CCtx Flush stalled on file #{index}" if out_buf.pos == 0
      end
      refute cctx.freed?, "CCtx still live after file #{index}"
    end
    loop do
      out_data = Bytes.new(101)
      out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
      remaining = cctx.compress_stream2(out_buf,
        Zstd::LibZstd::InBuffer.new(Bytes.empty),
        Zstd::LibZstd::EndDirective::End)
      wire_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      break if remaining == 0
    end
    cctx.free
    wire = wire_io.to_slice.dup
    assert_equal 1, wire_magic_count(wire), "LibZstd shared CCtx single frame"
    assert_equal expected, Zstd.decompress(wire), "LibZstd wire one-shot decode"

    dctx = Zstd::LibZstd.create_dctx
    decoded_io = IO::Memory.new
    offset = 0
    frame_complete_seen = false
    until frame_complete_seen
      chunk = if offset < wire.size
                wire[offset, Math.min(1, wire.size - offset)]
              else
                Bytes.empty
              end
      inn = Zstd::LibZstd::InBuffer.new(chunk)
      out_data = Bytes.new(313)
      out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
      result = dctx.decompress_stream(out_buf, inn)
      decoded_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      offset += inn.pos
      if result.frame_complete?
        assert_equal 0, result.suggested_input_size, "hint zero at frame completion"
        frame_complete_seen = true
      elsif out_buf.pos == 0 && inn.pos == 0
        flunk "Dctx stalled at wire offset #{offset}"
      end
    end
    assert_equal wire.size, offset, "Dctx consumed the whole wire"
    assert_equal expected, decoded_io.to_slice.dup, "LibZstd 1-byte feasible decode"
    dctx.free
  end

  it "accepts a never-ended LibZstd stream only via end_input" do
    # openrsync never sends End on the CCtx; the Dctx must accept
    # the open stream at end_input (OpenEnded) while strict finish
    # still rejects it as truncated.
    files = [
      bytes_of("open file one " * 200),
      Bytes.empty,
      bytes_of("open file two " * 200),
    ]
    expected = wire_concat(files)

    cctx = Zstd::LibZstd.create_cctx(level: 3, checksum: true)
    wire_io = IO::Memory.new
    files.each do |file|
      inn = Zstd::LibZstd::InBuffer.new(file)
      while inn.remaining_size > 0
        out_data = Bytes.new(64)
        out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
        cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Continue)
        wire_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        flunk "open CCtx Continue stalled" if out_buf.pos == 0 && inn.remaining_size > 0
      end
      loop do
        out_data = Bytes.new(64)
        out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
        remaining = cctx.compress_stream2(out_buf,
          Zstd::LibZstd::InBuffer.new(Bytes.empty),
          Zstd::LibZstd::EndDirective::Flush)
        wire_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break if remaining == 0
        flunk "open CCtx Flush stalled" if out_buf.pos == 0
      end
    end
    cctx.free
    wire = wire_io.to_slice.dup

    # Strict Dctx finish rejects a fresh decode of the open wire.
    strict_dctx = Zstd::LibZstd.create_dctx
    strict_inn = Zstd::LibZstd::InBuffer.new(wire)
    loop do
      out_data = Bytes.new(128)
      out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
      result = strict_dctx.decompress_stream(out_buf, strict_inn)
      break if strict_inn.remaining_size == 0 && !result.output_full?
    end
    assert_raises(Zstd::CorruptionError) do
      strict_dctx.finish(Zstd::LibZstd::OutBuffer.new(Bytes.new(128)))
    end
    strict_dctx.free

    # end_input accepts it, in 3-byte wire slices, as OpenEnded.
    dctx = Zstd::LibZstd.create_dctx
    decoded_io = IO::Memory.new
    wire_slices(wire, 3).each do |slice|
      inn = Zstd::LibZstd::InBuffer.new(slice)
      while inn.remaining_size > 0
        out_data = Bytes.new(50)
        out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
        result = dctx.decompress_stream(out_buf, inn)
        decoded_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        refute result.frame_complete?, "open wire never completes a frame"
        if out_buf.pos == 0 && inn.remaining_size > 0
          flunk "open Dctx decompress stalled"
        end
      end
      loop do
        out_data = Bytes.new(50)
        out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
        result = dctx.decompress_stream(out_buf,
          Zstd::LibZstd::InBuffer.new(Bytes.empty))
        decoded_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break unless result.output_full?
        flunk "open Dctx drain stalled" if out_buf.pos == 0
      end
    end
    assert_equal expected, decoded_io.to_slice.dup, "open LibZstd wire decodes"
    loop do
      out_data = Bytes.new(128)
      out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
      result = dctx.end_input(out_buf)
      decoded_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      assert result.status.open_ended?, "LibZstd end_input open-ended"
      break unless result.output_full?
      flunk "LibZstd end_input stalled" if out_buf.pos == 0
    end
    assert_equal expected, decoded_io.to_slice.dup, "open LibZstd final decode"
    dctx.free
  end
end

describe "openrsync wire reset reuse between transfers" do
  it "reuses reset encoder and decoder for a second transfer" do
    # Per-transfer (not per-file) reset: finish one transfer, reset
    # both contexts, run a second independent transfer.
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
    decoder = Zstd::StreamingDecoder.new

    first_files = [bytes_of("transfer one " * 100), Bytes.empty, bytes_of("end of one")]
    wire_one = IO::Memory.new
    first_files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, 1_024, wire_one)
      wire_flush_all(encoder, 1_024, wire_one)
    end
    wire_finish_all(encoder, 1_024, wire_one)
    assert_equal wire_concat(first_files),
      wire_decode_slice(decoder, wire_one.to_slice.dup, MAX_DATA_COUNT, 1_024),
      "first transfer roundtrip"
    result, _tail = wire_end_decoder(decoder, 1_024, strict: true)
    assert result.frame_complete?, "first transfer finishes"

    encoder.reset
    decoder.reset
    assert_equal 0_u64, encoder.total_input_size, "reset clears encoder totals"
    assert_equal 0, encoder.history_size, "reset clears encoder history"
    refute encoder.finished?, "reset encoder open"
    refute decoder.finished?, "reset decoder open"

    second_files = [Bytes.empty, wire_random(8_000, 109_u64), bytes_of("transfer two")]
    wire_two = IO::Memory.new
    second_files.each do |file|
      wire_feed_all(encoder, file, MAX_DATA_COUNT, 1_024, wire_two)
      wire_flush_all(encoder, 1_024, wire_two)
    end
    wire_finish_all(encoder, 1_024, wire_two)
    assert_equal 1, wire_magic_count(wire_two.to_slice.dup), "second transfer single frame"
    assert_equal wire_concat(second_files),
      wire_decode_slice(decoder, wire_two.to_slice.dup, MAX_DATA_COUNT, 1_024),
      "second transfer roundtrip after reset"
    result_two, _tail_two = wire_end_decoder(decoder, 1_024, strict: true)
    assert result_two.frame_complete?, "second transfer finishes"
  end
end
