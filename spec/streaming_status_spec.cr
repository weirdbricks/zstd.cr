require "./spec_helper"
require "../src/zstd/streaming_encoder"
require "../src/zstd/streaming_decoder"
require "../src/zstd/libzstd_compat"

# Issue #11: unified streaming status/result model. These specs pin
# every status transition for representative encoder and decoder
# calls, the counts paired with each status, the alias predicates,
# and that corruption/unsupported/limit failures raise typed errors
# instead of returning a status.

describe "zstd streaming status model encoder transitions" do
  it "status model feed rests at need_more_input with counts paired" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(4096)
    result = encoder.feed(bytes_of("hello"), buffer)
    assert_equal(Zstd::StreamingEncoder::Status::NeedMoreInput, result.status, "feed status")
    assert_equal(5, result.input_consumed, "feed consumed")
    assert_equal(0, result.output_written, "feed written before any block")
    assert_equal(5, result.resume_input_offset, "feed resume cursor")
    assert(result.need_more_input?, "need_more_input?")
    assert(result.needs_more_input?, "needs_more_input? alias")
    assert(result.needs_input?, "needs_input? alias")
    assert(result.operation_complete?, "feed complete")
    assert(result.drained?, "feed drained")
    refute(result.output_full?, "feed not output full")
    refute(result.need_more_output?, "feed not need_more_output")
    refute(result.needs_more_output?, "feed not needs_more_output")
    refute(result.flush_complete?, "feed not flush complete")
    refute(result.frame_complete?, "feed not frame complete")
    refute(result.open_ended?, "feed not open ended")
    refute(result.closed?, "feed not closed")
    refute(result.terminal?, "feed not terminal")
    assert_equal(result.input_consumed, result.bytes_consumed, "feed bytes_consumed alias")
    assert_equal(result.output_written, result.bytes_produced, "feed bytes_produced alias")
  end

  it "status model feed backpressures at output_full while draining" do
    encoder = Zstd::StreamingEncoder.new
    payload = Bytes.new(200_000) { |i| (i % 251).to_u8 }
    buffer = Bytes.new(8)
    first = encoder.feed(payload, buffer)
    assert_equal(Zstd::StreamingEncoder::Status::NeedMoreOutput, first.status, "backpressure status")
    assert(first.output_full?, "output_full?")
    assert(first.need_more_output?, "need_more_output?")
    assert(first.needs_more_output?, "needs_more_output? alias")
    refute(first.operation_complete?, "not complete while pending")
    refute(first.drained?, "not drained while pending")
    refute(first.need_more_input?, "not need_more_input while pending")
    assert_equal(8, first.output_written, "cap filled exactly")
    assert(first.input_consumed > 0, "some input consumed")
    assert_equal(first.input_consumed, first.resume_input_offset, "resume equals consumed")
    assert_equal(first.input_consumed, first.bytes_consumed, "bytes_consumed alias")
    assert_equal(first.output_written, first.bytes_produced, "bytes_produced alias")
    # While the pending output still cannot drain, feed consumes
    # nothing and only drains.
    second = encoder.feed(payload[first.input_consumed, 100], buffer)
    assert_equal(0, second.input_consumed, "no consumption while pending")
    assert_equal(0, second.resume_input_offset, "resume zero while draining")
    assert(second.output_full? || second.output_written == 0, "still draining or done")
  end

  it "status model flush completes as flush_complete not need_more_input" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(1 << 20)
    encoder.feed(bytes_of("flush me please"), buffer)
    flushed = encoder.flush(buffer)
    assert_equal(Zstd::StreamingEncoder::Status::FlushComplete, flushed.status, "flush status")
    assert(flushed.flush_complete?, "flush_complete?")
    assert(flushed.operation_complete?, "flush operation complete")
    assert(flushed.drained?, "flush drained")
    refute(flushed.output_full?, "flush not output full")
    refute(flushed.need_more_output?, "flush not need_more_output")
    refute(flushed.needs_more_output?, "flush not needs_more_output")
    refute(flushed.need_more_input?, "flush is not need_more_input")
    refute(flushed.needs_more_input?, "flush is not needs_more_input")
    refute(flushed.frame_complete?, "flush not frame complete")
    refute(flushed.terminal?, "flush not terminal")
    assert_equal(0, flushed.input_consumed, "flush consumes nothing")
    assert_equal(0, flushed.resume_input_offset, "flush resume zero")
    assert(flushed.output_written > 0, "flush wrote the block")
    assert_equal(flushed.output_written, flushed.bytes_produced, "flush bytes_produced")
    # A repeated no-input flush is still FlushComplete with zero counts.
    again = encoder.flush(buffer)
    assert_equal(Zstd::StreamingEncoder::Status::FlushComplete, again.status, "repeat flush status")
    assert(again.flush_complete?, "repeat flush_complete?")
    assert_equal(0, again.output_written, "repeat flush writes nothing")
  end

  it "status model flush backpressures then completes on drain" do
    encoder = Zstd::StreamingEncoder.new
    encoder.feed(bytes_of("x" * 5000), Bytes.new(1 << 20))
    tiny = Bytes.new(4)
    first = encoder.flush(tiny)
    assert_equal(Zstd::StreamingEncoder::Status::NeedMoreOutput, first.status, "flush pending status")
    assert(first.output_full?, "flush pending output_full?")
    assert(first.need_more_output?, "flush pending need_more_output?")
    refute(first.flush_complete?, "flush not complete while pending")
    refute(first.operation_complete?, "flush not complete while pending")
    assert_equal(4, first.output_written, "tiny cap filled")
    result = first
    iterations = 0
    buffer = Bytes.new(4096)
    until result.flush_complete?
      result = encoder.flush(buffer)
      iterations += 1
      flunk "flush drain stalled" if iterations > 1000
    end
    assert(result.operation_complete?, "drained flush complete")
    assert_equal(0, result.input_consumed, "flush drain consumes nothing")
  end

  it "status model finish completes frame and close seals closed" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(4096)
    encoder.feed(bytes_of("finish me"), buffer)
    fin = encoder.finish(buffer)
    assert_equal(Zstd::StreamingEncoder::Status::FrameComplete, fin.status, "finish status")
    assert(fin.frame_complete?, "frame_complete?")
    assert(fin.terminal?, "finish terminal")
    assert(fin.operation_complete?, "finish operation complete")
    refute(fin.flush_complete?, "finish not flush complete")
    refute(fin.closed?, "finish not closed")
    assert_equal(0, fin.input_consumed, "finish consumes nothing")

    other = Zstd::StreamingEncoder.new
    other.feed(bytes_of("close me"), buffer)
    closed = other.close(buffer)
    assert_equal(Zstd::StreamingEncoder::Status::Closed, closed.status, "close status")
    assert(closed.closed?, "closed?")
    assert(closed.terminal?, "close terminal")
    assert(closed.operation_complete?, "close operation complete")
    refute(closed.frame_complete?, "close not frame complete")
    assert_equal(0, closed.input_consumed, "close consumes nothing")
    assert_equal(0, closed.resume_input_offset, "close resume zero")

    abandoned_enc = Zstd::StreamingEncoder.new
    abandoned_enc.feed(bytes_of("abandon me"), buffer)
    abandoned = abandoned_enc.abandon
    assert_equal(Zstd::StreamingEncoder::Status::Closed, abandoned.status, "abandon status")
    assert(abandoned.closed?, "abandon closed?")
    assert_equal(0, abandoned.output_written, "abandon writes nothing")
    assert_equal(0, abandoned.input_consumed, "abandon consumes nothing")
  end

  it "status model finish backpressures at output_full before frame_complete" do
    encoder = Zstd::StreamingEncoder.new
    encoder.feed(bytes_of("y" * 1000), Bytes.empty)
    tiny = Bytes.new(3)
    first = encoder.finish(tiny)
    assert(first.output_full?, "finish pending output_full?")
    assert(first.need_more_output?, "finish pending need_more_output?")
    refute(first.frame_complete?, "finish not complete while pending")
    refute(first.operation_complete?, "finish not complete while pending")
    assert_equal(3, first.output_written, "finish tiny cap filled")
    result = first
    buffer = Bytes.new(4096)
    until result.frame_complete?
      result = encoder.finish(buffer)
    end
    assert(result.terminal?, "finish terminal after drain")
  end

  it "status model encoder and decoder status enums alias each other" do
    assert_equal(Zstd::StreamingEncoder::Status::NeedMoreInput,
      Zstd::StreamingEncoder::Status::NeedsInput, "encoder NeedsInput alias")
    assert_equal(Zstd::StreamingEncoder::Status::NeedMoreOutput,
      Zstd::StreamingEncoder::Status::OutputFull, "encoder OutputFull alias")
    assert_equal(Zstd::StreamingDecoder::Status::NeedsInput,
      Zstd::StreamingDecoder::Status::NeedMoreInput, "decoder NeedMoreInput alias")
    assert_equal(Zstd::StreamingDecoder::Status::OutputFull,
      Zstd::StreamingDecoder::Status::NeedMoreOutput, "decoder NeedMoreOutput alias")
    assert(Zstd::StreamingEncoder::Status::NeedMoreOutput.output_full?, "enum output_full?")
    assert(Zstd::StreamingEncoder::Status::NeedMoreOutput.need_more_output?, "enum need_more_output?")
    assert(Zstd::StreamingEncoder::Status::NeedMoreInput.needs_input?, "enum needs_input?")
    assert(Zstd::StreamingEncoder::Status::NeedMoreInput.need_more_input?, "enum need_more_input?")
    assert(Zstd::StreamingEncoder::Status::FlushComplete.flush_complete?, "enum flush_complete?")
    assert(Zstd::StreamingDecoder::Status::NeedsInput.need_more_input?, "decoder enum need_more_input?")
    assert(Zstd::StreamingDecoder::Status::OutputFull.need_more_output?, "decoder enum need_more_output?")
  end

  it "status model encoder IO flush overload reports flush_complete" do
    encoder = Zstd::StreamingEncoder.new
    encoder.feed(bytes_of("io flush payload"), IO::Memory.new)
    out_io = IO::Memory.new
    result = encoder.flush(out_io)
    assert_equal(Zstd::StreamingEncoder::Status::FlushComplete, result.status, "io flush status")
    assert(result.flush_complete?, "io flush_complete?")
    assert_equal(out_io.size, result.output_written, "io flush written count")
  end

  it "status model encoder flush_into honours cap and reports flush_complete" do
    encoder = Zstd::StreamingEncoder.new
    encoder.feed(bytes_of("capped flush payload"), Bytes.new(4096))
    buffer = Bytes.new(4096)
    result = encoder.flush_into(buffer, 4096)
    assert(result.flush_complete?, "flush_into flush_complete?")
    assert(result.output_written > 0, "flush_into wrote")
    assert(result.output_written <= 4096, "flush_into within cap")
  end
end

describe "zstd streaming status model decoder transitions" do
  it "status model decoder needs_input when drained and awaiting input" do
    data = bytes_of("decoder needs input payload " * 20)
    compressed = Zstd.compress(data)
    decoder = Zstd::StreamingDecoder.new
    small = Bytes.new(16)
    result = decoder.feed(compressed[0, 10], small)
    assert(result.need_more_input? || result.output_full?, "partial feed status")
    # Drain everything produced so far.
    loop do
      break unless result.output_full?
      result = decoder.next_output(small)
    end
    assert_equal(Zstd::StreamingDecoder::Status::NeedsInput, result.status, "needs input status")
    assert(result.need_more_input?, "need_more_input?")
    assert(result.needs_input?, "needs_input? alias")
    assert(result.needs_more_input?, "needs_more_input? alias")
    assert(result.operation_complete?, "drained operation complete")
    assert(result.drained?, "drained?")
    refute(result.output_full?, "not output full")
    refute(result.need_more_output?, "not need_more_output")
    refute(result.needs_more_output?, "not needs_more_output")
    refute(result.flush_complete?, "decoder never flush_complete")
    refute(result.frame_complete?, "not frame complete")
    refute(result.open_ended?, "not open ended")
    refute(result.closed?, "decoder never closed")
    refute(result.terminal?, "needs_input not terminal")
    assert_equal(result.input_consumed, result.bytes_consumed, "bytes_consumed alias")
    assert_equal(result.output_produced, result.bytes_produced, "bytes_produced alias")
  end

  it "status model decoder output_full while backpressured then drains" do
    data = bytes_of("output full payload " * 200)
    compressed = Zstd.compress(data)
    decoder = Zstd::StreamingDecoder.new
    tiny = Bytes.new(8)
    result = decoder.feed(compressed, tiny)
    assert_equal(Zstd::StreamingDecoder::Status::OutputFull, result.status, "output full status")
    assert(result.output_full?, "output_full?")
    assert(result.need_more_output?, "need_more_output?")
    assert(result.needs_more_output?, "needs_more_output? alias")
    refute(result.operation_complete?, "not complete while pending")
    refute(result.drained?, "not drained while pending")
    refute(result.need_more_input?, "not need_more_input")
    assert_equal(8, result.output_produced, "tiny cap filled")
    assert_equal(result.output_produced, result.bytes_produced, "bytes_produced alias")
    assert_equal(result.input_consumed, result.bytes_consumed, "bytes_consumed alias")
    # next_output drains without new input.
    drained = decoder.next_output(Bytes.new(4096))
    assert(drained.output_produced > 0, "next_output produced")
    assert(drained.operation_complete? || drained.output_full?, "drain progress status")
  end

  it "status model decoder frame_complete on finished frame" do
    data = bytes_of("frame complete payload")
    compressed = Zstd.compress(data)
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(4096)
    result = decoder.feed(compressed, buffer)
    assert_equal(Zstd::StreamingDecoder::Status::FrameComplete, result.status, "frame complete status")
    assert(result.frame_complete?, "frame_complete?")
    assert(result.terminal?, "frame complete terminal")
    assert(result.operation_complete?, "frame complete operation complete")
    refute(result.open_ended?, "not open ended")
    assert_equal(data.size, result.output_produced, "produced all")
    assert_equal(compressed.size, result.input_consumed, "consumed all")
    # Strict finish after completion repeats FrameComplete, zero counts.
    again = decoder.finish(buffer)
    assert(again.frame_complete?, "repeat finish frame complete")
    assert_equal(0, again.input_consumed, "repeat finish consumed zero")
    assert_equal(0, again.output_produced, "repeat finish produced zero")
  end

  it "status model decoder open_ended via end_input on flushed stream" do
    encoder = Zstd::StreamingEncoder.new(checksum: false)
    buffer = Bytes.new(8192)
    encoder.feed(bytes_of("open ended payload " * 10), buffer)
    flushed = encoder.flush(buffer)
    assert(flushed.flush_complete?, "encoder flush complete precondition")
    wire = buffer[0, flushed.output_written].dup
    decoder = Zstd::StreamingDecoder.new
    out_buf = Bytes.new(8192)
    fed = decoder.feed(wire, out_buf)
    assert(fed.operation_complete? || fed.output_full?, "fed open wire")
    result = decoder.end_input(out_buf)
    # Drain if backpressured first.
    while result.output_full?
      result = decoder.end_input(out_buf)
    end
    assert_equal(Zstd::StreamingDecoder::Status::OpenEnded, result.status, "open ended status")
    assert(result.open_ended?, "open_ended?")
    assert(result.terminal?, "open ended terminal")
    assert(result.operation_complete?, "open ended operation complete")
    refute(result.frame_complete?, "open ended not frame complete")
    assert(decoder.open_ended?, "decoder flag open ended")
    assert(decoder.finished?, "decoder finished after end_input")
  end

  it "status model decoder multi-frame completes per frame" do
    first = Zstd.compress(bytes_of("first frame payload"))
    second = Zstd.compress(bytes_of("second frame payload"))
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(4096)
    result = decoder.feed(first, buffer)
    assert(result.frame_complete?, "first frame complete")
    assert_equal(bytes_of("first frame payload"), buffer[0, result.output_produced].dup, "first payload")
    result = decoder.feed(second, buffer)
    assert(result.frame_complete?, "second frame complete")
    assert_equal(2, decoder.frames_completed, "two frames completed")
  end

  it "status model decoder finish backpressures at output_full before frame_complete" do
    data = bytes_of("z" * 5000)
    compressed = Zstd.compress(data, checksum: false)
    decoder = Zstd::StreamingDecoder.new
    tiny = Bytes.new(10)
    result = decoder.feed(compressed, tiny)
    assert(result.output_full?, "feed output full precondition")
    collected = IO::Memory.new
    collected.write(tiny[0, result.output_produced]) if result.output_produced > 0
    loop do
      buffer = Bytes.new(10)
      result = decoder.finish(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if result.frame_complete?
      assert(result.output_full?, "finish repeats output_full while draining")
    end
    assert_equal(data, collected.to_slice.dup, "finish drain payload")
  end
end

describe "zstd streaming status model typed errors" do
  it "status model corruption raises typed error not a status" do
    compressed = Zstd.compress(bytes_of("corrupt me please, corrupt me")).dup
    compressed[12] = (compressed[12] ^ 0xFF_u8)
    decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::CorruptionError) do
      decoder.feed(compressed, Bytes.new(4096))
    end
    # Truncated strict finish is corruption, not frame_complete/needs_input.
    truncated = Zstd.compress(bytes_of("truncate me"))
    short = truncated[0, truncated.size - 2]
    dec2 = Zstd::StreamingDecoder.new
    dec2.feed(short, Bytes.new(4096))
    assert_raises(Zstd::CorruptionError) { dec2.finish(Bytes.new(4096)) }
  end

  it "status model limit raises typed error not a status" do
    compressed = Zstd.compress(bytes_of("limit payload " * 100))
    decoder = Zstd::StreamingDecoder.new(max_size: 16)
    assert_raises(Zstd::LimitError) do
      decoder.feed(compressed, Bytes.new(4096))
    end
    window_dec = Zstd::StreamingDecoder.new(max_window_size: 1024_u64)
    big = Zstd.compress(bytes_of("window payload " * 500), level: 19)
    if Zstd.frame_info(big).window_size > 1024_u64
      assert_raises(Zstd::LimitError) do
        window_dec.feed(big, Bytes.new(4096))
      end
    end
  end

  it "status model unsupported dictionary id raises typed error not a status" do
    # Build a frame declaring a nonzero dictionary id by compressing
    # with a formatted dictionary if available; otherwise craft the
    # minimal header the streaming decoder rejects as unsupported.
    # Reuse the decoder spec fixture approach: a compressed frame
    # whose header dictionary-id flag is set with a nonzero id and no
    # dictionary configured raises UnsupportedError.
    frame = dictionary_id_frame_for_status_spec
    decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::UnsupportedError) do
      decoder.feed(frame, Bytes.new(4096))
    end
  end

  it "status model libzstd adapter maps statuses and keeps typed errors" do
    cctx = Zstd::LibZstd.create_cctx(checksum: false)
    inn = Zstd::LibZstd::InBuffer.new(bytes_of("adapter payload " * 10))
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(8192))
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Continue)
    assert_equal(0, remaining, "continue drained returns 0")
    out_buf.reset
    inn2 = Zstd::LibZstd::InBuffer.new(Bytes.empty)
    remaining = cctx.compress_stream2(out_buf, inn2, Zstd::LibZstd::EndDirective::Flush)
    assert_equal(0, remaining, "flush drained returns 0")
    assert_equal(inn2.size, inn2.pos, "flush consumed no new input")
    cctx.free

    # Decoder adapter: Hint -> needs input vocabulary, counts paired.
    data = bytes_of("adapter decode payload")
    compressed = Zstd.compress(data)
    dctx = Zstd::LibZstd.create_dctx
    result = dctx.decompress_stream(Bytes.new(4096), compressed)
    assert(result.frame_complete?, "adapter frame complete")
    assert(result.terminal?, "adapter terminal")
    assert(result.operation_complete?, "adapter operation complete")
    assert_equal(compressed.size, result.input_consumed, "adapter consumed")
    assert_equal(data.size, result.output_produced, "adapter produced")
    assert_equal(result.input_consumed, result.bytes_consumed, "adapter bytes_consumed")
    assert_equal(result.output_produced, result.bytes_produced, "adapter bytes_produced")
    refute(result.need_more_input?, "adapter not hint after completion")
    dctx.free

    # Typed errors stay typed through the adapter and are recorded.
    bad = Zstd.compress(bytes_of("adapter corrupt payload")).dup
    bad[10] = (bad[10] ^ 0xFF_u8)
    dctx2 = Zstd::LibZstd.create_dctx
    assert_raises(Zstd::CorruptionError) do
      dctx2.decompress_stream(Bytes.new(4096), bad)
    end
    assert(Zstd::LibZstd.is_error(dctx2.last_error), "adapter recorded corruption")
    assert_equal("Corrupted block detected", Zstd::LibZstd.get_error_name(dctx2.last_error), "adapter error name")
    dctx2.free
  end

  it "status model libzstd adapter output_full maps from decoder" do
    data = bytes_of("adapter output full " * 100)
    compressed = Zstd.compress(data)
    dctx = Zstd::LibZstd.create_dctx
    result = dctx.decompress_stream(Bytes.new(8), compressed)
    assert(result.output_full?, "adapter output_full?")
    assert(result.need_more_output?, "adapter need_more_output?")
    refute(result.operation_complete?, "adapter not complete while full")
    refute(result.drained?, "adapter not drained while full")
    # Drain via next_output on the struct form.
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(8192))
    drained = dctx.next_output(out_buf)
    assert(drained.output_produced > 0 || drained.frame_complete?, "adapter drain progress")
    dctx.free
  end
end

# trivia helper defined at top level for the unsupported spec
def dictionary_id_frame_for_status_spec : Bytes
  io = IO::Memory.new
  io.write_byte(0x28_u8); io.write_byte(0xB5_u8); io.write_byte(0x2F_u8); io.write_byte(0xFD_u8) # magic
  # descriptor: FCS flag 0, single-segment 0, checksum 0, DictID flag 1 (1 byte id = 1)
  io.write_byte(0x01_u8)
  io.write_byte(0x00_u8) # window descriptor
  io.write_byte(0x01_u8) # dictionary id = 1
  # one raw last block header + no payload needed: decoder rejects at header completion
  io.write_byte(0x01_u8); io.write_byte(0x00_u8); io.write_byte(0x00_u8)
  io.to_slice.dup
end
