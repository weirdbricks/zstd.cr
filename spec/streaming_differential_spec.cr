require "./spec_helper"

# Optional differential tests against the external `zstd` CLI
# (issue #17), approximating libzstd `ZSTD_compressStream2` /
# `ZSTD_decompressStream` interop without any C bindings, libzstd
# linking, or dynamic loading (hard constraint in AGENTS.md: pure
# Crystal only). The CLI is the only external oracle used, via the
# existing subprocess helpers in spec_helper.cr.
#
# CLI-dependent specs skip when no `zstd` executable is on PATH, and
# `ZSTD_SKIP_CLI=1` disables all CLI use across the suite through the
# `zstd_cli` helper in spec_helper.cr, so CI can run them after
# installing `zstd` (Alpine) or mark them skipped when absent.
#
# What the CLI can and cannot cover:
#
# * Covered via CLI: zstd.cr-produced complete frames (streaming
#   `feed` with multiple `flush` boundaries, `LibZstd` Continue /
#   Flush / End directives, custom and default windows) decode with
#   the CLI, and CLI-produced frames read from stdin (unknown
#   content size, `--no-check`, `--stream-size`, `--long`,
#   `--target-compressed-block-size`, several levels) decode with
#   `StreamingDecoder` and with the `LibZstd::Dctx` adapter across
#   arbitrary input chunk splits (1, 17, 4095, 16383 bytes).
# * Covered via CLI as bytes-only oracle: an open (unfinalized)
#   frame prefix produced by `StreamingEncoder#close` or by
#   `LibZstd` Flush-only streams fed to the CLI decompressor yields
#   exactly the flushed plaintext but a non-zero exit
#   ("premature end") -- the CLI has no open-ended mode.
# * Deliberately unsupported here: `ZSTD_e_continue` /
#   `ZSTD_e_flush` / `ZSTD_e_end` directive control and streams
#   left open without `ZSTD_e_end` produced *by libzstd itself*.
#   The `zstd` CLI exposes no flush directive, emits output only
#   as a whole finished frame when stdin closes, and cannot be
#   left open at a flushed block boundary, so genuinely producing
#   such streams would require calling libzstd directly, which the
#   pure-Crystal constraint forbids. Those cases are instead
#   covered by self-roundtrip: zstd.cr `StreamingEncoder#close` /
#   `LibZstd` Flush prefixes decoded by `StreamingDecoder#end_input`
#   / `LibZstd::Dctx#end_input`, plus the CLI byte-oracle check
#   above. See the "unsupported" describe block at the bottom.
module StreamingDifferentialSpecHelpers
  DIFF_CHUNK_SIZES = [1, 17, 4095, 16_383]

  # Skip when no `zstd` executable is available or `ZSTD_SKIP_CLI=1`
  # disables CLI use (see `zstd_cli` in spec_helper.cr).
  def diff_skip_unavailable : Nil
    skip "zstd CLI not installed" unless zstd_cli
    nil
  end

  def diff_repetitive_payload(size : Int32 = 65_536) : Bytes
    phrase = "The quick brown fox jumps over the lazy dog. "
    repeats = (size + phrase.bytesize - 1) // phrase.bytesize
    (phrase * repeats).to_slice.dup[0, size]
  end

  def diff_low_entropy_payload(size : Int32 = 36_864) : Bytes
    rng = Random.new(1711_u64)
    Bytes.new(size) { rng.rand(16).to_u8 }
  end

  # Joins block header tuples {last?, type, size} of a complete
  # frame or an open (non-final) frame prefix.
  def diff_block_headers(frame : Bytes) : Array({Bool, UInt8, Int32})
    headers = [] of {Bool, UInt8, Int32}
    pos = Zstd.frame_info(frame).header_size
    while pos + 3 <= frame.size
      value = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (value & 1_u32) != 0
      btype = ((value >> 1) & 3_u32).to_u8
      bsize = (value >> 3).to_i32
      headers << {last, btype, bsize}
      pos += btype == 1_u8 ? 1 : bsize
      break if last || pos > frame.size
    end
    headers
  end

  # Feeds all of `frame` to `decoder` in `chunk_size` pieces,
  # draining into `output_size` buffers; returns decoded bytes.
  # The decoder is left mid-stream (not finished).
  def diff_feed_all(decoder : Zstd::StreamingDecoder, frame : Bytes,
                    chunk_size : Int32, output_size : Int32 = 4096) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < frame.size
      end_pos = Math.min(offset + chunk_size, frame.size)
      chunk = frame[offset, end_pos - offset]
      consumed_in_chunk = 0
      while consumed_in_chunk < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(
          chunk[consumed_in_chunk, chunk.size - consumed_in_chunk], buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        consumed_in_chunk += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder stalled at chunk #{chunk_size}"
        end
      end
      offset = end_pos
    end
    collected.to_slice.dup
  end

  # Decodes a complete frame with `StreamingDecoder` at the given
  # input chunk size, draining via `finish`.
  def diff_streaming_decode_all(frame : Bytes, chunk_size : Int32,
                                output_size : Int32 = 4096,
                                max_window_size : UInt64 = Zstd::DEFAULT_MAX_WINDOW_SIZE) : Bytes
    decoder = Zstd::StreamingDecoder.new(max_window_size: max_window_size)
    collected = IO::Memory.new
    collected.write(diff_feed_all(decoder, frame, chunk_size, output_size))
    loop do
      break if decoder.finished?
      buffer = Bytes.new(output_size)
      result = decoder.finish(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      if result.needs_input? && result.output_produced == 0 &&
         !decoder.finished?
        flunk "streaming decoder did not finish at chunk #{chunk_size}"
      end
    end
    collected.to_slice.dup
  end

  # Decodes an open (unfinalized) frame prefix with
  # `StreamingDecoder#end_input`, asserting it is accepted as
  # `OpenEnded` at a flushed block boundary.
  def diff_decode_open_prefix(frame : Bytes, chunk_size : Int32,
                              output_size : Int32 = 4096) : Bytes
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(diff_feed_all(decoder, frame, chunk_size, output_size))
    loop do
      buffer = Bytes.new(output_size)
      result = decoder.end_input(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if result.open_ended?
      flunk "end_input did not accept open frame at chunk #{chunk_size}" unless result.output_full?
    end
    assert(decoder.finished?, "open decode marks decoder finished")
    assert(decoder.open_ended?, "open decode reports open_ended?")
    collected.to_slice.dup
  end

  # Appends an empty final block plus the checksum (when flagged)
  # to an open prefix, producing the complete frame libzstd's
  # `ZSTD_e_end` would have emitted for the same plaintext.
  def diff_close_open_prefix(prefix : Bytes, plaintext : Bytes,
                             checksum : Bool) : Bytes
    frame = IO::Memory.new
    frame.write(prefix)
    frame.write_byte(1_u8)
    frame.write_byte(0_u8)
    frame.write_byte(0_u8)
    if checksum
      digest = (Zstd::XXH64.digest(plaintext) & 0xFFFF_FFFF_u64).to_u32
      4.times do |i|
        frame.write_byte(((digest >> (8 * i)) & 0xFF_u32).to_u8)
      end
    end
    frame.to_slice.dup
  end

  # Feeds one input chunk through `encoder`, re-offering any
  # unconsumed tail until the chunk is fully absorbed.
  def diff_encoder_feed_chunk(encoder : Zstd::StreamingEncoder, chunk : Bytes,
                              collected : IO::Memory, output_size : Int32) : Nil
    while chunk.size > 0
      buffer = Bytes.new(output_size)
      result = encoder.feed(chunk, buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      chunk = chunk[result.input_consumed, chunk.size - result.input_consumed] if result.input_consumed > 0
      if result.input_consumed == 0 && result.output_written == 0
        flunk "streaming encoder made no progress"
      end
    end
    nil
  end

  # Flushes at every `flush_at` offset already reached by `offset`;
  # returns the next flush index.
  def diff_encoder_run_flushes(encoder : Zstd::StreamingEncoder,
                               collected : IO::Memory, output_size : Int32,
                               flush_at : Array(Int32), flush_index : Int32,
                               offset : Int32) : Int32
    while flush_index < flush_at.size && flush_at[flush_index] <= offset
      diff_encoder_flush(encoder, collected, output_size)
      flush_index += 1
    end
    flush_index
  end

  def diff_encoder_finish(encoder : Zstd::StreamingEncoder,
                          collected : IO::Memory, output_size : Int32,
                          open : Bool) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = open ? encoder.close(buffer) : encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      break if open && result.closed?
      flunk "streaming encoder tail made no progress" if result.output_written == 0
    end
    nil
  end

  # Encodes `data` with `StreamingEncoder`, feeding in
  # `input_chunk` pieces, flushing at `flush_at` offsets, and
  # finishing the frame. Returns the complete frame bytes.
  def diff_streaming_encode(data : Bytes, input_chunk : Int32 = 4095,
                            output_size : Int32 = 4096,
                            flush_at : Array(Int32) = [] of Int32,
                            level : Int32 = 3, checksum : Bool = true,
                            window_size : UInt64? = nil) : Bytes
    encoder = if ws = window_size
                Zstd::StreamingEncoder.new(level: level, checksum: checksum,
                  window_size: ws)
              else
                Zstd::StreamingEncoder.new(level: level, checksum: checksum)
              end
    collected = IO::Memory.new
    flush_index = 0
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + input_chunk, data.size)
      diff_encoder_feed_chunk(encoder, data[offset, end_pos - offset],
        collected, output_size)
      offset = end_pos
      flush_index = diff_encoder_run_flushes(encoder, collected, output_size,
        flush_at, flush_index, offset)
    end
    diff_encoder_run_flushes(encoder, collected, output_size,
      flush_at, flush_index, data.size)
    diff_encoder_finish(encoder, collected, output_size, open: false)
    collected.to_slice.dup
  end

  def diff_encoder_flush(encoder : Zstd::StreamingEncoder,
                         collected : IO::Memory, output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.flush(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "flush made no progress" if result.output_written == 0
    end
    nil
  end

  # Encodes `data` with `StreamingEncoder`, flushing at `flush_at`
  # offsets and sealing with `close` (no final block, no checksum):
  # the open-frame prefix a `ZSTD_e_flush`-only libzstd stream
  # would emit bytes for (see file header).
  def diff_streaming_encode_open(data : Bytes, input_chunk : Int32 = 4095,
                                 output_size : Int32 = 4096,
                                 flush_at : Array(Int32) = [] of Int32,
                                 level : Int32 = 3,
                                 checksum : Bool = true) : Bytes
    encoder = Zstd::StreamingEncoder.new(level: level, checksum: checksum)
    collected = IO::Memory.new
    flush_index = 0
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + input_chunk, data.size)
      diff_encoder_feed_chunk(encoder, data[offset, end_pos - offset],
        collected, output_size)
      offset = end_pos
      flush_index = diff_encoder_run_flushes(encoder, collected, output_size,
        flush_at, flush_index, offset)
    end
    diff_encoder_run_flushes(encoder, collected, output_size,
      flush_at, flush_index, data.size)
    diff_encoder_finish(encoder, collected, output_size, open: true)
    collected.to_slice.dup
  end

  # Encodes `data` through the `LibZstd` adapter mirroring libzstd
  # `ZSTD_compressStream2`: `Continue` per input chunk, `Flush` at
  # `flush_at` offsets, then `End` (unless `end_frame` is false,
  # leaving an open stream with no final block).
  def diff_libzstd_feed_chunk(cctx : Zstd::LibZstd::CCtx, chunk : Bytes,
                              collected : IO::Memory, out_data : Bytes,
                              out_buf : Zstd::LibZstd::OutBuffer) : Nil
    inn = Zstd::LibZstd::InBuffer.new(chunk)
    loop do
      out_buf.reset
      before = inn.pos
      remaining = cctx.compress_stream2(out_buf, inn,
        Zstd::LibZstd::EndDirective::Continue)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      break if inn.remaining_size == 0 && remaining == 0
      if out_buf.pos == 0 && inn.pos == before
        flunk "LibZstd Continue made no progress"
      end
    end
    nil
  end

  def diff_libzstd_run_flushes(cctx : Zstd::LibZstd::CCtx, collected : IO::Memory,
                               out_data : Bytes,
                               out_buf : Zstd::LibZstd::OutBuffer,
                               flush_at : Array(Int32), flush_index : Int32,
                               offset : Int32) : Int32
    while flush_index < flush_at.size && flush_at[flush_index] <= offset
      diff_libzstd_flush(cctx, collected, out_data, out_buf)
      flush_index += 1
    end
    flush_index
  end

  def diff_libzstd_encode(data : Bytes, input_chunk : Int32 = 4095,
                          output_size : Int32 = 4096,
                          flush_at : Array(Int32) = [] of Int32,
                          level : Int32 = 3, checksum : Bool = true,
                          end_frame : Bool = true) : Bytes
    cctx = Zstd::LibZstd.create_cctx(level: level, checksum: checksum)
    collected = IO::Memory.new
    out_data = Bytes.new(output_size)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    flush_index = 0
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + input_chunk, data.size)
      diff_libzstd_feed_chunk(cctx, data[offset, end_pos - offset],
        collected, out_data, out_buf)
      offset = end_pos
      flush_index = diff_libzstd_run_flushes(cctx, collected, out_data,
        out_buf, flush_at, flush_index, offset)
    end
    diff_libzstd_run_flushes(cctx, collected, out_data,
      out_buf, flush_at, flush_index, data.size)
    if end_frame
      loop do
        out_buf.reset
        remaining = cctx.compress_stream2(out_buf,
          Zstd::LibZstd::InBuffer.new(Bytes.empty),
          Zstd::LibZstd::EndDirective::End)
        collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break if remaining == 0
        flunk "LibZstd End made no progress" if out_buf.pos == 0
      end
    else
      # No End: emit any still-buffered input as a final flushed
      # (non-final) block so the prefix is a complete sequence of
      # blocks, as a libzstd Flush after the last Continue would.
      # Flush also feeds any offered input, but the tail was already
      # fed by Continue here, so an empty input just drains the
      # pending input without ending the frame.
      diff_libzstd_flush(cctx, collected, out_data, out_buf)
    end
    cctx.free
    collected.to_slice.dup
  end

  def diff_libzstd_flush(cctx : Zstd::LibZstd::CCtx, collected : IO::Memory,
                         out_data : Bytes,
                         out_buf : Zstd::LibZstd::OutBuffer,
                         input : Bytes = Bytes.empty) : Nil
    inn = Zstd::LibZstd::InBuffer.new(input)
    loop do
      out_buf.reset
      before = inn.pos
      remaining = cctx.compress_stream2(out_buf, inn,
        Zstd::LibZstd::EndDirective::Flush)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      break if inn.remaining_size == 0 && remaining == 0
      if out_buf.pos == 0 && inn.pos == before
        flunk "LibZstd Flush made no progress"
      end
    end
    nil
  end

  def diff_libzstd_feed_frame_chunk(dctx : Zstd::LibZstd::Dctx,
                                    inn : Zstd::LibZstd::InBuffer,
                                    collected : IO::Memory,
                                    out_data : Bytes,
                                    out_buf : Zstd::LibZstd::OutBuffer,
                                    chunk_size : Int32) : Bool
    complete = false
    loop do
      out_buf.reset
      before = inn.pos
      result = dctx.decompress_stream(out_buf, inn)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      if result.frame_complete?
        complete = true
        break
      end
      break if inn.remaining_size == 0 && !result.output_full?
      if out_buf.pos == 0 && inn.pos == before && inn.remaining_size > 0
        flunk "LibZstd decompressStream stalled at chunk #{chunk_size}"
      end
    end
    complete
  end

  # Decodes a complete frame through `LibZstd::Dctx`
  # (`ZSTD_decompressStream` shape) in `chunk_size` input pieces.
  def diff_libzstd_decode_all(frame : Bytes, chunk_size : Int32,
                              output_size : Int32 = 4096,
                              max_window_size : UInt64 = Zstd::DEFAULT_MAX_WINDOW_SIZE) : Bytes
    dctx = Zstd::LibZstd.create_dctx(max_window_size: max_window_size)
    collected = IO::Memory.new
    out_data = Bytes.new(output_size)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    offset = 0
    saw_complete = false
    while offset < frame.size
      end_pos = Math.min(offset + chunk_size, frame.size)
      inn = Zstd::LibZstd::InBuffer.new(frame[offset, end_pos - offset])
      saw_complete = diff_libzstd_feed_frame_chunk(dctx, inn, collected,
        out_data, out_buf, chunk_size)
      offset = end_pos
      break if saw_complete
    end
    unless saw_complete
      loop do
        out_buf.reset
        result = dctx.finish(out_buf)
        collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break if result.frame_complete?
        flunk "LibZstd finish did not complete frame" unless result.output_full?
      end
    end
    dctx.free
    collected.to_slice.dup
  end

  # Decodes an open frame prefix through `LibZstd::Dctx#end_input`,
  # asserting acceptance as `OpenEnded` (the `ZSTD_e_flush`-only
  # stream shape no `ZSTD_e_end` ever follows).
  def diff_libzstd_decode_open(frame : Bytes, chunk_size : Int32,
                               output_size : Int32 = 4096) : Bytes
    dctx = Zstd::LibZstd.create_dctx
    collected = IO::Memory.new
    out_data = Bytes.new(output_size)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    offset = 0
    while offset < frame.size
      end_pos = Math.min(offset + chunk_size, frame.size)
      inn = Zstd::LibZstd::InBuffer.new(frame[offset, end_pos - offset])
      loop do
        out_buf.reset
        before = inn.pos
        result = dctx.decompress_stream(out_buf, inn)
        collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break if result.frame_complete?
        break if inn.remaining_size == 0 && !result.output_full?
        if out_buf.pos == 0 && inn.pos == before && inn.remaining_size > 0
          flunk "LibZstd decompressStream stalled (open) at chunk #{chunk_size}"
        end
      end
      offset = end_pos
    end
    loop do
      out_buf.reset
      result = dctx.end_input(out_buf)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      break if result.status.open_ended?
      flunk "LibZstd end_input did not accept open frame" unless result.output_full?
    end
    dctx.free
    collected.to_slice.dup
  end

  # Feeds an open prefix to the CLI decompressor: the CLI has no
  # open-ended mode, so it must emit exactly the flushed plaintext
  # and then fail with a premature-end error (observed with
  # zstd 1.5.7; wording varies by version, so only the non-empty
  # diagnostic, exit status, and bytes are asserted).
  def diff_cli_decompress_open_prefix(prefix : Bytes, expected : Bytes) : Nil
    exe = zstd_cli || raise "zstd CLI is not installed"
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(exe, ["-q", "-d", "-c"],
      input: IO::Memory.new(prefix), output: output, error: error)
    refute(status.success?,
      "CLI must reject an open frame without a final block")
    assert_equal(expected, output.to_slice.dup,
      "CLI emits exactly the flushed plaintext before failing")
    refute(error.to_s.empty?, "CLI reports the truncated open frame")
    nil
  end
end

class Minitest::Spec
  include StreamingDifferentialSpecHelpers
end

describe "streaming differential CLI frames to StreamingDecoder" do
  it "decodes CLI stdin frames across chunk splits and levels" do
    diff_skip_unavailable
    payloads = [
      {name: "repetitive", data: diff_repetitive_payload},
      {name: "incompressible", data: random_bytes(40_000, 1701_u64)},
      {name: "low-entropy", data: diff_low_entropy_payload},
    ]
    payloads.each do |payload|
      [1, 3, 9].each do |level|
        frame = zstd_cli_compress(payload[:data], ["-#{level}"])
        info = Zstd.frame_info(frame)
        assert_nil(info.frame_content_size,
          "stdin CLI frames have unknown content size (#{payload[:name]} -#{level})")
        refute(info.single_segment?,
          "stdin CLI frames are not single-segment (#{payload[:name]} -#{level})")
        StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
          decoded = diff_streaming_decode_all(frame, chunk)
          assert_equal(payload[:data], decoded,
            "CLI->StreamingDecoder #{payload[:name]} level=#{level} chunk=#{chunk}")
        end
      end
    end
  end

  it "decodes CLI --no-check frames across chunk splits" do
    diff_skip_unavailable
    data = diff_repetitive_payload(20_000)
    frame = zstd_cli_compress(data, ["-3", "--no-check"])
    refute(Zstd.frame_info(frame).content_checksum?,
      "CLI --no-check frame carries no checksum")
    StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
      assert_equal(data, diff_streaming_decode_all(frame, chunk),
        "no-check CLI frame chunk=#{chunk}")
    end
  end

  it "decodes CLI --stream-size single-segment frames across chunk splits" do
    diff_skip_unavailable
    data = random_bytes(20_000, 1702_u64)
    frame = zstd_cli_compress(data, ["--stream-size=#{data.size}"])
    info = Zstd.frame_info(frame)
    assert(info.single_segment?, "--stream-size frame is single-segment")
    assert_equal(data.size.to_u64, info.frame_content_size,
      "--stream-size frame declares its content size")
    StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
      assert_equal(data, diff_streaming_decode_all(frame, chunk),
        "stream-size CLI frame chunk=#{chunk}")
    end
  end

  it "decodes CLI multi-block frames across chunk splits" do
    diff_skip_unavailable
    # Flush-equivalent block structure from the CLI side: one
    # finished frame spanning several 128 KiB blocks (the CLI
    # cannot be driven to flush incrementally, see file header).
    # Note: `--target-compressed-block-size` and `-B` were probed
    # with zstd 1.5.7 over stdin and did not split blocks below
    # 128 KiB; natural block boundaries are used instead.
    data = random_bytes(300_000, 1703_u64)
    frame = zstd_cli_compress(data, ["-3"])
    assert(diff_block_headers(frame).size >= 2,
      "stdin CLI frame over 300 KiB has multiple blocks")
    StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
      assert_equal(data, diff_streaming_decode_all(frame, chunk),
        "multi-block CLI frame chunk=#{chunk}")
    end
  end

  it "decodes CLI --long large-window frames with data beyond 1 MiB" do
    diff_skip_unavailable
    head = random_bytes(70_000, 1704_u64)
    filler = diff_repetitive_payload(1_100_000)
    data = IO::Memory.new
    data.write(head)
    data.write(filler)
    data.write(head)
    plain = data.to_slice.dup
    frame = zstd_cli_compress(plain, ["-3", "--long=27"])
    assert(Zstd.frame_info(frame).window_size >= 128_u64 * 1024 * 1024,
      "CLI --long=27 declares a >=128 MiB window")
    assert(plain.size > 1024 * 1024, "payload exceeds 1 MiB")
    [17, 4095, 16_383].each do |chunk|
      assert_equal(plain, diff_streaming_decode_all(frame, chunk),
        "long-window CLI frame chunk=#{chunk}")
    end
  end

  it "decodes CLI frames through the LibZstd Dctx adapter across chunk splits" do
    diff_skip_unavailable
    payloads = [
      {name: "repetitive", data: diff_repetitive_payload(20_000)},
      {name: "incompressible", data: random_bytes(40_000, 1705_u64)},
    ]
    payloads.each do |payload|
      [1, 3].each do |level|
        frame = zstd_cli_compress(payload[:data], ["-#{level}"])
        StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
          decoded = diff_libzstd_decode_all(frame, chunk)
          assert_equal(payload[:data], decoded,
            "CLI->LibZstd Dctx #{payload[:name]} level=#{level} chunk=#{chunk}")
        end
      end
    end
  end
end

describe "streaming differential zstd.cr streams to CLI" do
  it "CLI decodes StreamingEncoder frames with multiple flushes" do
    diff_skip_unavailable
    payloads = [
      {name: "repetitive", data: diff_repetitive_payload(20_000)},
      {name: "incompressible", data: random_bytes(20_000, 1711_u64)},
    ]
    payloads.each do |payload|
      StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
        frame = diff_streaming_encode(payload[:data], input_chunk: chunk,
          flush_at: [100, 5000, 12_000])
        headers = diff_block_headers(frame)
        # Flushes only emit a block when input is pending at the
        # flush point, so a large input chunk may coalesce or
        # absorb an early flush offset; every emit still counts.
        assert(headers.size >= 2,
          "multiple flushes emit multiple blocks (#{payload[:name]} chunk=#{chunk})")
        assert(headers.all? { |hdr| !hdr[0] } || headers.last[0],
          "only the final block is last (#{payload[:name]} chunk=#{chunk})")
        assert_equal(payload[:data], zstd_cli_decompress(frame),
          "CLI decodes flushed streaming frame (#{payload[:name]} chunk=#{chunk})")
        assert_equal(payload[:data], diff_streaming_decode_all(frame, 17),
          "StreamingDecoder roundtrips flushed frame (#{payload[:name]} chunk=#{chunk})")
      end
    end
  end

  it "CLI decodes a 64 KiB window streaming frame over 200 KiB" do
    diff_skip_unavailable
    data = random_bytes(200_000, 1712_u64)
    frame = diff_streaming_encode(data, input_chunk: 4095,
      flush_at: [70_000, 140_000], window_size: 65_536_u64)
    assert_equal(65_536_u64, Zstd.frame_info(frame).window_size,
      "streaming frame declares the 64 KiB window")
    assert_equal(data, zstd_cli_decompress(frame),
      "CLI decodes small-window streaming frame (data > window)")
    assert_equal(data, diff_streaming_decode_all(frame, 4095),
      "StreamingDecoder decodes small-window streaming frame")
  end

  it "CLI decodes a default-window streaming frame" do
    diff_skip_unavailable
    data = random_bytes(200_000, 1713_u64)
    frame = diff_streaming_encode(data, input_chunk: 16_383,
      flush_at: [65_536, 131_072])
    assert_equal(8_388_608_u64, Zstd.frame_info(frame).window_size,
      "default streaming window is 8 MiB (0x68)")
    assert_equal(data, zstd_cli_decompress(frame),
      "CLI decodes default-window streaming frame")
  end

  it "CLI decodes LibZstd Continue Flush End frames across chunk splits" do
    diff_skip_unavailable
    payloads = [
      {name: "repetitive", data: diff_repetitive_payload(20_000)},
      {name: "incompressible", data: random_bytes(30_000, 1714_u64)},
    ]
    payloads.each do |payload|
      StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
        frame = diff_libzstd_encode(payload[:data], input_chunk: chunk,
          flush_at: [1000, 9000], checksum: false)
        refute(Zstd.frame_info(frame).content_checksum?,
          "libzstd-shaped frame without checksum (#{payload[:name]} chunk=#{chunk})")
        assert_equal(payload[:data], zstd_cli_decompress(frame),
          "CLI decodes LibZstd Continue/Flush/End frame (#{payload[:name]} chunk=#{chunk})")
        assert_equal(payload[:data], diff_streaming_decode_all(frame, 4095),
          "StreamingDecoder decodes LibZstd frame (#{payload[:name]} chunk=#{chunk})")
      end
    end
  end

  it "CLI decodes LibZstd Flush streams that feed the offered input" do
    diff_skip_unavailable
    data = random_bytes(30_000, 1715_u64)
    cctx = Zstd::LibZstd.create_cctx(level: 3, checksum: true)
    prefix_io = IO::Memory.new
    out_data = Bytes.new(101)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    diff_libzstd_flush(cctx, prefix_io, out_data, out_buf, data)
    prefix = prefix_io.to_slice.dup
    assert(diff_block_headers(prefix).none? { |hdr| hdr[0] },
      "Flush-with-input prefix has no final block")
    StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
      assert_equal(data, diff_decode_open_prefix(prefix, chunk),
        "StreamingDecoder end_input accepts Flush-with-input prefix chunk=#{chunk}")
      assert_equal(data, diff_libzstd_decode_open(prefix, chunk),
        "LibZstd Dctx end_input accepts Flush-with-input prefix chunk=#{chunk}")
    end
    diff_cli_decompress_open_prefix(prefix, data)

    tail_io = IO::Memory.new
    loop do
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf,
        Zstd::LibZstd::InBuffer.new(Bytes.empty),
        Zstd::LibZstd::EndDirective::End)
      tail_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      break if remaining == 0
      flunk "LibZstd End after Flush made no progress" if out_buf.pos == 0
    end
    cctx.free
    frame = IO::Memory.new
    frame.write(prefix)
    frame.write(tail_io.to_slice)
    assert_equal(data, zstd_cli_decompress(frame.to_slice.dup),
      "CLI decodes completed Flush-with-input frame")
  end
end

describe "streaming differential open frames without ZSTD_e_end" do
  it "decodes StreamingEncoder close prefixes with end_input across chunk splits" do
    diff_skip_unavailable
    data = diff_repetitive_payload(20_000)
    prefix = diff_streaming_encode_open(data, input_chunk: 4095,
      flush_at: [100, 5000, 12_000])
    headers = diff_block_headers(prefix)
    assert(headers.size >= 3, "open prefix has multiple flushed blocks")
    assert(headers.none? { |hdr| hdr[0] }, "open prefix has no final block")
    StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
      assert_equal(data, diff_decode_open_prefix(prefix, chunk),
        "StreamingDecoder end_input accepts open prefix chunk=#{chunk}")
    end
    # Strict finish must still reject the same open bytes.
    decoder = Zstd::StreamingDecoder.new
    diff_feed_all(decoder, prefix, 4095)
    loop do
      buffer = Bytes.new(4096)
      result = decoder.next_output(buffer)
      break unless result.output_full?
    end
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(4096)) }
  end

  it "CLI emits flushed plaintext then fails on open prefixes" do
    diff_skip_unavailable
    data = diff_repetitive_payload(20_000)
    [true, false].each do |checksum|
      prefix = diff_streaming_encode_open(data, input_chunk: 4095,
        flush_at: [100, 5000], checksum: checksum)
      diff_cli_decompress_open_prefix(prefix, data)
      # The same bytes plus the final block `ZSTD_e_end` would
      # add are a complete frame the CLI accepts cleanly.
      closed = diff_close_open_prefix(prefix, data, checksum)
      assert_equal(data, zstd_cli_decompress(closed),
        "CLI accepts open prefix once finalized (checksum=#{checksum})")
    end
  end

  it "decodes LibZstd flush-only streams with end_input and CLI byte oracle" do
    diff_skip_unavailable
    data = random_bytes(30_000, 1721_u64)
    # Continue + Flush, never End: the libzstd stream shape the
    # CLI cannot produce (see file header).
    prefix = diff_libzstd_encode(data, input_chunk: 4095,
      flush_at: [100, 9000, 20_000], checksum: true, end_frame: false)
    assert(diff_block_headers(prefix).none? { |hdr| hdr[0] },
      "flush-only prefix has no final block")
    StreamingDifferentialSpecHelpers::DIFF_CHUNK_SIZES.each do |chunk|
      assert_equal(data, diff_decode_open_prefix(prefix, chunk),
        "StreamingDecoder end_input accepts flush-only prefix chunk=#{chunk}")
      assert_equal(data, diff_libzstd_decode_open(prefix, chunk),
        "LibZstd Dctx end_input accepts flush-only prefix chunk=#{chunk}")
    end
    diff_cli_decompress_open_prefix(prefix, data)
  end
end

describe "streaming differential unsupported libzstd directives via CLI" do
  it "documents that CLI-produced ZSTD_e_flush open streams are unsupported" do
    diff_skip_unavailable
    # Deliberately unsupported differential aspect (see file
    # header): producing a stream with ZSTD_e_continue /
    # ZSTD_e_flush and no ZSTD_e_end from libzstd itself, and
    # feeding zstd.cr streaming output to a live
    # ZSTD_decompressStream, both require calling libzstd
    # directly. The pure-Crystal constraint forbids C bindings,
    # dlopen, and linking libzstd, and the zstd CLI cannot
    # substitute: it has no flush-during-stream flag, buffers a
    # whole stdin frame until EOF (close finishes the frame), and
    # has no open-ended decompression mode. The byte-level
    # equivalents are covered above: zstd.cr flush/close prefixes
    # accepted by StreamingDecoder/LibZstd end_input and emitted
    # (then rejected as premature) by the CLI.
    skip "zstd CLI cannot emit ZSTD_e_continue/ZSTD_e_flush open streams " \
         "or drive ZSTD_decompressStream; not testable via CLI without " \
         "C bindings (see spec/streaming_differential_spec.cr header)"
  end
end
