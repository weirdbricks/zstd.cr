require "./spec_helper"
require "../src/zstd/libzstd_compat"

describe "Zstd::LibZstd adapter level bounds and error helpers" do
  it "exposes min/max clevel matching the library range" do
    assert_equal(-131_072, Zstd::LibZstd.min_clevel, "min level")
    assert_equal(22, Zstd::LibZstd.max_clevel, "max level")
    assert_equal(Zstd::MIN_LEVEL, Zstd::LibZstd.min_clevel, "min matches constants")
    assert_equal(Zstd::MAX_LEVEL, Zstd::LibZstd.max_clevel, "max matches constants")
  end

  it "rejects out_buf-of-range levels at creation and set_level" do
    assert_raises(ArgumentError) do
      Zstd::LibZstd.create_cctx(level: Zstd::LibZstd.min_clevel - 1)
    end
    assert_raises(ArgumentError) do
      Zstd::LibZstd.create_cctx(level: Zstd::LibZstd.max_clevel + 1)
    end
    cctx = Zstd::LibZstd.create_cctx(level: Zstd::LibZstd.min_clevel)
    assert_equal(Zstd::LibZstd.min_clevel, cctx.level, "min level accepted")
    cctx.free
    cctx = Zstd::LibZstd.create_cctx(level: Zstd::LibZstd.max_clevel)
    assert_equal(Zstd::LibZstd.max_clevel, cctx.level, "max level accepted")
    assert_raises(ArgumentError) { cctx.set_level(Zstd::LibZstd.max_clevel + 1) }
    assert_raises(ArgumentError) { cctx.set_level(Zstd::LibZstd.min_clevel - 1) }
    cctx.set_level(19)
    assert_equal(19, cctx.level, "valid set_level applies")
    cctx.free
  end

  it "defaults to the library default level and checksum on" do
    cctx = Zstd::LibZstd.create_cctx
    assert_equal(Zstd::DEFAULT_LEVEL, cctx.level, "default level")
    assert(cctx.checksum_enabled?, "checksum on by default")
    cctx.free
    cctx = Zstd::LibZstd.create_cctx(checksum: false)
    refute(cctx.checksum_enabled?, "checksum off mirrors libzstd default")
    cctx.free
  end

  it "maps exceptions to libzstd-style error names" do
    assert_equal("Corrupted block detected",
      Zstd::LibZstd.get_error_name(Zstd::CorruptionError.new("x")), "corruption name")
    assert_equal("Unsupported frame parameter",
      Zstd::LibZstd.get_error_name(Zstd::UnsupportedError.new("x")), "unsupported name")
    assert_equal("Frame requires too much memory for decoding",
      Zstd::LibZstd.get_error_name(Zstd::LimitError.new("x")), "limit name")
    assert_equal("Unknown frame descriptor",
      Zstd::LibZstd.get_error_name(Zstd::Error.new("x")), "generic name")
    assert_equal("No error detected",
      Zstd::LibZstd.get_error_name(nil), "no-error name")
  end

  it "is_error is true only for a recorded error" do
    refute(Zstd::LibZstd.is_error(nil), "nil is not an error")
    assert(Zstd::LibZstd.is_error(Zstd::CorruptionError.new("x")), "corruption is an error")
    assert(Zstd::LibZstd.is_error(Zstd::LimitError.new("x")), "limit is an error")
  end

  it "reports dstream and cstream out_buf sizes" do
    assert_equal(131_072, Zstd::LibZstd.dstream_out_size, "dstream out_buf size")
    assert(Zstd::LibZstd.cstream_out_size >= 131_072, "cstream out_buf size covers a block")
    dctx = Zstd::LibZstd.create_dctx
    assert_equal(131_072, dctx.dstream_out_size, "dctx dstream out_buf size")
    assert_equal(131_072, Zstd::LibZstd::Dctx.dstream_out_size, "class dstream out_buf size")
    dctx.free
  end
end

describe "Zstd::LibZstd InBuffer and OutBuffer cursors" do
  it "defaults size to the slice and pos to zero" do
    data = Bytes.new(8)
    inn = Zstd::LibZstd::InBuffer.new(data)
    assert_equal(8, inn.size, "input size default")
    assert_equal(0, inn.pos, "input pos default")
    assert_equal(8, inn.remaining_size, "input remaining default")
    out_buf = Zstd::LibZstd::OutBuffer.new(data)
    assert_equal(8, out_buf.size, "output size default")
    assert_equal(0, out_buf.pos, "output pos default")
    assert_equal(8, out_buf.remaining_size, "output remaining default")
  end

  it "honors an explicit size and pos window" do
    data = Bytes.new(16, &.to_u8)
    inn = Zstd::LibZstd::InBuffer.new(data, 10, 4)
    assert_equal(6, inn.remaining_size, "input remaining with pos")
    assert_equal(Bytes[4, 5, 6, 7, 8, 9], inn.remaining, "input remaining bytes")
    out_buf = Zstd::LibZstd::OutBuffer.new(data, 12, 4)
    assert_equal(8, out_buf.remaining_size, "output remaining with pos")
    inn.reset
    assert_equal(0, inn.pos, "reset rewinds input pos")
  end

  it "rejects a size or pos outside the slice" do
    data = Bytes.new(4)
    assert_raises(ArgumentError) { Zstd::LibZstd::InBuffer.new(data, 5) }
    assert_raises(ArgumentError) { Zstd::LibZstd::InBuffer.new(data, -1) }
    assert_raises(ArgumentError) { Zstd::LibZstd::InBuffer.new(data, 4, 5) }
    assert_raises(ArgumentError) { Zstd::LibZstd::InBuffer.new(data, 4, -1) }
    assert_raises(ArgumentError) { Zstd::LibZstd::OutBuffer.new(data, 5) }
    assert_raises(ArgumentError) { Zstd::LibZstd::OutBuffer.new(data, 2, 3) }
  end
end

describe "Zstd::LibZstd CCtx compress_stream2" do
  it "continues and ends a frame with struct buffers advancing pos" do
    input = bytes_of("hello hello hello hello hello")
    cctx = Zstd::LibZstd.create_cctx(level: 3)
    out_data = Bytes.new(4096)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(input)
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Continue)
    assert_equal(0, remaining, "continue with everything drained returns 0")
    assert_equal(input.size, inn.pos, "continue consumed all input")
    compressed_so_far = out_buf.pos
    assert_equal(0, compressed_so_far, "no block yet from a short continue")
    out_buf.reset
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "end returns 0 when fully drained")
    frame = out_data[0, compressed_so_far].dup + out_data[0, out_buf.pos]
    assert_equal(input, Zstd.decompress(frame), "adapter frame decompresses")
    cctx.free
  end

  it "ends a frame in one call when input is passed with End" do
    input = bytes_of("one-shot end payload " * 40)
    cctx = Zstd::LibZstd.create_cctx
    out_data = Bytes.new(8192)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(input)
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "single end call drains")
    assert_equal(input.size, inn.pos, "end consumed the input")
    assert_equal(input, Zstd.decompress(out_data[0, out_buf.pos]),
      "end-with-input frame decompresses")
    cctx.free
  end

  it "flushes a partial block decodable incrementally and continues" do
    part1 = bytes_of("flush me now " * 10)
    part2 = bytes_of(" and then some " * 10)
    cctx = Zstd::LibZstd.create_cctx
    dctx = Zstd::LibZstd.create_dctx
    out_data = Bytes.new(8192)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn1 = Zstd::LibZstd::InBuffer.new(part1)
    cctx.compress_stream2(out_buf, inn1, Zstd::LibZstd::EndDirective::Continue)
    flushed_so_far = out_buf.pos
    remaining = cctx.compress_stream2(out_buf, Zstd::LibZstd::InBuffer.new(Bytes.empty),
      Zstd::LibZstd::EndDirective::Flush)
    assert_equal(0, remaining, "flush fully drained")
    flushed = out_data[0, out_buf.pos].dup
    assert(flushed.size > flushed_so_far, "flush emitted bytes")
    dec_data = Bytes.new(8192)
    dout_buf = Zstd::LibZstd::OutBuffer.new(dec_data)
    result = dctx.decompress_stream(dout_buf, Zstd::LibZstd::InBuffer.new(flushed))
    assert_equal(part1, dec_data[0, dout_buf.pos], "flushed block decoded incrementally")
    refute(result.frame_complete?, "flush does not complete the frame")
    assert(result.need_more_input?, "adapter flushed block needs more input")
    refute(result.open_ended?, "flushed block is not an open end")
    inn2 = Zstd::LibZstd::InBuffer.new(part2)
    cctx.compress_stream2(out_buf, inn2, Zstd::LibZstd::EndDirective::Continue)
    tail_from = out_buf.pos
    remaining = cctx.compress_stream2(out_buf, Zstd::LibZstd::InBuffer.new(Bytes.empty),
      Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "end after flush drains")
    tail = out_data[tail_from, out_buf.pos - tail_from].dup
    dinn = Zstd::LibZstd::InBuffer.new(tail)
    dout_buf.reset
    result = dctx.decompress_stream(dout_buf, dinn)
    assert(result.frame_complete?, "end completes the frame")
    assert(result.terminal?, "end result terminal")
    assert_equal(result.bytes_consumed, result.input_consumed, "adapter bytes_consumed alias")
    assert_equal(result.bytes_produced, result.output_produced, "adapter bytes_produced alias")
    assert_equal(part2, dec_data[0, dout_buf.pos], "post-flush bytes decoded")
    cctx.free
    dctx.free
  end

  it "feeds offered input with Flush and decodes the flushed block" do
    input = bytes_of("flush offered input now")
    assert_equal(23, input.size, "fixture is the issue's 23-byte input")
    cctx = Zstd::LibZstd.create_cctx
    out_data = Bytes.new(4096)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(input)
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Flush)
    assert_equal(0, remaining, "Flush with ample output drains")
    assert_equal(input.size, inn.pos, "Flush consumed all offered input")
    assert(out_buf.pos > 0, "Flush emitted a flushed block")
    frame = out_data[0, out_buf.pos].dup
    dctx = Zstd::LibZstd.create_dctx
    dec_data = Bytes.new(4096)
    dout_buf = Zstd::LibZstd::OutBuffer.new(dec_data)
    dinn = Zstd::LibZstd::InBuffer.new(frame)
    result = dctx.decompress_stream(dout_buf, dinn)
    assert_equal(input, dec_data[0, dout_buf.pos],
      "flushed block decodes to the offered input")
    refute(result.frame_complete?, "Flush does not complete the frame")
    assert_equal(0, dinn.remaining_size, "Dctx consumed the flushed prefix")
    dout_buf.reset
    ended = dctx.end_input(dout_buf)
    assert(ended.open_ended?, "flushed prefix is accepted as an open end")
    cctx.free
    dctx.free
  end

  it "feeds a short input with Flush under a partial output cap and drains" do
    input = bytes_of("flush offered input now")
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    out_data = Bytes.new(8)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    first = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Flush)
    collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
    assert(first > 0, "Flush under a partial output cap reports remaining output")
    assert_equal(input.size, inn.pos, "first Flush absorbed all offered input")
    steps = 1
    loop do
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Flush)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      steps += 1
      break if remaining == 0
      assert(remaining > 0, "incomplete Flush returns a nonzero remainder")
      flunk("Flush drain loop did not terminate") if steps > 1_000
    end
    assert(steps > 1, "partial output cap forced repeated Flush calls")
    assert_equal(0, inn.remaining_size, "Flush returned 0 only after draining")
    prefix = collected.to_slice.dup
    dctx = Zstd::LibZstd.create_dctx
    dec_data = Bytes.new(4096)
    dec_io = IO::Memory.new
    dout_buf = Zstd::LibZstd::OutBuffer.new(dec_data)
    dinn = Zstd::LibZstd::InBuffer.new(prefix)
    loop do
      dout_buf.reset
      result = dctx.decompress_stream(dout_buf, dinn)
      dec_io.write(dec_data[0, dout_buf.pos]) if dout_buf.pos > 0
      break if dinn.remaining_size == 0 && !result.output_full?
    end
    dout_buf.reset
    ended = dctx.end_input(dout_buf)
    dec_io.write(dec_data[0, dout_buf.pos]) if dout_buf.pos > 0
    assert(ended.open_ended?, "partial-cap Flush prefix is accepted as an open end")
    assert_equal(input, dec_io.to_slice.dup, "partial-cap Flush prefix decodes to the input")
    cctx.free
    dctx.free
  end

  it "feeds large input with Flush under tiny output caps and drains" do
    input = random_bytes(300_000, 53_u64)
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    out_data = Bytes.new(101)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    first = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Flush)
    collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
    assert(first > 0, "Flush with partial input absorption reports remaining work")
    assert(inn.pos > 0 && inn.pos < input.size,
      "first Flush absorbed part of the offered input under backpressure")
    steps = 1
    loop do
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Flush)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      steps += 1
      break if remaining == 0
      assert(remaining > 0, "incomplete Flush returns a nonzero remainder")
      flunk("Flush loop did not terminate") if steps > 20_000
    end
    assert(steps > 1, "tiny output caps forced repeated Flush calls")
    assert_equal(0, inn.remaining_size, "Flush returned 0 only after input was absorbed")
    assert_equal(input.size, inn.pos, "repeated Flush consumed all input")
    prefix = collected.to_slice.dup
    dctx = Zstd::LibZstd.create_dctx
    dec_data = Bytes.new(1_000_000)
    dec_io = IO::Memory.new
    dout_buf = Zstd::LibZstd::OutBuffer.new(dec_data)
    dinn = Zstd::LibZstd::InBuffer.new(prefix)
    loop do
      dout_buf.reset
      result = dctx.decompress_stream(dout_buf, dinn)
      dec_io.write(dec_data[0, dout_buf.pos]) if dout_buf.pos > 0
      break if dinn.remaining_size == 0 && !result.output_full?
    end
    dout_buf.reset
    ended = dctx.end_input(dout_buf)
    dec_io.write(dec_data[0, dout_buf.pos]) if dout_buf.pos > 0
    assert(ended.open_ended?, "large Flush prefix is accepted as an open end")
    assert_equal(input, dec_io.to_slice.dup, "large Flush prefix decodes to the input")
    cctx.free
    dctx.free
  end

  it "reports remaining to flush under tiny output windows and drains" do
    input = random_bytes(300_000, 7_u64)
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    out_data = Bytes.new(1024)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    steps = 0
    loop do
      out_buf.reset
      directive = inn.pos < input.size ? Zstd::LibZstd::EndDirective::Continue : Zstd::LibZstd::EndDirective::End
      remaining = cctx.compress_stream2(out_buf, inn, directive)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      steps += 1
      break if directive == Zstd::LibZstd::EndDirective::End && remaining == 0
      flunk("adapter loop did not terminate") if steps > 10_000
    end
    assert(steps > 1, "tiny windows forced multiple calls")
    assert_equal(input, Zstd.decompress(collected.to_slice.dup),
      "tiny-window stream decompresses to the input")
    cctx.free
  end

  it "end with a larger-than-window input still completes over repeats" do
    input = random_bytes(300_000, 11_u64)
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    out_data = Bytes.new(4096)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    steps = 0
    loop do
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      steps += 1
      break if remaining == 0
      flunk("end loop did not terminate") if steps > 10_000
    end
    assert_equal(0, inn.remaining_size, "End returned 0 only after input was consumed")
    assert_equal(input.size, inn.pos, "repeated end consumed all input")
    assert_equal(input, Zstd.decompress(collected.to_slice.dup),
      "end-only stream decompresses to the input")
    cctx.free
  end

  it "keeps End pending across partial input absorption until the frame is complete" do
    input = random_bytes(300_000, 41_u64)
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    small_data = Bytes.new(4096)
    small_buf = Zstd::LibZstd::OutBuffer.new(small_data)
    first = cctx.compress_stream2(small_buf, inn, Zstd::LibZstd::EndDirective::End)
    collected.write(small_data[0, small_buf.pos]) if small_buf.pos > 0
    assert(first > 0, "first End with a small window reports remaining work")
    assert(inn.pos > 0 && inn.pos < input.size,
      "first End absorbed part of the input under backpressure")
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(collected.to_slice.dup)
    end

    ample_data = Bytes.new(1_000_000)
    ample_buf = Zstd::LibZstd::OutBuffer.new(ample_data)
    second = cctx.compress_stream2(ample_buf, inn, Zstd::LibZstd::EndDirective::End)
    collected.write(ample_data[0, ample_buf.pos]) if ample_buf.pos > 0
    assert_equal(0, second, "second End with ample output completes the frame")
    assert_equal(0, inn.remaining_size, "second End consumed the input tail")
    assert_equal(input, Zstd.decompress(collected.to_slice.dup),
      "accumulated multi-call End frame decodes to the input")
    cctx.free
  end

  it "returns nonzero from every incomplete End call under tiny output windows" do
    input = random_bytes(300_000, 43_u64)
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    out_data = Bytes.new(1024)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    steps = 0
    saw_pending_after_input = false
    loop do
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      steps += 1
      break if remaining == 0
      assert(remaining > 0, "incomplete End returns a nonzero remainder")
      saw_pending_after_input = true if inn.remaining_size == 0
      flunk("End loop did not terminate") if steps > 10_000
    end
    assert(steps > 1, "tiny windows forced repeated End calls")
    assert(saw_pending_after_input,
      "End stayed pending after the input was absorbed while output drained")
    assert_equal(0, inn.remaining_size, "zero return only after input was consumed")
    assert_equal(input, Zstd.decompress(collected.to_slice.dup),
      "repeated-End stream decodes to the input")
    cctx.free
  end

  it "rejects Continue and Flush while End is pending without moving cursors" do
    input = random_bytes(300_000, 47_u64)
    cctx = Zstd::LibZstd.create_cctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(input)
    out_data = Bytes.new(4096)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    first = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
    collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
    assert(first > 0, "first End leaves work pending")
    assert(inn.pos > 0 && inn.pos < input.size,
      "first End absorbed part of the input")
    in_pos = inn.pos
    out_buf.reset
    out_buf.pos = 16

    assert_raises(Zstd::Error) do
      cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Continue)
    end
    assert_equal(in_pos, inn.pos, "Continue rejection leaves input cursor")
    assert_equal(16, out_buf.pos, "Continue rejection leaves output cursor")
    assert(Zstd::LibZstd.is_error(cctx.last_error),
      "rejected Continue is recorded as an error")

    assert_raises(Zstd::Error) do
      cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Flush)
    end
    assert_equal(in_pos, inn.pos, "Flush rejection leaves input cursor")
    assert_equal(16, out_buf.pos, "Flush rejection leaves output cursor")
    assert(Zstd::LibZstd.is_error(cctx.last_error),
      "rejected Flush is recorded as an error")

    ample_data = Bytes.new(1_000_000)
    ample_buf = Zstd::LibZstd::OutBuffer.new(ample_data)
    steps = 0
    loop do
      ample_buf.reset
      remaining = cctx.compress_stream2(ample_buf, inn, Zstd::LibZstd::EndDirective::End)
      collected.write(ample_data[0, ample_buf.pos]) if ample_buf.pos > 0
      steps += 1
      break if remaining == 0
      flunk("pending End loop did not terminate") if steps > 100
    end
    assert_equal(0, inn.remaining_size, "pending End consumed the input tail")
    assert_equal(input, Zstd.decompress(collected.to_slice.dup),
      "frame still decodes after rejected transitions")
    cctx.free
  end

  it "respects a nonzero output pos prefix" do
    input = bytes_of("prefix payload " * 20)
    cctx = Zstd::LibZstd.create_cctx
    out_data = Bytes.new(4096, 0xEE_u8)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data, out_data.size, 32)
    inn = Zstd::LibZstd::InBuffer.new(input)
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "end drains")
    assert_equal(32, out_data[0, 32].count(0xEE_u8), "prefix untouched")
    expected = Zstd::LibZstd.create_cctx
    exp_data = Bytes.new(4096)
    exp_out = Zstd::LibZstd::OutBuffer.new(exp_data)
    expected.compress_stream2(exp_out, Zstd::LibZstd::InBuffer.new(input),
      Zstd::LibZstd::EndDirective::End)
    assert_equal(exp_data[0, exp_out.pos], out_data[32, out_buf.pos - 32],
      "pos-offset frame matches pos-zero frame")
    assert_equal(input, Zstd.decompress(out_data[32, out_buf.pos - 32]),
      "offset frame decompresses")
    cctx.free
    expected.free
  end

  it "respects a nonzero input pos" do
    backing = bytes_of("SKIP" + "real payload " * 10)
    cctx = Zstd::LibZstd.create_cctx
    inn = Zstd::LibZstd::InBuffer.new(backing, backing.size, 4)
    out_data = Bytes.new(4096)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "end drains")
    assert_equal(backing.size, inn.pos, "consumed to size")
    payload = backing[4, backing.size - 4]
    assert_equal(payload, Zstd.decompress(out_data[0, out_buf.pos]),
      "only the pos..size tail was compressed")
    cctx.free
  end

  it "convenience Bytes overload reports consumed and written counts" do
    input = bytes_of("convenience overload payload " * 5)
    cctx = Zstd::LibZstd.create_cctx
    out_data = Bytes.new(4096)
    remaining = cctx.compress_stream2(out_data, input,
      Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "bytes overload end drains")
    assert_equal(input.size, cctx.last_input_consumed, "bytes overload consumed")
    assert(cctx.last_output_written > 0, "bytes overload wrote output")
    assert_equal(input, Zstd.decompress(out_data[0, cctx.last_output_written]),
      "bytes overload frame decompresses")
    cctx.free
  end

  it "reset reuses the context for a second frame and set_level needs reset mid-frame" do
    cctx = Zstd::LibZstd.create_cctx(level: 1)
    first = bytes_of("first frame " * 10)
    out_data = Bytes.new(4096)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    cctx.compress_stream2(out_buf, Zstd::LibZstd::InBuffer.new(first),
      Zstd::LibZstd::EndDirective::Continue)
    assert_raises(Zstd::Error) { cctx.set_level(5) }
    cctx.reset
    cctx.set_level(5)
    assert_equal(5, cctx.level, "level applies after reset")
    second = bytes_of("second frame " * 10)
    out_buf.reset
    remaining = cctx.compress_stream2(out_buf, Zstd::LibZstd::InBuffer.new(second),
      Zstd::LibZstd::EndDirective::End)
    assert_equal(0, remaining, "second frame end drains")
    assert_equal(second, Zstd.decompress(out_data[0, out_buf.pos]),
      "second frame decompresses independently")
    cctx.free
  end

  it "refuses set_level after a full block was consumed mid-frame" do
    cctx = Zstd::LibZstd.create_cctx(level: 1)
    block = Bytes.new(131_072) { |i| (i % 251).to_u8 }
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(262_144))
    in_buf = Zstd::LibZstd::InBuffer.new(block)
    cctx.compress_stream2(out_buf, in_buf, Zstd::LibZstd::EndDirective::Continue)
    assert_equal(131_072, in_buf.pos, "full block consumed mid-frame")
    assert_raises(Zstd::Error) { cctx.set_level(5) }
    cctx.reset
    cctx.set_level(5)
    cctx.free
  end

  it "free is idempotent and freed context operations raise" do
    cctx = Zstd::LibZstd.create_cctx
    refute(cctx.freed?, "live before free")
    cctx.free
    assert(cctx.freed?, "freed after free")
    cctx.free
    cctx.destroy
    assert_raises(Zstd::Error) do
      cctx.compress_stream2(Bytes.new(16), Bytes[1_u8],
        Zstd::LibZstd::EndDirective::Continue)
    end
    assert_raises(Zstd::Error) { cctx.reset }
  end
end

describe "Zstd::LibZstd Dctx decompress_stream" do
  it "decodes a whole frame and reports frame complete with zero hint" do
    data = bytes_of("decompress me " * 100)
    compressed = Zstd.compress(data)
    dctx = Zstd::LibZstd.create_dctx
    out_data = Bytes.new(8192)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(compressed)
    result = dctx.decompress_stream(out_buf, inn)
    assert(result.frame_complete?, "frame complete reported")
    assert_equal(0, result.suggested_input_size, "complete hint is zero like C")
    assert_equal(0, result.remaining_input(inn), "all input consumed")
    assert_equal(data, out_data[0, out_buf.pos], "decoded bytes match")
    refute(Zstd::LibZstd.is_error(dctx.last_error), "no error recorded")
    dctx.free
  end

  it "returns nonzero parser hints for partial magic and header" do
    data = bytes_of("partial header payload " * 50)
    compressed = Zstd.compress(data)
    header_size = Zstd.frame_info(compressed).header_size

    dctx = Zstd::LibZstd.create_dctx
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(64))
    partial_magic = dctx.decompress_stream(out_buf,
      Zstd::LibZstd::InBuffer.new(compressed[0, 2]))
    assert(partial_magic.needs_input?, "partial magic awaits input")
    assert_equal(2, partial_magic.suggested_input_size,
      "partial magic hint is remaining magic bytes")
    dctx.reset

    partial_header = dctx.decompress_stream(out_buf,
      Zstd::LibZstd::InBuffer.new(compressed[0, 4]))
    assert(partial_header.needs_input?, "magic-only frame awaits header")
    assert(partial_header.suggested_input_size > 0,
      "partial header hint is nonzero")
    dctx.reset

    partial_header_tail = dctx.decompress_stream(out_buf,
      Zstd::LibZstd::InBuffer.new(compressed[0, header_size - 1]))
    assert(partial_header_tail.needs_input?, "short frame header awaits input")
    assert(partial_header_tail.suggested_input_size > 0,
      "partial frame header hint is nonzero")
    dctx.free
  end

  it "returns nonzero parser hints for partial block header and payload" do
    data = bytes_of("partial block payload " * 100)
    compressed = Zstd.compress(data)
    header_size = Zstd.frame_info(compressed).header_size

    dctx = Zstd::LibZstd.create_dctx
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(64))
    partial_block_header = dctx.decompress_stream(out_buf,
      Zstd::LibZstd::InBuffer.new(compressed[0, header_size + 1]))
    assert(partial_block_header.needs_input?, "partial block header awaits input")
    assert_equal(2, partial_block_header.suggested_input_size,
      "partial block header hint is remaining block header bytes")
    dctx.reset

    # Block header is 3 bytes; offer it plus one byte of payload.
    payload_len = compressed.size - (header_size + 3)
    assert(payload_len > 1, "test frame has a multi-byte block payload")
    partial_payload = dctx.decompress_stream(out_buf,
      Zstd::LibZstd::InBuffer.new(compressed[0, header_size + 4]))
    assert(partial_payload.needs_input?, "partial block payload awaits input")
    assert(partial_payload.suggested_input_size > 0,
      "partial block payload hint is nonzero")
    dctx.free
  end

  it "returns nonzero hints while output-full with exhausted input" do
    data = bytes_of("output full exhausted input " * 200)
    compressed = Zstd.compress(data, checksum: false)
    dctx = Zstd::LibZstd.create_dctx
    out_data = Bytes.new(64)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(compressed)
    steps = 0
    result = dctx.decompress_stream(out_buf, inn)
    assert(result.output_full?, "small output window backpressures")
    assert_equal(0, result.remaining_input(inn), "input exhausted")
    assert(result.suggested_input_size > 0, "output-full hint is nonzero")
    while result.output_full?
      steps += 1
      flunk("output drain did not terminate") if steps > 10_000
      out_buf.reset
      result = dctx.decompress_stream(out_buf,
        Zstd::LibZstd::InBuffer.new(Bytes.empty))
      if result.output_full?
        assert(result.suggested_input_size > 0,
          "empty-input drain hint is nonzero")
      end
    end
    dctx.free
  end

  it "handles output-full with empty-input drains" do
    data = random_bytes(200_000, 3_u64)
    compressed = Zstd.compress(data)
    dctx = Zstd::LibZstd.create_dctx
    collected = IO::Memory.new
    inn = Zstd::LibZstd::InBuffer.new(compressed)
    out_data = Bytes.new(1024)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    steps = 0
    saw_output_full = false
    loop do
      out_buf.reset
      result = dctx.decompress_stream(out_buf, inn)
      saw_output_full = true if result.output_full?
      collected.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      steps += 1
      break if result.frame_complete?
      flunk("decode loop did not terminate") if steps > 10_000
    end
    assert(saw_output_full, "output-full was reported")
    assert_equal(data, collected.to_slice.dup, "drained output matches input")
    dctx.free
  end

  it "leaves unconsumed input in src for re-offering" do
    data = bytes_of("partial consumption payload " * 50)
    compressed = Zstd.compress(data)
    dctx = Zstd::LibZstd.create_dctx
    inn = Zstd::LibZstd::InBuffer.new(compressed)
    out_data = Bytes.new(64)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    result = dctx.decompress_stream(out_buf, inn)
    assert_equal(compressed.size - inn.pos, result.remaining_input(inn),
      "remaining input mirrors src cursor")
    assert(result.input_consumed > 0 || result.output_full?,
      "progress was made")
    dctx.free
  end

  it "records corruption as last_error and raises" do
    dctx = Zstd::LibZstd.create_dctx
    garbage = bytes_of("this is not a zstd frame at all........")
    inn = Zstd::LibZstd::InBuffer.new(garbage)
    out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(64))
    assert_raises(Zstd::CorruptionError) { dctx.decompress_stream(out_buf, inn) }
    assert(Zstd::LibZstd.is_error(dctx.last_error), "error recorded")
    assert_equal("Corrupted block detected",
      Zstd::LibZstd.get_error_name(dctx.last_error), "error name mapped")
    dctx.reset
    assert_nil(dctx.last_error, "reset clears the recorded error")
    dctx.free
  end

  it "finish rejects an open flushed stream while end_input accepts it" do
    data = bytes_of("open stream payload " * 5)
    raw_out_data = Bytes.new(8192)
    head_cctx = Zstd::LibZstd.create_cctx
    head_out = Zstd::LibZstd::OutBuffer.new(raw_out_data)
    head_cctx.compress_stream2(head_out, Zstd::LibZstd::InBuffer.new(data),
      Zstd::LibZstd::EndDirective::Continue)
    head_from = head_out.pos
    head_cctx.compress_stream2(head_out,
      Zstd::LibZstd::InBuffer.new(Bytes.empty),
      Zstd::LibZstd::EndDirective::Flush)
    open_frame = raw_out_data[0, head_out.pos].dup
    assert(open_frame.size > head_from, "open frame has flushed bytes")
    head_cctx.free

    strict = Zstd::LibZstd.create_dctx
    assert_raises(Zstd::CorruptionError) do
      strict.decompress_stream(
        Zstd::LibZstd::OutBuffer.new(Bytes.new(4096)),
        Zstd::LibZstd::InBuffer.new(open_frame))
      strict.finish(Zstd::LibZstd::OutBuffer.new(Bytes.new(4096)))
    end
    strict.free

    lax = Zstd::LibZstd.create_dctx
    dec = Bytes.new(4096)
    dout_buf = Zstd::LibZstd::OutBuffer.new(dec)
    lax.decompress_stream(dout_buf, Zstd::LibZstd::InBuffer.new(open_frame))
    result = lax.end_input(dout_buf)
    assert_equal(Zstd::LibZstd::Dctx::Status::OpenEnded, result.status,
      "open end accepted")
    assert(result.terminal?, "open end is terminal")
    assert_equal(0, result.suggested_input_size,
      "terminal open-ended hint is zero like frame completion")
    lax.free
  end

  it "reset reuses the context for a second stream" do
    first = bytes_of("stream one " * 20)
    second = bytes_of("stream two " * 20)
    dctx = Zstd::LibZstd.create_dctx
    [first, second].each do |data|
      compressed = Zstd.compress(data)
      out_data = Bytes.new(4096)
      out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
      result = dctx.decompress_stream(out_buf,
        Zstd::LibZstd::InBuffer.new(compressed))
      assert(result.frame_complete?, "each stream completes")
      assert_equal(data, out_data[0, out_buf.pos], "decoded independently")
      dctx.reset
    end
    dctx.free
  end

  it "convenience Bytes overload reports counts" do
    data = bytes_of("bytes overload decode " * 10)
    compressed = Zstd.compress(data)
    dctx = Zstd::LibZstd.create_dctx
    out_data = Bytes.new(4096)
    result = dctx.decompress_stream(out_data, compressed)
    assert(result.frame_complete?, "bytes overload completes")
    assert_equal(compressed.size, dctx.last_input_consumed, "bytes consumed")
    assert_equal(data, out_data[0, dctx.last_output_written], "bytes produced")
    dctx.free
  end

  it "free is idempotent and freed context operations raise" do
    dctx = Zstd::LibZstd.create_dctx
    dctx.free
    assert(dctx.freed?, "freed after free")
    dctx.free
    dctx.destroy
    assert_raises(Zstd::Error) do
      dctx.decompress_stream(Bytes.new(16), Bytes[1_u8])
    end
    assert_raises(Zstd::Error) { dctx.reset }
  end
end

describe "Zstd::LibZstd openrsync-style wrapper port" do
  it "ports a chunk-loop encoder and decoder with mechanical changes" do
    # Mirrors openrsync's shape: feed chunks with Continue, Flush at
    # block boundaries, End at EOF; decoder loops decompressStream
    # until the frame reports completion (hint 0).
    plain = random_bytes(150_000, 5_u64)
    cctx = Zstd::LibZstd.create_cctx(level: 3, checksum: false)
    compressed_io = IO::Memory.new
    out_data = Bytes.new(Zstd::LibZstd.cstream_out_size)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    offset = 0
    while offset < plain.size
      chunk = plain[offset, Math.min(65_536, plain.size - offset)]
      inn = Zstd::LibZstd::InBuffer.new(chunk)
      loop do
        out_buf.reset
        remaining = cctx.compress_stream2(out_buf, inn,
          Zstd::LibZstd::EndDirective::Continue)
        compressed_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
        break if inn.remaining_size == 0 && remaining == 0
        flunk("continue loop stalled") unless out_buf.pos > 0 || inn.pos > 0
      end
      offset += chunk.size
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf,
        Zstd::LibZstd::InBuffer.new(Bytes.empty),
        Zstd::LibZstd::EndDirective::Flush)
      compressed_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      assert_equal(0, remaining, "flush drained at chunk boundary")
    end
    loop do
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf,
        Zstd::LibZstd::InBuffer.new(Bytes.empty),
        Zstd::LibZstd::EndDirective::End)
      compressed_io.write(out_data[0, out_buf.pos]) if out_buf.pos > 0
      break if remaining == 0
    end
    cctx.free

    compressed = compressed_io.to_slice.dup
    dctx = Zstd::LibZstd.create_dctx
    decoded_io = IO::Memory.new
    dout_data = Bytes.new(Zstd::LibZstd.dstream_out_size)
    dout_buf = Zstd::LibZstd::OutBuffer.new(dout_data)
    dinn = Zstd::LibZstd::InBuffer.new(compressed)
    loop do
      dout_buf.reset
      result = dctx.decompress_stream(dout_buf, dinn)
      decoded_io.write(dout_data[0, dout_buf.pos]) if dout_buf.pos > 0
      break if result.frame_complete?
      flunk("decoder loop stalled") if dout_buf.pos == 0 && dinn.remaining_size == 0
    end
    assert_equal(plain, decoded_io.to_slice.dup, "ported wrappers roundtrip")
    dctx.free
  end
end
