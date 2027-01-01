require "./spec_helper"
require "../src/zstd/streaming_encoder"
require "../src/zstd/streaming_decoder"

module StreamingMultithreadingSpecHelpers
  def smt_fixture(kind : String, size : Int32) : Bytes
    case kind
    when "text-like"
      words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
               "dog", "zstandard", "compression", "frame", "sequence"]
      rng = Random.new(0x1234_u64)
      io = IO::Memory.new
      while io.pos < size
        io << words[rng.rand(words.size)]
        io << ' '
      end
      io.to_slice[0, size].dup
    when "repetitive"
      pattern = "0123456789abcdef".to_slice
      Bytes.new(size) { |i| pattern[i % pattern.size] }
    when "random"
      rng = Random.new(0xBEEF_u64)
      Bytes.new(size) { |_| rng.rand(256).to_u8 }
    else
      Bytes.new(size, 0_u8)
    end
  end

  def smt_do_flush(encoder : Zstd::StreamingEncoder, collected : IO::Memory,
                   output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.flush(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "flush made no progress" if result.output_written == 0
    end
  end

  def smt_do_finish(encoder : Zstd::StreamingEncoder, collected : IO::Memory,
                    output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "finish made no progress" if result.output_written == 0
    end
  end

  def smt_do_close(encoder : Zstd::StreamingEncoder, collected : IO::Memory,
                   output_size : Int32) : Zstd::StreamingEncoder::Result
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.close(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      return result if result.closed? || result.frame_complete?
      flunk "close made no progress" if result.output_written == 0
    end
  end

  def smt_stream_encode(encoder : Zstd::StreamingEncoder, data : Bytes,
                        input_chunk : Int32 = 4096,
                        output_size : Int32 = 4096,
                        flush_at : Array(Int32) = [] of Int32) : Bytes
    collected = IO::Memory.new
    flush_index = 0
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + input_chunk, data.size)
      chunk = data[offset, end_pos - offset]
      while chunk.size > 0
        buffer = Bytes.new(output_size)
        result = encoder.feed(chunk, buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        if result.input_consumed > 0
          chunk = chunk[result.input_consumed, chunk.size - result.input_consumed]
        end
        if result.input_consumed == 0 && result.output_written == 0
          flunk "encoder made no progress"
        end
      end
      offset = end_pos
      while flush_index < flush_at.size && flush_at[flush_index] <= offset
        smt_do_flush(encoder, collected, output_size)
        flush_index += 1
      end
    end
    while flush_index < flush_at.size
      smt_do_flush(encoder, collected, output_size)
      flush_index += 1
    end
    smt_do_finish(encoder, collected, output_size)
    collected.to_slice.dup
  end

  def smt_decode_complete(frame : Bytes, input_chunk : Int32 = 4096,
                          output_size : Int32 = 4096) : Bytes
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    while offset < frame.size
      end_pos = Math.min(offset + input_chunk, frame.size)
      chunk_offset = 0
      while chunk_offset < end_pos - offset
        buffer = Bytes.new(output_size)
        result = decoder.feed(frame[offset + chunk_offset, end_pos - offset - chunk_offset], buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        chunk_offset += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder made no progress"
        end
      end
      offset = end_pos
    end
    smt_decode_finish(decoder, collected, output_size)
    collected.to_slice.dup
  end

  def smt_decode_finish(decoder : Zstd::StreamingDecoder, collected : IO::Memory,
                        output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = if decoder.pending_output_size > 0 && !decoder.finished?
                 decoder.next_output(buffer)
               else
                 decoder.finish(buffer)
               end
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      if result.output_produced == 0 && decoder.pending_output_size == 0
        flunk "streaming decoder did not finish"
      end
    end
  end

  def smt_decode_open_prefix(prefix : Bytes, input_chunk : Int32 = 1024,
                             output_size : Int32 = 1024) : Bytes
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    loop do
      buffer = Bytes.new(output_size)
      chunk = if offset < prefix.size
                prefix[offset, Math.min(input_chunk, prefix.size - offset)]
              else
                Bytes.empty
              end
      result = decoder.feed(chunk, buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      offset += result.input_consumed
      break if offset >= prefix.size && result.needs_input?
      if result.input_consumed == 0 && result.output_produced == 0
        flunk "streaming decoder stalled on open frame"
      end
    end
    collected.to_slice.dup
  end

  def smt_open_end_result(prefix : Bytes) : Zstd::StreamingDecoder::Result
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    while offset < prefix.size
      buffer = Bytes.new(1024)
      result = decoder.feed(prefix[offset, prefix.size - offset], buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      offset += result.input_consumed
      while result.output_full?
        out_buf = Bytes.new(1024)
        next_result = decoder.next_output(out_buf)
        collected.write(out_buf[0, next_result.output_produced]) if next_result.output_produced > 0
        result = next_result
      end
      if result.input_consumed == 0 && result.output_produced == 0 && !result.output_full?
        flunk "streaming decoder stalled before open end"
      end
    end
    out_buf = Bytes.new(1024)
    decoder.end_input(out_buf)
  end

  def smt_frame_blocks(frame : Bytes) : Array({Bool, UInt8, Int32})
    headers = [] of {Bool, UInt8, Int32}
    pos = Zstd.frame_info(frame).header_size
    while pos + 3 <= frame.size
      value = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (value & 1_u32) != 0
      btype = ((value >> 1) & 3_u32).to_u8
      size = (value >> 3).to_i32
      headers << {last, btype, size}
      pos += btype == 1_u8 ? 1 : size
      break if last || pos > frame.size
    end
    headers
  end

  def smt_formatted_dict(content : Bytes, id : UInt32 = 0x1234_5678_u32,
                         repeats : {UInt32, UInt32, UInt32} = {1_u32, 4_u32, 8_u32}) : Bytes
    io = IO::Memory.new
    Zstd.write_u32_le(io, Zstd::Dictionary::MAGIC)
    Zstd.write_u32_le(io, id)
    enc = Zstd::Huffman::EncodeTable.build("abcabcabcabd".to_slice)
    raise "cannot build Huffman table for test dictionary" if enc.nil?
    io.write(enc.tree_description)
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_offset.normalized_counts || abort("no of counts"), 5))
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_match_length.normalized_counts || abort("no ml counts"), 6))
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_literals_length.normalized_counts || abort("no ll counts"), 6))
    Zstd.write_u32_le(io, repeats[0])
    Zstd.write_u32_le(io, repeats[1])
    Zstd.write_u32_le(io, repeats[2])
    io.write(content)
    io.to_slice.dup
  end
end

class StreamingMultithreadingPoolProbe < Zstd::StreamingEncoder
  def pool_id : UInt64
    parallel_pool_object_id
  end

  def self.parallel_ranges(block_count : Int32) : Array(Tuple(Int32, Int32))
    parallel_chunk_ranges_for_blocks(block_count)
  end
end

describe "zstd streaming encoder multithreading" do
  include StreamingMultithreadingSpecHelpers

  it "validates the worker count and defaults to one" do
    assert_equal 1, Zstd::StreamingEncoder.new.workers, "default worker count"
    assert_equal 4, Zstd::StreamingEncoder.new(workers: 4).workers, "configured worker count"
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(workers: 0) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(workers: -3) }
  end

  it "keeps workers: 1 byte-identical to the default path" do
    data = smt_fixture("text-like", 400_000)
    default = smt_stream_encode(Zstd::StreamingEncoder.new(level: 3, checksum: true),
      data, 70_000, 8192)
    single = smt_stream_encode(Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 1),
      data, 70_000, 8192)
    assert_equal default, single, "workers: 1 matches default output"
    assert_equal data, Zstd.decompress(single), "single-threaded roundtrip"
  end

  it "partitions blocks into independent one-block chunks" do
    assert_equal [] of Tuple(Int32, Int32),
      StreamingMultithreadingPoolProbe.parallel_ranges(0)
    assert_equal [{0, 1}], StreamingMultithreadingPoolProbe.parallel_ranges(1)
    assert_equal [{0, 1}, {1, 1}, {2, 1}, {3, 1}],
      StreamingMultithreadingPoolProbe.parallel_ranges(4)
    assert_equal [{0, 1}, {1, 1}, {2, 1}, {3, 1}, {4, 1}],
      StreamingMultithreadingPoolProbe.parallel_ranges(5)
  end

  it "roundtrips block-aligned parallel finish with a full-size last block" do
    block = Zstd::MAX_BLOCK_SIZE
    data = smt_fixture("random", 3 * block)
    frame = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 2),
      data, block * 3, 4096)
    assert_equal data, Zstd.decompress(frame), "decompress block-aligned finish"
    assert_equal data, smt_decode_complete(frame, 3001, 2048),
      "streaming decode block-aligned finish"
    blocks = smt_frame_blocks(frame)
    assert_equal 1, blocks.count { |b| b[0] }, "exactly one last block"
    assert_equal({true, 0_u8, block}, blocks.last,
      "full-size raw final block is marked last")
  end

  it "keeps sub-threshold inputs byte-identical to workers: 1" do
    [0, 10, 4096, 131_072, 200_000, 262_143].each do |size|
      data = smt_fixture("text-like", size)
      cases = [
        {4096, [] of Int32},
        {65_536, [] of Int32},
        {size + 1, [] of Int32},
        {40_000, [40_000, 100_000, 131_072]},
      ] of Tuple(Int32, Array(Int32))
      cases.each do |pair|
        chunk = pair[0]
        flush_at = pair[1]
        [true, false].each do |checksum|
          single = smt_stream_encode(
            Zstd::StreamingEncoder.new(level: 3, checksum: checksum, workers: 1),
            data, chunk, 4096, flush_at)
          parallel = smt_stream_encode(
            Zstd::StreamingEncoder.new(level: 3, checksum: checksum, workers: 4),
            data, chunk, 4096, flush_at)
          assert_equal single, parallel,
            "size=#{size} chunk=#{chunk} flush=#{flush_at.inspect} checksum=#{checksum}"
        end
      end
    end
  end

  it "keeps sub-threshold small-window streams byte-identical to workers: 1" do
    data = smt_fixture("text-like", 180_000)
    single = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 3, checksum: true, window_size: 65_536_u64, workers: 1),
      data, 9000, 2048, [90_000])
    parallel = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 3, checksum: true, window_size: 65_536_u64, workers: 4),
      data, 9000, 2048, [90_000])
    assert_equal single, parallel, "small-window sub-threshold output identical"
    assert_equal data, Zstd.decompress(parallel), "small-window roundtrip"

    big = smt_fixture("text-like", 400_000)
    frame = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 3, checksum: true, window_size: 65_536_u64, workers: 4),
      big, 9000, 2048)
    assert_equal big, Zstd.decompress(frame), "small-window parallel roundtrip"
    assert_equal big, smt_decode_complete(frame, 3001, 2048),
      "small-window parallel streaming decode"
  end

  it "roundtrips parallel frames across patterns, levels, workers, and chunking" do
    [1, 3].each do |level|
      [2, 4].each do |workers|
        ["text-like", "repetitive", "random", "zeros"].each do |pattern|
          data = smt_fixture(pattern, 300_000)
          frame = smt_stream_encode(
            Zstd::StreamingEncoder.new(level: level, checksum: true, workers: workers),
            data, 60_000, 4096)
          assert_equal data, Zstd.decompress(frame),
            "level=#{level} workers=#{workers} pattern=#{pattern} decompress"
          assert_equal data, smt_decode_complete(frame, 3001, 2048),
            "level=#{level} workers=#{workers} pattern=#{pattern} streaming decode"
          info = Zstd.frame_info(frame)
          assert_nil info.frame_content_size, "streaming frame has unknown content size"
          assert info.content_checksum?, "checksum flag set"
          assert_nil info.dictionary_id, "no dictionary id"
          blocks = smt_frame_blocks(frame)
          assert_equal 1, blocks.count { |block| block[0] }, "exactly one last block"
          assert blocks.last[0], "last block is final"
        end
      end
    end
    level9_data = smt_fixture("text-like", 400_000)
    level9 = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 9, checksum: true, workers: 8),
      level9_data, 70_000, 4096)
    assert_equal level9_data, Zstd.decompress(level9), "level 9 workers 8 roundtrip"
  end

  it "produces one standard stock frame with total checksum" do
    data = smt_fixture("text-like", 500_000)
    frame = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4),
      data, 100_000, 8192)
    info = Zstd.frame_info(frame)
    assert_nil info.frame_content_size, "streaming frame unknown size"
    assert info.content_checksum?, "checksum flag"
    assert_equal data, Zstd.decompress(frame), "one-shot decoder roundtrip"
    assert_equal data, smt_decode_complete(frame, 512, 512), "streaming decoder roundtrip"

    plain = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: false, workers: 4),
      data, 100_000, 8192)
    plain_info = Zstd.frame_info(plain)
    refute plain_info.content_checksum?, "checksum disabled"
    assert_equal data, Zstd.decompress(plain), "checksum-disabled parallel roundtrip"
  end

  it "is deterministic and worker-count invariant for workers >= 2" do
    data = smt_fixture("text-like", 700_000)
    outputs = [1, 2, 4, 8].map do |workers|
      smt_stream_encode(
        Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: workers),
        data, 100_000, 8192)
    end
    outputs.each_with_index do |output, idx|
      workers = [1, 2, 4, 8][idx]
      again = smt_stream_encode(
        Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: workers),
        data, 100_000, 8192)
      assert_equal output, again, "workers=#{workers} deterministic"
    end
    assert outputs[0] != outputs[1], "workers 2 output differs from workers 1"
    assert_equal outputs[1], outputs[2], "workers 4 matches workers 2"
    assert_equal outputs[1], outputs[3], "workers 8 matches workers 2"
    [17_000, 100_000, 200_000].each do |chunk|
      invariant = smt_stream_encode(
        Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 4),
        data, chunk, 8192)
      assert_equal outputs[2], invariant, "workers=4 output is feed-chunking invariant"
    end
    small_window_data = smt_fixture("text-like", 600_000)
    small_outputs = [2, 4].map do |workers|
      smt_stream_encode(
        Zstd::StreamingEncoder.new(level: 3, checksum: true,
          window_size: 65_536_u64, workers: workers),
        small_window_data, 50_000, 4096)
    end
    assert_equal small_outputs[0], small_outputs[1],
      "small-window parallel output is worker-count invariant"
  end

  it "produces identical output at tiny and large output caps" do
    data = smt_fixture("text-like", 500_000)
    unlimited_buffer = data.size * 2 + 100_000
    baseline = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 4),
      data, 70_000, unlimited_buffer, [140_000, 350_000])
    [1, 17, 1024, 8192].each do |cap|
      capped = smt_stream_encode(
        Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 4),
        data, 70_000, cap, [140_000, 350_000])
      assert_equal baseline, capped, "cap=#{cap} output is the same prefix stream"
      assert_equal data, Zstd.decompress(capped), "cap=#{cap} roundtrip"
    end
  end

  it "bounds pending input and output to one parallel batch" do
    data = smt_fixture("text-like", 1_200_000)
    encoder = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    buffer = Bytes.new(16)
    result = encoder.feed(data, buffer)
    assert result.needs_more_output?, "feed backpressures on tiny output"
    block = encoder.effective_block_size
    assert encoder.pending_input_size <= 4 * block, "pending input bounded to batch"
    assert encoder.pending_output_size <= 4 * (block + 64),
      "pending output bounded to one parallel batch"
    # Drain and finish the frame; the rest of the input is re-offered after drains.
    collected = IO::Memory.new
    collected.write(buffer[0, result.output_written]) if result.output_written > 0
    offset = result.input_consumed
    guard = 0
    loop do
      guard += 1
      flunk "bounded parallel drain did not terminate" if guard > 100_000
      output_buf = Bytes.new(4096)
      remaining = data[offset, data.size - offset]
      step = encoder.feed(remaining, output_buf)
      collected.write(output_buf[0, step.output_written]) if step.output_written > 0
      offset += step.input_consumed
      break if step.input_consumed == 0 && step.output_written == 0
    end
    smt_do_finish(encoder, collected, 4096)
    assert_equal data, Zstd.decompress(collected.to_slice.dup), "drained parallel roundtrip"
  end

  it "reuses the worker pool across feeds and stops it on finish/reset/close/abandon" do
    data = smt_fixture("text-like", 1_200_000)
    probe = StreamingMultithreadingPoolProbe.new(level: 1, checksum: true, workers: 4)
    assert_equal 0_u64, probe.pool_id, "no pool before parallel threshold"
    buffer = Bytes.new(1 << 20)
    offset = 0
    probe.feed(data[offset, 300_000], buffer)
    offset += 300_000
    pool_id = probe.pool_id
    refute_equal 0_u64, pool_id, "pool created at threshold"
    probe.feed(data[offset, 300_000], buffer)
    offset += 300_000
    assert_equal pool_id, probe.pool_id, "pool reused across feeds"
    # More batches continue to reuse the same pool.
    probe.feed(data[offset, data.size - offset], buffer)
    assert_equal pool_id, probe.pool_id, "pool reused across later batches"
    smt_do_finish(probe, IO::Memory.new, 1 << 20)
    assert_equal 0_u64, probe.pool_id, "pool stopped on finish"

    probe.reset
    smt_stream_encode(probe, data, 80_000, 8192)
    assert_equal 0_u64, probe.pool_id, "pool stopped after reset frame finish"

    closed = StreamingMultithreadingPoolProbe.new(level: 1, checksum: true, workers: 4)
    big = Bytes.new(1 << 20)
    closed.feed(data, big)
    refute_equal 0_u64, closed.pool_id, "pool live mid-frame"
    smt_do_close(closed, IO::Memory.new, 1 << 20)
    assert_equal 0_u64, closed.pool_id, "pool stopped on close"

    abandoned = StreamingMultithreadingPoolProbe.new(level: 1, checksum: true, workers: 4)
    abandoned.feed(data, big)
    refute_equal 0_u64, abandoned.pool_id, "pool live before abandon"
    abandoned.abandon
    assert_equal 0_u64, abandoned.pool_id, "pool stopped on abandon"

    resetting = StreamingMultithreadingPoolProbe.new(level: 1, checksum: true, workers: 4)
    resetting.feed(data, big)
    refute_equal 0_u64, resetting.pool_id, "pool live before reset"
    resetting.reset
    assert_equal 0_u64, resetting.pool_id, "pool stopped on reset"
  end

  it "preserves flush semantics and open frames in parallel mode" do
    data = smt_fixture("text-like", 600_000)
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 4)
    collected = IO::Memory.new
    buffer = Bytes.new(8192)
    fed1 = encoder.feed(data[0, 500_000], buffer)
    collected.write(buffer[0, fed1.output_written]) if fed1.output_written > 0
    offset = fed1.input_consumed
    while offset < 500_000
      next_buf = Bytes.new(8192)
      step = encoder.feed(data[offset, 500_000 - offset], next_buf)
      collected.write(next_buf[0, step.output_written]) if step.output_written > 0
      offset += step.input_consumed
    end
    smt_do_flush(encoder, collected, 8192)
    prefix = collected.to_slice.dup
    assert_equal data[0, 500_000], smt_decode_open_prefix(prefix, 4096, 4096),
      "flushed parallel prefix decodes incrementally"
    blocks = smt_frame_blocks(prefix)
    assert blocks.none? { |block| block[0] }, "flushed blocks are non-final"

    fed2 = encoder.feed(data[500_000, data.size - 500_000], buffer)
    collected.write(buffer[0, fed2.output_written]) if fed2.output_written > 0
    offset = 500_000 + fed2.input_consumed
    while offset < data.size
      next_buf = Bytes.new(8192)
      step = encoder.feed(data[offset, data.size - offset], next_buf)
      collected.write(next_buf[0, step.output_written]) if step.output_written > 0
      offset += step.input_consumed
    end
    smt_do_finish(encoder, collected, 8192)
    frame = collected.to_slice.dup
    assert_equal data, Zstd.decompress(frame), "flushed-then-finished parallel frame"
    assert_equal 1, smt_frame_blocks(frame).count { |block| block[0] },
      "one final block in flushed-then-finished frame"
  end

  it "seals parallel open frames with close and rejects truncated abandon" do
    data = smt_fixture("text-like", 500_000)
    encoder = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    collected = IO::Memory.new
    buffer = Bytes.new(8192)
    offset = 0
    while offset < data.size
      step = encoder.feed(data[offset, data.size - offset], buffer)
      collected.write(buffer[0, step.output_written]) if step.output_written > 0
      offset += step.input_consumed
    end
    result = smt_do_close(encoder, collected, 4096)
    assert result.closed?, "closed"
    prefix = collected.to_slice.dup
    assert smt_frame_blocks(prefix).none? { |block| block[0] }, "close emitted no final block"
    assert_equal data, smt_decode_open_prefix(prefix, 4096, 4096),
      "parallel close open prefix decodes"
    end_result = smt_open_end_result(prefix)
    assert end_result.open_ended?, "end_input recognizes parallel open frame"

    abandoned = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    tiny = Bytes.new(64)
    step = abandoned.feed(data, tiny)
    partial = tiny[0, step.output_written].dup
    cancelled = abandoned.abandon
    assert cancelled.closed?, "abandon closed"
    assert_equal 0_u64, abandoned.total_input_size, "abandon clears totals"
    assert_raises(Zstd::CorruptionError) do
      decoder = Zstd::StreamingDecoder.new
      decoder.feed(partial, Bytes.new(1024))
      decoder.end_input(Bytes.new(1024))
    end
  end

  it "supports rsync-style MAX_DATA_COUNT chunks with per-file flush" do
    files = [
      smt_fixture("text-like", 30_000),
      smt_fixture("text-like", 40_000),
      smt_fixture("text-like", 300_000),
      smt_fixture("text-like", 20_000),
    ]
    encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 4)
    collected = IO::Memory.new
    expected = IO::Memory.new
    files.each do |file|
      expected.write(file)
      offset = 0
      while offset < file.size
        chunk = file[offset, Math.min(16_383, file.size - offset)]
        pending = chunk
        while pending.size > 0
          buffer = Bytes.new(4096)
          result = encoder.feed(pending, buffer)
          collected.write(buffer[0, result.output_written]) if result.output_written > 0
          pending = pending[result.input_consumed, pending.size - result.input_consumed] if result.input_consumed > 0
          flunk "rsync feed stalled" if result.input_consumed == 0 && result.output_written == 0
        end
        offset += chunk.size
      end
      smt_do_flush(encoder, collected, 4096)
    end
    result = smt_do_close(encoder, collected, 4096)
    assert result.closed?, "rsync open frame closed"
    prefix = collected.to_slice.dup
    assert_equal expected.to_slice, smt_decode_open_prefix(prefix, 16_383, 4096),
      "rsync-style parallel open frame decodes"
    assert smt_frame_blocks(prefix).none? { |block| block[0] },
      "rsync-style frame has no final block"
  end

  it "latches finalization and supports close/abandon/reset after capped finish" do
    data = smt_fixture("text-like", 500_000)
    encoder = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    collected = IO::Memory.new
    buffer = Bytes.new(4096)
    offset = 0
    while offset < data.size
      step = encoder.feed(data[offset, data.size - offset], buffer)
      collected.write(buffer[0, step.output_written]) if step.output_written > 0
      offset += step.input_consumed
    end
    last_buf = Bytes.new(64)
    first = encoder.finish(last_buf)
    assert first.needs_more_output?, "capped finish backpressures"
    collected.write(last_buf[0, first.output_written]) if first.output_written > 0
    assert_raises(Zstd::Error) { encoder.feed("x".to_slice, Bytes.new(8)) }
    assert_raises(Zstd::Error) { encoder.flush(Bytes.new(8)) }
    close_tiny = Bytes.new(16)
    close_step = encoder.close(close_tiny)
    assert close_step.frame_complete? || close_step.needs_more_output?,
      "close drains pending finish"
    collected.write(close_tiny[0, close_step.output_written]) if close_step.output_written > 0
    guard = 0
    loop do
      guard += 1
      flunk "capped finish close drain did not terminate" if guard > 100_000
      buf = Bytes.new(256)
      step = encoder.close(buf)
      collected.write(buf[0, step.output_written]) if step.output_written > 0
      break if step.frame_complete?
      flunk "close drain made no progress" if step.output_written == 0
    end
    assert_equal data, Zstd.decompress(collected.to_slice.dup), "capped finish close roundtrip"

    cancelled = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    cancel_out = Bytes.new(1 << 20)
    fed_cancel = cancelled.feed(data, cancel_out)
    assert_equal data.size, fed_cancel.input_consumed, "feed consumed all before finish"
    assert_equal 0, cancelled.pending_output_size, "feed output drained"
    small = Bytes.new(32)
    capped_finish = cancelled.finish(small)
    assert capped_finish.needs_more_output?, "capped finish still draining"
    assert cancelled.abandon.closed?, "abandon while capped finish drains cancels"

    encoder.reset
    second_frame = smt_stream_encode(encoder, data, 50_000, 4096)
    assert_equal data, Zstd.decompress(second_frame), "reset reuse roundtrip"
  end

  it "supports dictionary seeding with raw and formatted dictionaries" do
    raw = smt_fixture("text-like", 65_000)
    data_io = IO::Memory.new
    while data_io.pos < 600_000
      data_io.write(raw)
    end
    data = data_io.to_slice[0, 600_000].dup
    with_raw = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: true, dictionary: raw, workers: 4),
      data, 90_000, 8192)
    without_raw = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4),
      data, 90_000, 8192)
    assert_equal data, Zstd.decompress(with_raw, dictionary: raw), "raw dictionary roundtrip"
    assert with_raw.size < without_raw.size,
      "dictionary seeds first parallel chunk: #{with_raw.size} < #{without_raw.size}"

    content = smt_fixture("text-like", 40_000)
    id = 0x5A5A_1234_u32
    formatted = smt_formatted_dict(content, id)
    with_formatted = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: true, dictionary: formatted, workers: 4),
      data, 90_000, 8192)
    info = Zstd.frame_info(with_formatted)
    assert_equal id, info.dictionary_id, "formatted dictionary id emitted"
    assert_equal data, Zstd.decompress(with_formatted, dictionary: formatted),
      "formatted dictionary roundtrip"
    deterministic = smt_stream_encode(
      Zstd::StreamingEncoder.new(level: 1, checksum: true, dictionary: formatted, workers: 4),
      data, 90_000, 8192)
    assert_equal with_formatted, deterministic, "formatted dictionary deterministic parallel output"

    # Pre-parallel stateful block followed by a parallel batch keeps the dictionary id
    # and only seeds the first chunk when it starts at frame offset 0.
    mixed = Zstd::StreamingEncoder.new(level: 1, checksum: true,
      dictionary: formatted, workers: 4)
    mixed_bytes = smt_stream_encode(mixed, data, 30_000, 8192, [30_000])
    assert_equal id, Zstd.frame_info(mixed_bytes).dictionary_id,
      "mixed stateful/parallel frame keeps dictionary id"
    assert_equal data, Zstd.decompress(mixed_bytes, dictionary: formatted),
      "mixed stateful/parallel dictionary roundtrip"
  end

  it "works through IO overloads and compress_to_io" do
    data = smt_fixture("text-like", 500_000)
    encoder = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    output = IO::Memory.new
    consumed = encoder.compress_to_io(IO::Memory.new(data), output, 16384)
    assert_equal data.size.to_u64, consumed, "compress_to_io consumed all input"
    frame = output.to_slice.dup
    assert_equal data, Zstd.decompress(frame), "compress_to_io roundtrip"
    assert_equal data, smt_decode_complete(frame, 4096, 4096),
      "compress_to_io streaming decode"

    io_encoder = Zstd::StreamingEncoder.new(level: 1, checksum: true, workers: 4)
    io_out = IO::Memory.new
    offset = 0
    while offset < data.size
      chunk = data[offset, Math.min(50_000, data.size - offset)]
      io_encoder.feed(chunk, io_out)
      offset += chunk.size
    end
    io_result = io_encoder.finish(io_out)
    assert io_result.frame_complete?, "IO finish complete"
    assert_equal data, Zstd.decompress(io_out.to_slice.dup), "IO finish roundtrip"
  end

  it "produces frames decodable by the zstd CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    ["text-like", "repetitive", "random"].each do |pattern|
      data = smt_fixture(pattern, 500_000)
      frame = smt_stream_encode(
        Zstd::StreamingEncoder.new(level: 3, checksum: true, workers: 4),
        data, 60_000, 8192)
      assert_equal data, zstd_cli_decompress(frame),
        "CLI decodes parallel streaming frame (#{pattern})"
    end
  end
end
