require "./spec_helper"
require "../src/zstd/streaming_encoder"
require "../src/zstd/streaming_decoder"

module StreamingEncoderSpecHelpers
  # Streams `data` through a fresh encoder in `input_chunk` pieces into
  # `output_size` buffers, optionally flushing at the given offsets.
  def streaming_compress(data : Bytes, input_chunk : Int32 = 4096,
                         output_size : Int32 = 4096,
                         flush_at : Array(Int32) = [] of Int32,
                         checksum : Bool = true,
                         level : Int32 = 3,
                         window_size : UInt64? = nil,
                         window_log : Int32? = nil) : Bytes
    encoder = if (ws = window_size) || (wl = window_log)
                Zstd::StreamingEncoder.new(level: level, checksum: checksum,
                  window_size: ws, window_log: wl)
              else
                Zstd::StreamingEncoder.new(level: level, checksum: checksum)
              end
    stream_frame(encoder, data, input_chunk, output_size, flush_at)
  end

  # Streams `data` through the given encoder in `input_chunk` pieces
  # into `output_size` buffers, optionally flushing at the given
  # offsets, and finishes the frame. Leaves the encoder finished; the
  # caller owns any `reset` needed before reuse.
  def stream_frame(encoder : Zstd::StreamingEncoder, data : Bytes,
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
        chunk = chunk[result.input_consumed, chunk.size - result.input_consumed] if result.input_consumed > 0
        flunk "encoder made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset = end_pos
      while flush_index < flush_at.size && flush_at[flush_index] <= offset
        do_flush(encoder, collected, output_size)
        flush_index += 1
      end
    end
    while flush_index < flush_at.size
      do_flush(encoder, collected, output_size)
      flush_index += 1
    end
    do_finish(encoder, collected, output_size)
    collected.to_slice.dup
  end

  # Compresses all of `data` through a fresh encoder re-offering the
  # unconsumed tail at `result.resume_input_offset` after every call,
  # into buffers of exactly `cap` bytes (cap must be positive).
  def capped_streaming_compress(data : Bytes, cap : Int32, checksum : Bool = true) : Bytes
    encoder = Zstd::StreamingEncoder.new(checksum: checksum)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      buffer = Bytes.new(cap)
      result = encoder.feed(data[offset, data.size - offset], buffer)
      assert_equal result.input_consumed, result.resume_input_offset, "resume cursor equals consumed"
      assert result.output_written <= cap, "cap #{cap} respected"
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "capped encoder made no progress at cap #{cap}" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      buffer = Bytes.new(cap)
      result = encoder.finish(buffer)
      assert_equal 0, result.resume_input_offset, "finish resume cursor is zero"
      assert result.output_written <= cap, "finish cap #{cap} respected"
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "capped finish made no progress at cap #{cap}" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  def do_flush(encoder : Zstd::StreamingEncoder, collected : IO::Memory, output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.flush(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "flush made no progress" if result.output_written == 0
    end
  end

  def do_finish(encoder : Zstd::StreamingEncoder, collected : IO::Memory, output_size : Int32) : Nil
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "finish made no progress" if result.output_written == 0
    end
  end

  def drain_close(encoder : Zstd::StreamingEncoder, collected : IO::Memory, output_size : Int32) : Zstd::StreamingEncoder::Result
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.close(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      return result if result.closed? || result.frame_complete?
      flunk "close made no progress" if result.output_written == 0
    end
  end

  # Decodes an open (unfinalized) frame prefix incrementally with
  # `StreamingDecoder.feed`, never calling `finish` (which rightly
  # reports truncation for an open frame).
  def decode_open_prefix(prefix : Bytes, chunk_input : Int32 = 1024,
                         output_size : Int32 = 1024) : Bytes
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    loop do
      buffer = Bytes.new(output_size)
      chunk = if offset < prefix.size
                prefix[offset, Math.min(chunk_input, prefix.size - offset)]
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

  # Asserts a streaming decoder decodes an open prefix incrementally
  # but rejects `finish` on it (truncated/open frame).
  def assert_open_frame_incomplete(prefix : Bytes, plaintext : Bytes) : Nil
    decoder = Zstd::StreamingDecoder.new
    assert_equal plaintext, decode_open_prefix(prefix), "open prefix decodes incrementally"
    buffer = Bytes.new(64)
    decoder.feed(prefix, buffer)
    loop do
      result = decoder.next_output(buffer)
      break unless result.output_full?
    end
    assert_raises(Zstd::CorruptionError) { decoder.finish(buffer) }
    nil
  end

  # Asserts `StreamingDecoder#end_input` rejects *prefix* as truncated
  # (empty stream, partial header/block, or partial checksum) rather
  # than accepting it as an OpenEnded frame boundary.
  def assert_end_input_rejected(prefix : Bytes) : Nil
    decoder = Zstd::StreamingDecoder.new
    out_buf = Bytes.new(1 << 20)
    unless prefix.empty?
      fed = decoder.feed(prefix, out_buf)
      assert_equal prefix.size, fed.input_consumed, "prefix consumed before end_input"
    end
    assert_raises(Zstd::CorruptionError) { decoder.end_input(out_buf) }
    nil
  end

  # Verifies a flushed (non-final) prefix: appends an empty final raw
  # block plus, when the frame carries a checksum, the xxHash64 of the
  # expected plaintext, then decodes with the one-shot Decoder. This
  # proves the prefix is a valid sequence of complete blocks whose
  # decompression is exactly `plaintext` and that no block in it was
  # marked last (an appended final block would otherwise be trailing
  # garbage / a second frame's magic would mismatch).
  def decode_flushed_prefix(prefix : Bytes, plaintext : Bytes, checksum : Bool) : Bytes
    frame = IO::Memory.new
    frame.write(prefix)
    last_empty = 1_u32
    frame.write_byte((last_empty & 0xFF).to_u32.to_u8)
    frame.write_byte(((last_empty >> 8) & 0xFF).to_u32.to_u8)
    frame.write_byte(((last_empty >> 16) & 0xFF).to_u32.to_u8)
    if checksum
      digest = (Zstd::XXH64.digest(plaintext) & 0xFFFF_FFFF_u64).to_u32
      frame.write_byte((digest & 0xFF).to_u8)
      frame.write_byte(((digest >> 8) & 0xFF).to_u8)
      frame.write_byte(((digest >> 16) & 0xFF).to_u8)
      frame.write_byte(((digest >> 24) & 0xFF).to_u8)
    end
    Zstd.decompress(frame.to_slice.dup)
  end

  # Parses block headers of a (possibly non-final) frame prefix.
  def prefix_block_headers(prefix : Bytes) : Array({Bool, UInt8, Int32})
    headers = [] of {Bool, UInt8, Int32}
    header = Zstd.frame_info(prefix)
    pos = header.header_size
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

  def block_headers(data : Bytes) : Array({Bool, UInt8, Int32})
    headers = [] of {Bool, UInt8, Int32}
    header = Zstd.frame_info(data)
    pos = header.header_size
    loop do
      value = Zstd.read_u24_le(data, pos)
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

  def compressible_pattern(size : Int32) : Bytes
    io = IO::Memory.new
    while io.size < size
      io.write("the quick brown fox jumps over the lazy dog 012345679 ".to_slice)
    end
    io.to_slice[0, size].dup
  end

  # Decodes a complete frame incrementally with StreamingDecoder
  # (chunked feed, bounded output, finish at the frame boundary).
  def streaming_decode_complete(frame : Bytes, input_chunk : Int32 = 4096,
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
    collected.to_slice.dup
  end
end

class Minitest::Spec
  include StreamingEncoderSpecHelpers

  # Decodes the predefined-FSE sequences of every compressed block in
  # *frame* and returns {literals_length, offset_value, resolved_offset}
  # triples by simulating the decoder's repeat-offset state (starting
  # {1, 4, 8}, persisted across blocks). Raises (fails the test via
  # exception) if a block is not a predefined-FSE compressed block
  # with raw/RLE/single-stream-Huffman literals in a shape this
  # helper understands; flunk is not a method here, so raise.
  def zstd_repeat_offset_sequences(frame : Bytes) : Array({Int32, Int32, Int32})
    info = Zstd.frame_info(frame)
    pos = info.header_size
    repeats = {1, 4, 8}
    prev_tables : {Zstd::FSE::DecodeTable?, Zstd::FSE::DecodeTable?, Zstd::FSE::DecodeTable?} = {nil, nil, nil}
    results = [] of {Int32, Int32, Int32}
    loop do
      header = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (header & 1_u32) != 0
      btype = ((header >> 1) & 3_u32).to_u8
      size = (header >> 3).to_i32
      if btype == Zstd::BlockType::COMPRESSED
        payload = frame[pos, size]
        block_results, repeats, tables = zstd_block_sequences(payload, repeats, prev_tables)
        prev_tables = {tables[0], tables[1], tables[2]}
        results.concat(block_results)
      end
      pos += btype == Zstd::BlockType::RLE ? 1 : size
      break if last
    end
    results
  end

  # Reads one sequences-section table mode from *payload*; returns
  # {table, bytes_consumed}. Modes: 0 predefined, 1 RLE, 2 FSE
  # description, 3 repeat of the previous block's table.

  # Collects the named {ll, of, ml} mode triples of every compressed
  # block in *frame*. Each field is the raw 2-bit sequences-section
  # mode for that table type: 0 predefined, 1 RLE, 2 FSE description,
  # 3 repeat of the previous block's table.
  def zstd_streaming_sequence_modes(frame : Bytes) : Array(NamedTuple(ll: UInt8, of: UInt8, ml: UInt8))
    info = Zstd.frame_info(frame)
    pos = info.header_size
    modes = [] of NamedTuple(ll: UInt8, of: UInt8, ml: UInt8)
    loop do
      header = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (header & 1_u32) != 0
      btype = ((header >> 1) & 3_u32).to_u8
      size = (header >> 3).to_i32
      if btype == Zstd::BlockType::COMPRESSED
        payload = frame[pos, size]
        seq_start = zstd_literals_section_size(payload)
        _n, seq_hdr = zstd_sequence_count(payload, seq_start)
        flags = payload[seq_start + seq_hdr]
        ll_mode = (flags >> 6) & 3_u8
        of_mode = (flags >> 4) & 3_u8
        ml_mode = (flags >> 2) & 3_u8
        modes << {ll: ll_mode, of: of_mode, ml: ml_mode}
      end
      pos += btype == Zstd::BlockType::RLE ? 1 : size
      break if last
    end
    modes
  end

  def zstd_sequence_table(payload : Bytes, cursor : Int32, mode : UInt8,
                          predefined : Zstd::FSE::DecodeTable,
                          previous : Zstd::FSE::DecodeTable?,
                          max_symbol : Int32, max_log : Int32) : {Zstd::FSE::DecodeTable, Int32}
    case mode
    when 0_u8
      {predefined, 0}
    when 1_u8
      {Zstd::FSE::DecodeTable.rle(payload[cursor].to_i32), 1}
    when 2_u8
      table, consumed = Zstd::FSE.read_table_description(
        payload[cursor, payload.size - cursor], max_symbol, max_log)
      {table, consumed}
    else
      previous_table = previous
      raise "repeat sequence table without previous table" if previous_table.nil?
      {previous_table.as(Zstd::FSE::DecodeTable), 0}
    end
  end

  def zstd_block_sequences(payload : Bytes, repeats : {Int32, Int32, Int32},
                           prev_tables : {Zstd::FSE::DecodeTable?, Zstd::FSE::DecodeTable?, Zstd::FSE::DecodeTable?}) : {Array({Int32, Int32, Int32}), {Int32, Int32, Int32}, {Zstd::FSE::DecodeTable, Zstd::FSE::DecodeTable, Zstd::FSE::DecodeTable}}
    seq_start = zstd_literals_section_size(payload)
    n, seq_hdr = zstd_sequence_count(payload, seq_start)
    flags = payload[seq_start + seq_hdr]
    raise "reserved sequence mode bits set, flags=#{flags}" unless (flags & 3_u8) == 0
    ll_mode = (flags >> 6) & 3_u8
    of_mode = (flags >> 4) & 3_u8
    ml_mode = (flags >> 2) & 3_u8
    cursor = seq_start + seq_hdr + 1
    ll_table, used = zstd_sequence_table(payload, cursor, ll_mode,
      Zstd::FSE::DecodeTable.predefined_literals_length, prev_tables[0], 35, 9)
    cursor += used
    of_table, used = zstd_sequence_table(payload, cursor, of_mode,
      Zstd::FSE::DecodeTable.predefined_offset, prev_tables[1], 31, 8)
    cursor += used
    ml_table, used = zstd_sequence_table(payload, cursor, ml_mode,
      Zstd::FSE::DecodeTable.predefined_match_length, prev_tables[2], 52, 9)
    cursor += used
    bitstream = payload[cursor, payload.size - cursor]
    reader = Zstd::BitReader.new(bitstream)
    states = {
      reader.read_bits(ll_table.accuracy_log).to_i32,
      reader.read_bits(of_table.accuracy_log).to_i32,
      reader.read_bits(ml_table.accuracy_log).to_i32,
    }
    r1, r2, r3 = repeats
    results = [] of {Int32, Int32, Int32}
    ll_state, of_state, ml_state = states
    n.times do |index|
      ll_len, offset_value, ll_state, of_state, ml_state =
        zstd_read_one_sequence(reader, ll_table, of_table, ml_table, ll_state, of_state, ml_state, index == n - 1)
      offset, r1, r2, r3 = zstd_resolve_offset(offset_value, ll_len == 0, r1, r2, r3)
      results << {ll_len, offset_value, offset}
    end
    if reader.bits_remaining != 0 || reader.overread?
      raise "sequence bitstream not fully consumed"
    end
    {results, {r1, r2, r3}, {ll_table, of_table, ml_table}}
  end

  def zstd_read_one_sequence(reader : Zstd::BitReader,
                             ll_table : Zstd::FSE::DecodeTable,
                             of_table : Zstd::FSE::DecodeTable,
                             ml_table : Zstd::FSE::DecodeTable,
                             ll_state : Int32, of_state : Int32,
                             ml_state : Int32, last : Bool) : {Int32, Int32, Int32, Int32, Int32}
    ll_entry = ll_table[ll_state]
    of_entry = of_table[of_state]
    ml_entry = ml_table[ml_state]
    offset_value = (1 << of_entry.symbol) +
                   (of_entry.symbol > 0 ? reader.read_bits(of_entry.symbol).to_i32 : 0)
    if zstd_ml_bits(ml_entry.symbol) > 0
      reader.read_bits(zstd_ml_bits(ml_entry.symbol))
    end
    ll_extra = zstd_ll_bits(ll_entry.symbol) > 0 ? reader.read_bits(zstd_ll_bits(ll_entry.symbol)).to_i32 : 0
    ll_len = zstd_ll_base(ll_entry.symbol) + ll_extra
    return {ll_len, offset_value, ll_state, of_state, ml_state} if last
    ll_state = ll_entry.baseline + (ll_entry.nb_bits > 0 ? reader.read_bits(ll_entry.nb_bits).to_i32 : 0)
    ml_state = ml_entry.baseline + (ml_entry.nb_bits > 0 ? reader.read_bits(ml_entry.nb_bits).to_i32 : 0)
    of_state = of_entry.baseline + (of_entry.nb_bits > 0 ? reader.read_bits(of_entry.nb_bits).to_i32 : 0)
    {ll_len, offset_value, ll_state, of_state, ml_state}
  end

  # Size in bytes of the literals section starting a compressed block
  # payload, for shapes the encoders in this repo emit (raw, RLE, and
  # single-stream Huffman).
  def zstd_literals_section_size(payload : Bytes) : Int32
    first = payload[0]
    lit_type = first & 3_u8
    fmt = (first >> 2) & 3_u8
    if lit_type <= 1_u8
      case fmt
      when 0_u8, 2_u8
        regen = (first >> 3).to_i32
        1 + (lit_type == 1_u8 ? 1 : regen)
      when 1_u8
        regen = ((Zstd.read_u16_le(payload, 0).to_u32 >> 4).to_i32)
        2 + (lit_type == 1_u8 ? 1 : regen)
      else
        regen = ((Zstd.read_u24_le(payload, 0) >> 4).to_i32)
        3 + (lit_type == 1_u8 ? 1 : regen)
      end
    else
      case fmt
      when 0_u8
        value = Zstd.read_u24_le(payload, 0)
        3 + ((value >> 14) & 0x3FF_u32).to_i32
      when 1_u8
        value = Zstd.read_u24_le(payload, 0)
        3 + ((value >> 14) & 0x3FF_u32).to_i32
      when 2_u8
        value = Zstd.read_u32_le(payload, 0)
        4 + ((value >> 18) & 0x3FFF_u32).to_i32
      else
        value = Zstd.read_u32_le(payload, 0).to_u64 | (payload[4].to_u64 << 32)
        5 + ((value >> 22) & 0xFFFFF_u64).to_i32
      end
    end
  end

  def zstd_sequence_count(payload : Bytes, start : Int32) : {Int32, Int32}
    first = payload[start].to_i32
    if first < 128
      {first, 1}
    elsif first < 255
      {((first - 128) << 8) + payload[start + 1].to_i32, 2}
    else
      {payload[start + 1].to_i32 + (payload[start + 2].to_i32 << 8) + 0x7F00, 3}
    end
  end

  # The decoder's canonical repeat-offset resolution (mirrors
  # `Decoder#resolve_offset`); returns {resolved, new_r1, new_r2, new_r3}.
  def zstd_resolve_offset(offset_value : Int32, ll_zero : Bool,
                          r1 : Int32, r2 : Int32, r3 : Int32) : {Int32, Int32, Int32, Int32}
    return {offset_value - 3, offset_value - 3, r1, r2} if offset_value > 3
    if ll_zero
      case offset_value
      when 1 then {r2, r2, r1, r3}
      when 2 then {r3, r3, r1, r2}
      else        {r1 - 1, r1 - 1, r1, r2}
      end
    else
      case offset_value
      when 1 then {r1, r1, r2, r3}
      when 2 then {r2, r2, r1, r3}
      else        {r3, r3, r1, r2}
      end
    end
  end

  def zstd_ll_base(symbol : Int32) : Int32
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22,
     24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
     32768, 65536][symbol]
  end

  def zstd_ll_bits(symbol : Int32) : Int32
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
     3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16][symbol]
  end

  def zstd_ml_bits(symbol : Int32) : Int32
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
     0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7,
     8, 9, 10, 11, 12, 13, 14, 15, 16][symbol]
  end
end

describe "zstd streaming encoder basic" do
  it "compresses empty input with and without checksum" do
    [true, false].each do |checksum|
      data = Bytes.empty
      frame_bytes = streaming_compress(data, checksum: checksum)
      assert_equal data, Zstd.decompress(frame_bytes), "empty roundtrip checksum=#{checksum}"
      info = Zstd.frame_info(frame_bytes)
      assert_equal checksum, info.content_checksum?, "checksum flag"
      refute info.single_segment?, "streaming header is not single segment"
      assert_equal nil, info.frame_content_size, "unknown content size"
      headers = block_headers(frame_bytes)
      assert_equal 1, headers.size, "one final block"
      assert headers[0][0], "final block flagged last"
    end
  end

  it "compresses one byte input" do
    data = "x".to_slice.dup
    frame_bytes = streaming_compress(data)
    assert_equal data, Zstd.decompress(frame_bytes), "one byte roundtrip"
  end

  it "compresses multi-chunk input smaller than a block" do
    data = compressible_pattern(5000)
    frame_bytes = streaming_compress(data, input_chunk: 777)
    assert_equal data, Zstd.decompress(frame_bytes), "chunked roundtrip"
  end

  it "compresses random incompressible data" do
    data = random_bytes(50_000, 1234_u64)
    frame_bytes = streaming_compress(data, input_chunk: 8192)
    assert_equal data, Zstd.decompress(frame_bytes), "random roundtrip"
  end

  it "reports input consumed output written and totals" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(64)
    result = encoder.feed("hello".to_slice, buffer)
    assert_equal 5, result.input_consumed, "consumed"
    assert_equal 0, result.output_written, "no block yet"
    assert result.needs_more_input?, "needs more input"
    assert result.operation_complete?, "complete"
    refute result.frame_complete?, "not complete frame"
    assert_equal 5_u64, encoder.total_input_size, "total input"
    assert_equal 5, encoder.pending_input_size, "pending input"

    fin = encoder.finish(buffer)
    assert fin.frame_complete?, "finish complete"
    assert_equal 5_u64, encoder.total_input_size, "total after finish"
    assert_equal fin.output_written.to_u64, encoder.total_output_size, "total output tracked"
    assert encoder.finished?, "finished flag"
  end

  it "raises after finish until reset" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(64)
    encoder.finish(buffer)
    assert_raises(Zstd::Error) { encoder.feed("x".to_slice, buffer) }
    assert_raises(Zstd::Error) { encoder.flush(buffer) }
    # finish again is idempotent
    again = encoder.finish(buffer)
    assert again.frame_complete?, "second finish complete"
    assert_equal 0, again.output_written, "no extra output"
  end

  it "rejects invalid level" do
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(level: 23) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(level: -131_073) }
  end

  it "works at several levels" do
    data = compressible_pattern(20_000)
    [-5, 0, 1, 3, 9, 19].each do |level|
      frame_bytes = streaming_compress(data, level: level)
      assert_equal data, Zstd.decompress(frame_bytes), "level #{level} roundtrip"
    end
  end
end

describe "zstd streaming encoder equivalence" do
  it "byte at a time equals bulk byte for byte" do
    data = compressible_pattern(70_000)
    bulk = streaming_compress(data, input_chunk: 70_000, output_size: 1 << 20)
    bytewise = streaming_compress(data, input_chunk: 1, output_size: 4096)
    assert_equal bulk, bytewise, "byte-at-a-time identical to bulk"
    assert_equal data, Zstd.decompress(bytewise), "bytewise decodes"
  end

  it "different chunkings give identical bytes across blocks" do
    data = compressible_pattern(200_000)
    bulk = streaming_compress(data, input_chunk: 200_000)
    chunked = streaming_compress(data, input_chunk: 13_337)
    assert_equal bulk, chunked, "chunking invariant over multiple blocks"
    assert_equal data, Zstd.decompress(chunked), "multi-block roundtrip"
  end

  it "matches matches spanning block boundaries via history" do
    # Second block repeats the first block's pattern; with history the
    # second block should compress (or at least decode correctly).
    pattern = compressible_pattern(140_000)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(pattern)
    slice = joined.to_slice.dup
    frame_bytes = streaming_compress(slice, input_chunk: 4096)
    assert_equal slice, Zstd.decompress(frame_bytes), "history spanning roundtrip"
    headers = block_headers(frame_bytes)
    assert headers.size >= 2, "multiple blocks"
  end
end

describe "zstd streaming encoder backpressure" do
  it "pauses and resumes with tiny output buffers without losing bytes" do
    data = compressible_pattern(40_000)
    expected = streaming_compress(data, output_size: 1 << 20)
    [1, 3, 7, 64].each do |size|
      frame_bytes = streaming_compress(data, input_chunk: 8192, output_size: size)
      assert_equal expected, frame_bytes, "output size #{size} identical bytes"
      assert_equal data, Zstd.decompress(frame_bytes), "output size #{size} decodes"
    end
  end

  it "does not consume input while output is pending" do
    encoder = Zstd::StreamingEncoder.new
    data = compressible_pattern(200_000)
    buffer = Bytes.new(8)
    first = encoder.feed(data, buffer)
    assert first.input_consumed > 0, "some consumed"
    assert first.needs_more_output?, "backpressured"
    collected = IO::Memory.new
    collected.write(buffer[0, first.output_written]) if first.output_written > 0
    # Offering more input while pending must not consume it.
    second = encoder.feed(data[first.input_consumed, 100], buffer)
    assert_equal 0, second.input_consumed, "no consumption while pending"
    assert(second.needs_more_output? || second.output_written > 0, "draining")
    collected.write(buffer[0, second.output_written]) if second.output_written > 0
    consumed = first.input_consumed
    loop do
      b = Bytes.new(8)
      r = consumed < data.size ? encoder.feed(data[consumed, data.size - consumed], b) : encoder.feed(Bytes.empty, b)
      collected.write(b[0, r.output_written]) if r.output_written > 0
      consumed += r.input_consumed
      break if consumed >= data.size && !r.needs_more_output?
      flunk "no progress draining" if r.input_consumed == 0 && r.output_written == 0
    end
    until encoder.finished?
      b = Bytes.new(8)
      r = encoder.finish(b)
      collected.write(b[0, r.output_written]) if r.output_written > 0
      flunk "finish no progress" if r.output_written == 0 && !r.frame_complete?
    end
    assert_equal data, Zstd.decompress(collected.to_slice.dup), "backpressure roundtrip"
  end

  it "handles zero-sized output buffer" do
    encoder = Zstd::StreamingEncoder.new
    data = "hello hello hello".to_slice
    empty = Bytes.empty
    result = encoder.feed(data, empty)
    assert_equal data.size, result.input_consumed, "consumed into pending input"
    assert_equal 0, result.output_written, "nowhere to write"
    fin = encoder.finish(empty)
    assert_equal 0, fin.output_written, "still nowhere"
    assert fin.needs_more_output?, "pending output"
    assert encoder.pending_output_size > 0, "output buffered"
    buffer = Bytes.new(4096)
    done = encoder.finish(buffer)
    assert done.frame_complete?, "drained on retry"
    assert_equal data, Zstd.decompress(buffer[0, done.output_written].dup), "zero-buffer roundtrip"
  end
end

describe "zstd streaming encoder flush" do
  it "emits a partial non-final block at flush" do
    encoder = Zstd::StreamingEncoder.new
    data = compressible_pattern(10_000)
    buffer = Bytes.new(1 << 20)
    encoder.feed(data, buffer)
    flushed = encoder.flush(buffer)
    assert flushed.operation_complete?, "flush complete"
    assert flushed.flush_complete?, "flush_complete status"
    prefix = buffer[0, flushed.output_written].dup
    decoded = decode_flushed_prefix(prefix, data, checksum: true)
    assert_equal data, decoded, "flushed prefix decodes to fed input"
    prefix_headers = prefix_block_headers(prefix)
    assert_equal 1, prefix_headers.size, "one flushed block"
    refute prefix_headers[0][0], "flushed block is not last"
    # CLI also accepts the completed prefix.
    if zstd_cli
      completed = IO::Memory.new
      completed.write(prefix)
      completed.write("\x01\x00\x00".to_slice)
      digest = (Zstd::XXH64.digest(data) & 0xFFFF_FFFF_u64).to_u32
      completed.write_bytes(digest, IO::ByteFormat::LittleEndian)
      assert_equal data, zstd_cli_decompress(completed.to_slice.dup), "CLI decodes flushed prefix"
    end
    encoder.feed("tail".to_slice, buffer)
    fin = encoder.finish(buffer)
    total = IO::Memory.new
    total.write(prefix)
    total.write(buffer[0, fin.output_written])
    assert_equal data + "tail".to_slice, Zstd.decompress(total.to_slice.dup), "flush then finish decodes"
    hs = block_headers(total.to_slice.dup)
    refute hs[0][0], "first (flushed) block not last"
    assert hs[-1][0], "final block last"
  end

  it "flush with no pending input is a no-op" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(64)
    result = encoder.flush(buffer)
    assert result.operation_complete?, "no-op complete"
    assert result.flush_complete?, "no-op flush complete"
    assert_equal Zstd::StreamingEncoder::Status::FlushComplete, result.status, "no-op flush status"
    refute result.needs_more_input?, "flush does not report need-more-input"
    assert_equal 0, result.output_written, "nothing written"
    assert_equal 0, result.input_consumed, "nothing consumed"
    # Also after a completed flush.
    encoder.feed("abc".to_slice, buffer)
    encoder.flush(buffer)
    again = encoder.flush(buffer)
    assert_equal 0, again.output_written, "second flush no-op"
    fin = encoder.finish(buffer)
    assert fin.frame_complete?, "finishes"
  end

  it "supports multiple flushes in one frame" do
    parts = ["one-".to_slice, "two-two-".to_slice, "three-three-three".to_slice]
    encoder = Zstd::StreamingEncoder.new
    collected = IO::Memory.new
    buffer = Bytes.new(4096)
    parts.each do |part|
      r = encoder.feed(part, buffer)
      collected.write(buffer[0, r.output_written]) if r.output_written > 0
      loop do
        f = encoder.flush(buffer)
        collected.write(buffer[0, f.output_written]) if f.output_written > 0
        break unless f.needs_more_output?
      end
    end
    loop do
      f = encoder.finish(buffer)
      collected.write(buffer[0, f.output_written]) if f.output_written > 0
      break if f.frame_complete?
    end
    expected = parts.map { |part| String.new(part) }.join.to_slice
    assert_equal expected, Zstd.decompress(collected.to_slice.dup), "multi-flush roundtrip"
    hs = block_headers(collected.to_slice.dup)
    assert hs.size >= 3, "at least one block per flush"
    refute hs[0][0], "flush block 0 not last"
    refute hs[1][0], "flush block 1 not last"
  end

  it "flushes when input spans multiple full blocks" do
    data = compressible_pattern(300_000)
    frame_bytes = streaming_compress(data, input_chunk: 100_000, output_size: 8192, flush_at: [150_000])
    assert_equal data, Zstd.decompress(frame_bytes), "flush across blocks roundtrip"
    hs = block_headers(frame_bytes)
    assert hs.size >= 3, "full block + flushed partial + final"
    refute hs[0][0], "full block not last"
    refute hs[1][0], "flushed block not last"
    assert hs[-1][0], "final last"
  end

  it "flushed bytes form a decodable block prefix" do
    encoder = Zstd::StreamingEncoder.new
    first = compressible_pattern(5000)
    second = compressible_pattern(3000)
    collected = IO::Memory.new
    buffer = Bytes.new(8192)
    encoder.feed(first, buffer)
    f = encoder.flush(buffer)
    collected.write(buffer[0, f.output_written]) if f.output_written > 0
    prefix = collected.to_slice.dup
    assert_equal first, decode_flushed_prefix(prefix, first, checksum: true), "prefix decodes to first part"
    encoder.feed(second, buffer)
    loop do
      fin = encoder.finish(buffer)
      collected.write(buffer[0, fin.output_written]) if fin.output_written > 0
      break if fin.frame_complete?
    end
    assert_equal first + second, Zstd.decompress(collected.to_slice.dup), "whole frame decodes"
  end

  it "flush backpressure emits the partial block exactly once" do
    data = compressible_pattern(60_000)
    bulk = streaming_compress(data, output_size: 1 << 20, flush_at: [60_000])
    tiny = streaming_compress(data, output_size: 5, flush_at: [60_000])
    assert_equal bulk, tiny, "tiny-output flush identical"
    assert_equal data, Zstd.decompress(tiny), "tiny flush decodes"
  end
end

describe "zstd streaming encoder finish and reuse" do
  it "finish without checksum omits the tail" do
    data = compressible_pattern(2000)
    with_sum = streaming_compress(data, checksum: true)
    without = streaming_compress(data, checksum: false)
    assert_equal with_sum.size - 4, without.size, "checksum is 4 bytes"
    refute Zstd.frame_info(without).content_checksum?, "no checksum flag"
    assert Zstd.frame_info(with_sum).content_checksum?, "checksum flag set"
    assert_equal data, Zstd.decompress(without), "no-checksum roundtrip"
    assert_equal data, Zstd.decompress(with_sum), "checksum roundtrip"
  end

  it "finish on empty frame emits header final empty block and checksum" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    buffer = Bytes.new(64)
    result = encoder.finish(buffer)
    assert result.frame_complete?, "complete"
    frame_bytes = buffer[0, result.output_written].dup
    assert_equal 6 + 3 + 4, frame_bytes.size, "header + block header + checksum"
    assert_equal Bytes.empty, Zstd.decompress(frame_bytes), "decodes empty"
  end

  it "is reusable for repeated sessions after reset" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(8192)
    collected = IO::Memory.new
    [("first session data " * 10).to_slice.dup, "second!".to_slice, Bytes.empty].each do |data|
      encoder.reset unless collected.size == 0 && data.size > 0 && encoder.total_input_size == 0
      encoder.reset if encoder.finished?
      offset = 0
      while offset < data.size
        r = encoder.feed(data[offset, data.size - offset], buffer)
        collected.write(buffer[0, r.output_written]) if r.output_written > 0
        offset += r.input_consumed
        flunk "no progress" if r.input_consumed == 0 && r.output_written == 0
      end
      loop do
        f = encoder.flush(buffer)
        collected.write(buffer[0, f.output_written]) if f.output_written > 0
        break unless f.needs_more_output?
      end
      loop do
        fin = encoder.finish(buffer)
        collected.write(buffer[0, fin.output_written]) if fin.output_written > 0
        break if fin.frame_complete?
      end
      assert_equal data, Zstd.decompress(collected.to_slice.dup), "session decodes"
      collected = IO::Memory.new
      encoder.reset
      assert_equal 0_u64, encoder.total_input_size, "reset clears totals"
      refute encoder.finished?, "reset clears finished"
    end
  end

  it "compress_to_io streams without buffers" do
    data = compressible_pattern(250_000)
    encoder = Zstd::StreamingEncoder.new
    output = IO::Memory.new
    consumed = encoder.compress_to_io(IO::Memory.new(data), output, chunk_size: 4096)
    assert_equal data.size.to_u64, consumed, "io consumed"
    assert_equal data, Zstd.decompress(output.to_slice.dup), "io roundtrip"
    assert encoder.finished?, "io finished"
  end

  it "IO feed flush finish overloads work" do
    encoder = Zstd::StreamingEncoder.new
    output = IO::Memory.new
    encoder.feed(("io overload " * 100).to_slice, output)
    encoder.flush(output)
    encoder.feed("more".to_slice, output)
    encoder.finish(output)
    assert_equal (("io overload " * 100).to_slice) + "more".to_slice,
      Zstd.decompress(output.to_slice.dup), "io overloads roundtrip"
  end
end

describe "zstd streaming encoder interop" do
  it "output decodes with the zstd CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    data = compressible_pattern(150_000)
    frame_bytes = streaming_compress(data, input_chunk: 31_337, output_size: 1024, flush_at: [50_000, 100_000])
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI decodes streaming output"
    assert_equal data, Zstd.decompress(frame_bytes), "internal decoder agrees"
  end

  it "flushed frames decode with the zstd CLI after finish" do
    skip "zstd CLI not installed" unless zstd_cli
    data = random_bytes(20_000, 7_u64)
    frame_bytes = streaming_compress(data, input_chunk: 4096, flush_at: [4096, 8192])
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI decodes flushed frame"
  end

  it "flushed output decodes identically when completed at each flush" do
    data = compressible_pattern(120_000)
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(4096)
    collected = IO::Memory.new
    first_len = 40_000
    encoder.feed(data[0, first_len], buffer)
    loop do
      f = encoder.flush(buffer)
      collected.write(buffer[0, f.output_written]) if f.output_written > 0
      break unless f.needs_more_output?
    end
    prefix = collected.to_slice.dup
    assert_equal data[0, first_len], decode_flushed_prefix(prefix, data[0, first_len], checksum: true), "mid-stream flush prefix"
    rest = data[first_len, data.size - first_len]
    offset = 0
    while offset < rest.size
      r = encoder.feed(rest[offset, rest.size - offset], buffer)
      collected.write(buffer[0, r.output_written]) if r.output_written > 0
      offset += r.input_consumed
      flunk "no progress" if r.input_consumed == 0 && r.output_written == 0
    end
    loop do
      fin = encoder.finish(buffer)
      collected.write(buffer[0, fin.output_written]) if fin.output_written > 0
      break if fin.frame_complete?
    end
    assert_equal data, Zstd.decompress(collected.to_slice.dup), "flushed-at-40k roundtrip"
  end

  it "emits unknown content size and non-single-segment header" do
    frame_bytes = streaming_compress("hello".to_slice)
    info = Zstd.frame_info(frame_bytes)
    assert_equal nil, info.frame_content_size, "unknown size"
    refute info.single_segment?, "not single segment"
    assert_equal 6, info.header_size, "magic + descriptor + window"
  end
end

describe "zstd streaming encoder unknown content size headers" do
  it "raw header bytes declare no content size and a window descriptor" do
    [true, false].each do |checksum|
      frame_bytes = streaming_compress(compressible_pattern(5000), checksum: checksum)
      assert_equal 0x28, frame_bytes[0], "magic byte 0"
      assert_equal 0xB5, frame_bytes[1], "magic byte 1"
      assert_equal 0x2F, frame_bytes[2], "magic byte 2"
      assert_equal 0xFD, frame_bytes[3], "magic byte 3"
      descriptor = frame_bytes[4]
      assert_equal 0_u8, (descriptor >> 6) & 0x03_u8, "FCS flag absent checksum=#{checksum}"
      assert_equal 0_u8, descriptor & 0x20_u8, "single-segment off checksum=#{checksum}"
      assert_equal 0_u8, descriptor & 0x08_u8, "reserved bit off checksum=#{checksum}"
      assert_equal(checksum ? 1_u8 : 0_u8, (descriptor >> 2) & 0x01_u8, "checksum bit checksum=#{checksum}")
      assert_equal 0_u8, descriptor & 0x03_u8, "dictionary id flag absent checksum=#{checksum}"
      assert_equal 0x68_u8, frame_bytes[5], "default 8 MiB window descriptor checksum=#{checksum}"
      info = Zstd.frame_info(frame_bytes)
      assert_equal 0_u8, info.frame_content_size_flag, "frame_info FCS flag checksum=#{checksum}"
      assert_equal nil, info.frame_content_size, "frame_info unknown size checksum=#{checksum}"
      assert_equal 8_388_608_u64, info.window_size, "frame_info window size checksum=#{checksum}"
      assert_equal 6, info.header_size, "frame_info header size checksum=#{checksum}"
    end
  end

  it "default window is 8 MiB and configurable windows round up to descriptor values" do
    encoder = Zstd::StreamingEncoder.new
    assert_equal 8_388_608_u64, encoder.window_size, "default window size"
    assert_equal 0x68_u8, encoder.window_descriptor, "default window descriptor"
    assert_equal 23, encoder.window_log, "default window log"
    assert_equal 8_388_608_u64, Zstd::StreamingEncoder::MAX_WINDOW_SIZE, "max window constant"
    assert_equal 1024_u64, Zstd::StreamingEncoder::MIN_WINDOW_SIZE, "min window constant"
    assert_equal 1024_u64, Zstd::StreamingEncoder.new(window_size: 1024_u64).window_size, "1 KiB exact"
    assert_equal 0x00_u8, Zstd::StreamingEncoder.new(window_size: 1024_u64).window_descriptor, "1 KiB descriptor"
    assert_equal 65_536_u64, Zstd::StreamingEncoder.new(window_size: 65_536_u64).window_size, "64 KiB exact"
    assert_equal 0x30_u8, Zstd::StreamingEncoder.new(window_size: 65_536_u64).window_descriptor, "64 KiB descriptor"
    assert_equal 106_496_u64, Zstd::StreamingEncoder.new(window_size: 100_000_u64).window_size, "100000 rounds up to 106496"
    assert_equal 1152_u64, Zstd::StreamingEncoder.new(window_size: 1025_u64).window_size, "1025 rounds up to 1152"
    assert_equal 65_536_u64, Zstd::StreamingEncoder.new(window_log: 16).window_size, "window_log 16"
    assert_equal 8_388_608_u64, Zstd::StreamingEncoder.new(window_log: 23).window_size, "window_log 23"
    assert_equal 8_388_608_u64, Zstd::StreamingEncoder.effective_window_size(8_388_608_u64), "effective at max"
    assert_equal 1024_u64, Zstd::StreamingEncoder.effective_window_size(1024_u64), "effective at min"
  end

  it "rejects out of range and conflicting window configuration" do
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_size: 0_u64) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_size: 1023_u64) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_size: 8_388_609_u64) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_log: 9) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_log: 24) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_log: -1) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(window_size: 65_536_u64, window_log: 16) }
  end

  it "small and large streams roundtrip with checksum on and off" do
    [Bytes.empty, "x".to_slice, compressible_pattern(5000), random_bytes(4096, 42_u64)].each do |data|
      [true, false].each do |checksum|
        frame_bytes = streaming_compress(data, checksum: checksum)
        info = Zstd.frame_info(frame_bytes)
        assert_equal nil, info.frame_content_size, "unknown size len=#{data.size} checksum=#{checksum}"
        assert_equal checksum, info.content_checksum?, "checksum flag len=#{data.size} checksum=#{checksum}"
        assert_equal data, Zstd.decompress(frame_bytes), "one-shot roundtrip len=#{data.size} checksum=#{checksum}"
        assert_equal data, streaming_decode_complete(frame_bytes, 777, 333), "streaming roundtrip len=#{data.size} checksum=#{checksum}"
      end
    end
    large = compressible_pattern(200_000)
    [true, false].each do |checksum|
      frame_bytes = streaming_compress(large, checksum: checksum, input_chunk: 8192)
      assert_equal large, Zstd.decompress(frame_bytes), "large one-shot checksum=#{checksum}"
      assert_equal large, streaming_decode_complete(frame_bytes, 8192, 4096), "large streaming checksum=#{checksum}"
    end
  end

  it "configured smaller window trims history and still decodes everywhere" do
    data = compressible_pattern(300_000)
    [1024_u64, 65_536_u64].each do |requested|
      [true, false].each do |checksum|
        frame_bytes = streaming_compress(data, checksum: checksum, window_size: requested)
        info = Zstd.frame_info(frame_bytes)
        assert_equal requested, info.window_size, "header window matches requested #{requested} checksum=#{checksum}"
        assert_equal nil, info.frame_content_size, "unknown size window=#{requested}"
        refute info.single_segment?, "not single segment window=#{requested}"
        assert_equal data, Zstd.decompress(frame_bytes), "one-shot decodes small window=#{requested} checksum=#{checksum}"
        assert_equal data, streaming_decode_complete(frame_bytes, 4096, 1024), "streaming decodes small window=#{requested} checksum=#{checksum}"
      end
    end
  end

  it "configured smaller window still works via CLI and after reset" do
    skip "zstd CLI not installed" unless zstd_cli
    data = compressible_pattern(200_000)
    frame_bytes = streaming_compress(data, window_size: 65_536_u64)
    assert_equal 65_536_u64, Zstd.frame_info(frame_bytes).window_size, "CLI frame window"
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI decodes small-window frame"
    encoder = Zstd::StreamingEncoder.new(window_size: 65_536_u64)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output, chunk_size: 8192)
    assert_equal data, zstd_cli_decompress(output.to_slice.dup), "CLI decodes compress_to_io small window"
    encoder.reset
    assert_equal 65_536_u64, encoder.window_size, "window survives reset"
    output2 = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output2, chunk_size: 8192)
    assert_equal 65_536_u64, Zstd.frame_info(output2.to_slice.dup).window_size, "window after reset"
    assert_equal data, Zstd.decompress(output2.to_slice.dup), "roundtrip after reset"
  end

  it "window_log and flush and close paths emit the configured window" do
    data = compressible_pattern(10_000)
    frame_bytes = streaming_compress(data, window_log: 16)
    assert_equal 65_536_u64, Zstd.frame_info(frame_bytes).window_size, "window_log header"
    assert_equal data, Zstd.decompress(frame_bytes), "window_log roundtrip"
    encoder = Zstd::StreamingEncoder.new(window_size: 65_536_u64, checksum: false)
    collected = IO::Memory.new
    buffer = Bytes.new(8192)
    encoder.feed(data, buffer)
    flushed = encoder.flush(buffer)
    collected.write(buffer[0, flushed.output_written]) if flushed.output_written > 0
    assert_equal 65_536_u64, Zstd.frame_info(collected.to_slice.dup).window_size, "flushed prefix window"
    encoder.reset
    encoder.feed(data, buffer)
    drain_close(encoder, collected, 8192)
    assert_equal 65_536_u64, encoder.window_size, "window retained through close"
  end
end

describe "zstd streaming encoder close open frames" do
  it "close after flush emits no final block and no checksum" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(5000)
    buffer = Bytes.new(8192)
    encoder.feed(data, buffer)
    f = encoder.flush(buffer)
    collected = IO::Memory.new
    collected.write(buffer[0, f.output_written]) if f.output_written > 0
    result = drain_close(encoder, collected, 8192)
    assert result.closed?, "close sealed"
    assert encoder.closed?, "closed flag"
    assert encoder.finished?, "finished after close"
    prefix = collected.to_slice.dup
    assert_equal data, decode_open_prefix(prefix), "open prefix decodes"
    headers = prefix_block_headers(prefix)
    assert_equal 1, headers.size, "one flushed block"
    refute headers[0][0], "no last block written"
    assert_equal 0, encoder.pending_output_size, "no pending output"
    assert_equal 0, encoder.pending_input_size, "no pending input"
  end

  it "close without prior flush flushes buffered input non-finally" do
    encoder = Zstd::StreamingEncoder.new(checksum: false)
    data = compressible_pattern(3000)
    buffer = Bytes.new(4096)
    encoder.feed(data, buffer)
    collected = IO::Memory.new
    result = drain_close(encoder, collected, 4096)
    assert result.closed?, "closed"
    prefix = collected.to_slice.dup
    refute prefix.empty?, "close emitted flushed block"
    assert_equal data, decode_open_prefix(prefix), "close-flushed prefix decodes"
    headers = prefix_block_headers(prefix)
    assert headers.none? { |header| header[0] }, "no final block"
  end

  it "close on a fresh encoder emits nothing and stays open" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(64)
    result = encoder.close(buffer)
    assert result.closed?, "closed fresh"
    assert_equal 0, result.output_written, "nothing emitted"
    assert encoder.closed?, "closed flag"
    again = encoder.close(buffer)
    assert again.closed?, "close idempotent"
    assert_equal 0, again.output_written, "idempotent nothing"
  end

  it "close drains pending output from a prior flush exactly once" do
    data = compressible_pattern(60_000)
    bulk = Zstd::StreamingEncoder.new(checksum: true)
    collected_bulk = IO::Memory.new
    bbuffer = Bytes.new(1 << 20)
    bulk.feed(data, bbuffer)
    bf = bulk.flush(bbuffer)
    collected_bulk.write(bbuffer[0, bf.output_written]) if bf.output_written > 0
    drain_close(bulk, collected_bulk, 1 << 20)
    expected_bytes = collected_bulk.to_slice.dup

    encoder = Zstd::StreamingEncoder.new(checksum: true)
    collected = IO::Memory.new
    tiny = Bytes.new(5)
    encoder.feed(data, Bytes.new(1 << 20))
    result = encoder.flush(tiny)
    assert result.needs_more_output?, "flush backpressured"
    collected.write(tiny[0, result.output_written]) if result.output_written > 0
    drain_close(encoder, collected, 7)
    assert_equal expected_bytes, collected.to_slice.dup, "tiny-drained close identical"
    assert_equal data, decode_open_prefix(collected.to_slice.dup), "drained open frame decodes"
  end

  it "close with zero sized buffer leaves flushed output pending" do
    encoder = Zstd::StreamingEncoder.new
    data = "hello hello hello".to_slice
    encoder.feed(data, Bytes.empty)
    result = encoder.close(Bytes.empty)
    assert result.needs_more_output?, "pending after zero close"
    refute encoder.closed?, "not sealed until drained"
    assert encoder.pending_output_size > 0, "output pending"
    collected = IO::Memory.new
    drained = drain_close(encoder, collected, 4096)
    assert drained.closed?, "sealed after drain"
    assert_equal data, decode_open_prefix(collected.to_slice.dup), "zero-buffer close decodes"
  end

  it "finish after flush still writes final block and checksum" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(4000)
    buffer = Bytes.new(8192)
    encoder.feed(data, buffer)
    f = encoder.flush(buffer)
    collected = IO::Memory.new
    collected.write(buffer[0, f.output_written]) if f.output_written > 0
    encoder.feed("tail".to_slice, buffer)
    fin = encoder.finish(buffer)
    collected.write(buffer[0, fin.output_written]) if fin.output_written > 0
    frame_bytes = collected.to_slice.dup
    assert fin.frame_complete?, "finish complete"
    assert_equal data + "tail".to_slice, Zstd.decompress(frame_bytes), "finish after flush roundtrip"
    headers = block_headers(frame_bytes)
    refute headers[0][0], "flush block not last"
    assert headers[-1][0], "final block last"
    if zstd_cli
      assert_equal data + "tail".to_slice, zstd_cli_decompress(frame_bytes), "CLI reads finish-after-flush"
    end
  end

  it "finish after close raises and close after finish is frame complete" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(64)
    encoder.feed("abc".to_slice, buffer)
    encoder.close(buffer)
    assert_raises(Zstd::Error) { encoder.finish(buffer) }
    assert_raises(Zstd::Error) { encoder.feed("x".to_slice, buffer) }
    assert_raises(Zstd::Error) { encoder.flush(buffer) }

    other = Zstd::StreamingEncoder.new
    other.finish(buffer)
    closed = other.close(buffer)
    assert closed.frame_complete?, "close after finish is frame complete"
    refute closed.closed?, "not reported closed"
    refute other.closed?, "closed flag unset after finish"
  end

  it "abandon discards buffered input and pending output" do
    encoder = Zstd::StreamingEncoder.new
    data = compressible_pattern(60_000)
    buffer = Bytes.new(16)
    encoder.feed(data, Bytes.new(4096))
    flushed = encoder.flush(Bytes.new(16))
    assert flushed.needs_more_output?, "flush backpressured"
    assert encoder.pending_output_size > 0, "pending before abandon"
    result = encoder.abandon
    assert result.closed?, "abandon closed"
    assert_equal 0, result.output_written, "abandon emits nothing"
    assert_equal 0, encoder.pending_output_size, "pending discarded"
    assert_equal 0, encoder.pending_input_size, "input discarded"
    assert_raises(Zstd::Error) { encoder.feed("x".to_slice, buffer) }
    assert_raises(Zstd::Error) { encoder.finish(buffer) }
    again = encoder.abandon
    assert again.closed?, "abandon idempotent"
  end

  it "abandon after flush keeps only already emitted blocks" do
    encoder = Zstd::StreamingEncoder.new
    first = compressible_pattern(2000)
    buffer = Bytes.new(8192)
    encoder.feed(first, buffer)
    f = encoder.flush(buffer)
    assert f.operation_complete?, "flush drained"
    assert f.flush_complete?, "flush drained flush_complete"
    prefix = buffer[0, f.output_written].dup
    encoder.feed(compressible_pattern(2000), buffer)
    encoder.abandon
    assert_equal first, decode_open_prefix(prefix), "emitted prefix survives abandon"
  end

  it "abandon with zero delivered pending output leaves empty stream undecodable" do
    data = compressible_pattern(2000)
    [true, false].each do |use_finish|
      encoder = Zstd::StreamingEncoder.new(checksum: true)
      encoder.feed(data, Bytes.new(4096))
      result = use_finish ? encoder.finish(Bytes.empty) : encoder.flush(Bytes.empty)
      assert result.needs_more_output?, "empty cap leaves pending (#{use_finish ? "finish" : "flush"})"
      assert_equal 0, result.output_written, "empty cap delivers nothing"
      assert encoder.pending_output_size > 0, "pending output exists"
      abandoned = encoder.abandon
      assert abandoned.closed?, "abandon seals"
      assert_equal 0, abandoned.output_written, "abandon emits nothing"
      assert_equal 0, encoder.pending_output_size, "pending output discarded"
      assert_end_input_rejected(Bytes.empty)
    end
  end

  it "abandon after partially delivered finish leaves a truncated mid-block prefix" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(2000)
    encoder.feed(data, Bytes.new(4096))
    buffer = Bytes.new(10)
    result = encoder.finish(buffer)
    assert result.needs_more_output?, "finish backpressured at 10 bytes"
    assert_equal 10, result.output_written, "10 bytes delivered"
    assert encoder.pending_output_size > 0, "rest of final block/checksum pending"
    prefix = buffer[0, result.output_written].dup
    abandoned = encoder.abandon
    assert abandoned.closed?, "abandon seals"
    assert_end_input_rejected(prefix)
  end

  it "abandon after partially delivered flush leaves a truncated mid-block prefix" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(2000)
    encoder.feed(data, Bytes.new(4096))
    buffer = Bytes.new(10)
    result = encoder.flush(buffer)
    assert result.needs_more_output?, "flush backpressured at 10 bytes"
    assert_equal 10, result.output_written, "10 bytes delivered"
    assert encoder.pending_output_size > 0, "rest of flushed block pending"
    prefix = buffer[0, result.output_written].dup
    abandoned = encoder.abandon
    assert abandoned.closed?, "abandon seals"
    assert_end_input_rejected(prefix)
  end

  it "abandon can leave partial header or checksum bytes that end_input rejects" do
    data = compressible_pattern(500)

    header_encoder = Zstd::StreamingEncoder.new(checksum: true)
    header_encoder.feed(data, Bytes.new(4096))
    header_buffer = Bytes.new(3)
    header_result = header_encoder.finish(header_buffer)
    assert header_result.needs_more_output?, "header cut backpressured"
    assert_equal 3, header_result.output_written, "mid-header bytes delivered"
    header_prefix = header_buffer[0, header_result.output_written].dup
    header_encoder.abandon
    assert_end_input_rejected(header_prefix)

    checksum_encoder = Zstd::StreamingEncoder.new(checksum: true)
    checksum_encoder.feed(data, Bytes.new(4096))
    probe = checksum_encoder.finish(Bytes.empty)
    total = checksum_encoder.pending_output_size
    assert probe.needs_more_output?, "probe finish leaves frame pending"
    assert total > 4, "frame includes header, block, and checksum"
    checksum_buffer = Bytes.new(total - 2)
    checksum_result = checksum_encoder.finish(checksum_buffer)
    assert checksum_result.needs_more_output?, "cut inside checksum backpressured"
    assert_equal total - 2, checksum_result.output_written, "all but last two checksum bytes delivered"
    assert_equal 2, checksum_encoder.pending_output_size, "partial checksum pending"
    checksum_prefix = checksum_buffer[0, checksum_result.output_written].dup
    checksum_encoder.abandon
    assert_end_input_rejected(checksum_prefix)
  end

  it "abandon after complete delivery keeps drained close and finish decodable" do
    data = compressible_pattern(2000)

    close_encoder = Zstd::StreamingEncoder.new(checksum: true)
    collected = IO::Memory.new
    close_encoder.feed(data, Bytes.new(4096))
    closed = drain_close(close_encoder, collected, 4096)
    assert closed.closed?, "close fully drained"
    assert_equal 0, close_encoder.pending_output_size, "close leaves no pending output"
    close_prefix = collected.to_slice.dup
    abandoned_close = close_encoder.abandon
    assert abandoned_close.closed?, "abandon after close returns Closed"

    decoder = Zstd::StreamingDecoder.new
    out_buf = Bytes.new(8192)
    fed = decoder.feed(close_prefix, out_buf)
    assert fed.needs_input?, "drained close prefix consumed"
    assert_equal data, out_buf[0, fed.output_produced], "drained close prefix decodes"
    ended = decoder.end_input(out_buf)
    assert ended.open_ended?, "drained close prefix accepted as OpenEnded"

    finish_encoder = Zstd::StreamingEncoder.new(checksum: true)
    finish_encoder.feed(data, Bytes.new(4096))
    finish_buf = Bytes.new(8192)
    finished = finish_encoder.finish(finish_buf)
    assert finished.frame_complete?, "finish fully drained"
    assert_equal 0, finish_encoder.pending_output_size, "finish leaves no pending output"
    frame = finish_buf[0, finished.output_written].dup
    abandoned_finish = finish_encoder.abandon
    assert abandoned_finish.frame_complete?, "abandon after finish is a no-op"
    assert_equal 0, abandoned_finish.output_written, "no-op emits nothing"
    assert_equal data, Zstd.decompress(frame), "finished frame remains decodable"
  end

  it "close IO overload drains a non-final block to io" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(10_000)
    output = IO::Memory.new
    encoder.feed(data, output)
    result = encoder.close(output)
    assert result.closed?, "io close sealed"
    prefix = output.to_slice.dup
    refute prefix.empty?, "io close emitted"
    assert_equal data, decode_open_prefix(prefix), "io close prefix decodes"
    headers = prefix_block_headers(prefix)
    assert headers.none? { |header| header[0] }, "io close no final block"
  end

  it "open prefix decodes with streaming decoder but finish rejects it" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = random_bytes(4000, 99_u64)
    buffer = Bytes.new(16384)
    encoder.feed(data, buffer)
    f = encoder.flush(buffer)
    collected = IO::Memory.new
    collected.write(buffer[0, f.output_written]) if f.output_written > 0
    drain_close(encoder, collected, 16384)
    assert_open_frame_incomplete(collected.to_slice.dup, data)
  end

  it "open frame from full blocks decodes incrementally with streaming decoder" do
    data = compressible_pattern(300_000)
    encoder = Zstd::StreamingEncoder.new
    collected = IO::Memory.new
    buffer = Bytes.new(8192)
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + 8192, data.size)
      chunk = data[offset, end_pos - offset]
      while chunk.size > 0
        r = encoder.feed(chunk, buffer)
        collected.write(buffer[0, r.output_written]) if r.output_written > 0
        chunk = chunk[r.input_consumed, chunk.size - r.input_consumed] if r.input_consumed > 0
        flunk "no progress" if r.input_consumed == 0 && r.output_written == 0
      end
      offset = end_pos
    end
    drain_close(encoder, collected, 8192)
    prefix = collected.to_slice.dup
    assert_equal data, decode_open_prefix(prefix, 777, 333), "open multi-block decodes"
    headers = prefix_block_headers(prefix)
    assert headers.size >= 3, "full blocks plus close flush"
    assert headers.none? { |header| header[0] }, "no final block in open multi-block"
  end

  it "is reusable after close and after abandon via reset" do
    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(4096)
    encoder.feed("first".to_slice, buffer)
    encoder.close(buffer)
    encoder.reset
    refute encoder.closed?, "reset clears closed"
    refute encoder.finished?, "reset clears finished"
    assert_equal 0_u64, encoder.total_input_size, "reset clears totals"
    collected = IO::Memory.new
    encoder.feed("second".to_slice, buffer)
    fin = encoder.finish(buffer)
    collected.write(buffer[0, fin.output_written]) if fin.output_written > 0
    assert_equal "second".to_slice, Zstd.decompress(collected.to_slice.dup), "reuse after close roundtrip"

    encoder.reset
    encoder.feed("third".to_slice, buffer)
    encoder.abandon
    encoder.reset
    collected = IO::Memory.new
    encoder.feed("fourth".to_slice, buffer)
    fin2 = encoder.finish(buffer)
    collected.write(buffer[0, fin2.output_written]) if fin2.output_written > 0
    assert_equal "fourth".to_slice, Zstd.decompress(collected.to_slice.dup), "reuse after abandon roundtrip"
  end

  it "open frame has no checksum tail when checksum enabled" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(1000)
    buffer = Bytes.new(4096)
    encoder.feed(data, buffer)
    collected = IO::Memory.new
    drain_close(encoder, collected, 4096)
    prefix = collected.to_slice.dup
    # No bytes past the last block payload: appending nothing, the
    # streaming decoder is still waiting for a final block, proving
    # no checksum was written.
    decoder = Zstd::StreamingDecoder.new
    out_buf = Bytes.new(4096)
    result = decoder.feed(prefix, out_buf)
    assert result.needs_input?, "decoder waits for more (no checksum/final)"
    assert_equal data.size, result.output_produced + decoder.pending_output_size + 0, "produced accounted"
  end

  it "finish still produces a complete frame readable by the zstd CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    data = compressible_pattern(20_000)
    buffer = Bytes.new(4096)
    collected = IO::Memory.new
    encoder.feed(data, buffer)
    f = encoder.flush(buffer)
    collected.write(buffer[0, f.output_written]) if f.output_written > 0
    fin = encoder.finish(buffer)
    collected.write(buffer[0, fin.output_written]) if fin.output_written > 0
    assert fin.frame_complete?, "finish complete"
    assert_equal data, zstd_cli_decompress(collected.to_slice.dup), "CLI reads finished frame"
  end
end

describe "zstd streaming encoder finalization latch" do
  it "pins the issue 40 post-finalization feed reproduction" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    buffer = Bytes.new(4096)
    first = encoder.feed("hello".to_slice, buffer)
    assert_equal 5, first.input_consumed, "initial feed consumed hello"
    assert_equal 5, encoder.pending_input_size, "partial block buffered before finish"

    cap_buffer = Bytes.new(1)
    pending = encoder.finish(cap_buffer)
    assert pending.needs_more_output?, "cap 1 finish leaves output pending"
    assert_equal 1, pending.output_written, "cap 1 finish wrote one byte"
    assert_equal 0, pending.resume_input_offset, "finish cursor zero"
    assert_equal 0, pending.input_consumed, "finish consumes no input"
    assert_equal 0, encoder.pending_input_size, "final block consumed pending input"
    assert_equal 5_u64, encoder.total_input_size, "total input is hello"
    assert encoder.pending_output_size > 0, "finish output still pending"
    wire = IO::Memory.new
    wire.write(cap_buffer[0, pending.output_written])

    attempted = Bytes.new(128) { 0x5A_u8 }
    assert_raises(Zstd::Error) { encoder.feed("XYZ".to_slice, attempted) }
    attempted.each do |byte|
      assert_equal 0x5A_u8, byte, "rejected feed left output untouched"
    end
    assert_equal 5_u64, encoder.total_input_size, "rejected feed did not count input"
    assert_equal 0, encoder.pending_input_size, "rejected feed did not buffer input"
    assert encoder.pending_output_size > 0, "rejected feed did not emit/drain output"

    completed = encoder.finish(buffer)
    assert completed.frame_complete?, "drained finish completes frame"
    assert_equal 0, completed.input_consumed, "final finish consumes no input"
    assert_equal 0, completed.resume_input_offset, "final finish cursor zero"
    assert_equal 0, encoder.pending_input_size, "no pending input after finish"
    assert_equal 5_u64, encoder.total_input_size, "total input remains hello only"
    wire.write(buffer[0, completed.output_written]) if completed.output_written > 0
    assert_equal "hello".to_slice, Zstd.decompress(wire.to_slice.dup),
      "frame decodes only the original hello, not rejected XYZ"
  end

  it "cap-1 matrix rejects feed flush and compress_to_io after finalization starts" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    encoder.feed("hello".to_slice, Bytes.new(4096))
    cap_buffer = Bytes.new(1)
    first = encoder.finish(cap_buffer)
    assert first.needs_more_output?, "finalization starts backpressured at cap 1"
    assert_equal 1, first.output_written, "first final byte delivered"
    assert_equal 0, first.input_consumed, "finish consumed no input"
    assert_equal 0, first.resume_input_offset, "finish cursor zero"

    wire = IO::Memory.new
    wire.write(cap_buffer[0, first.output_written])

    loop do
      assert encoder.pending_output_size > 0, "finalization still has pending output"
      before_total = encoder.total_input_size
      before_input = encoder.pending_input_size
      before_output = encoder.pending_output_size

      slice_out = Bytes.new(64) { 0xA5_u8 }
      assert_raises(Zstd::Error) { encoder.feed("XYZ".to_slice, slice_out) }
      assert_raises(Zstd::Error) { encoder.feed_into("XYZ".to_slice, slice_out, 16) }
      assert_raises(Zstd::Error) { encoder.feed("XYZ", slice_out) }
      slice_out.each do |byte|
        assert_equal 0xA5_u8, byte, "rejected slice feed left output untouched"
      end

      feed_io = IO::Memory.new
      assert_raises(Zstd::Error) { encoder.feed("XYZ".to_slice, feed_io) }
      assert_equal 0, feed_io.size, "rejected IO feed wrote nothing"

      assert_raises(Zstd::Error) { encoder.flush(slice_out) }
      assert_raises(Zstd::Error) { encoder.flush_into(slice_out, 16) }
      slice_out.each do |byte|
        assert_equal 0xA5_u8, byte, "rejected slice flush left output untouched"
      end
      flush_io = IO::Memory.new
      assert_raises(Zstd::Error) { encoder.flush(flush_io) }
      assert_equal 0, flush_io.size, "rejected IO flush wrote nothing"

      input_io = IO::Memory.new("XYZ")
      output_io = IO::Memory.new
      assert_raises(Zstd::Error) { encoder.compress_to_io(input_io, output_io) }
      assert_equal 0, input_io.pos, "rejected compress_to_io did not read input"
      assert_equal 0, output_io.size, "rejected compress_to_io wrote nothing"

      assert_equal before_total, encoder.total_input_size, "rejections did not consume input"
      assert_equal before_input, encoder.pending_input_size, "rejections did not buffer input"
      assert_equal before_output, encoder.pending_output_size, "rejections did not change output"

      step_buffer = Bytes.new(1)
      step = encoder.finish(step_buffer)
      assert_equal 0, step.input_consumed, "cap-1 finish consumes no input"
      assert_equal 0, step.resume_input_offset, "cap-1 finish cursor zero"
      assert step.output_written <= 1, "cap-1 finish respects cap"
      assert_equal before_input, encoder.pending_input_size, "cap-1 finish keeps pending input empty"
      wire.write(step_buffer[0, step.output_written]) if step.output_written > 0
      break if step.frame_complete?
      assert step.needs_more_output?, "cap-1 finish backpressures until final byte"
      flunk "cap-1 finish stalled" if step.output_written == 0
    end

    assert_equal "hello".to_slice, Zstd.decompress(wire.to_slice.dup),
      "cap-1 drained frame decodes hello"
    assert_equal 5_u64, encoder.total_input_size, "total input unchanged through drain"
    assert_equal 0, encoder.pending_input_size, "pending input empty after finalization"
  end

  it "cap-1 close and finish IO after finalization drain to FrameComplete" do
    close_encoder = Zstd::StreamingEncoder.new(checksum: true)
    close_encoder.feed("hello".to_slice, Bytes.new(4096))
    first_buffer = Bytes.new(1)
    first = close_encoder.finish(first_buffer)
    assert first.needs_more_output?, "finalization starts backpressured"

    close_wire = IO::Memory.new
    close_wire.write(first_buffer[0, first.output_written])
    loop do
      step_buffer = Bytes.new(1)
      step = close_encoder.close(step_buffer)
      assert_equal 0, step.input_consumed, "close draining finish consumes no input"
      assert_equal 0, step.resume_input_offset, "close cursor zero"
      assert step.output_written <= 1, "close cap 1 respected"
      assert_equal 0, close_encoder.pending_input_size, "close leaves pending input empty"
      refute step.closed?, "close never open-seals an already-finalized frame"
      assert_equal 5_u64, close_encoder.total_input_size, "close does not change input accounting"
      close_wire.write(step_buffer[0, step.output_written]) if step.output_written > 0
      break if step.frame_complete?
      assert step.needs_more_output?, "close draining finish backpressures until complete"
      flunk "cap-1 close stalled" if step.output_written == 0
    end
    assert close_encoder.finished?, "drained close marks finished"
    refute close_encoder.closed?, "drained close did not seal open"
    assert_equal "hello".to_slice, Zstd.decompress(close_wire.to_slice.dup),
      "close-drained finish decodes hello"

    direct_encoder = Zstd::StreamingEncoder.new(checksum: true)
    direct_encoder.feed("hello".to_slice, Bytes.new(4096))
    direct_first_buffer = Bytes.new(1)
    direct_first = direct_encoder.finish(direct_first_buffer)
    assert direct_first.needs_more_output?, "direct finalization pending"
    direct_wire = IO::Memory.new
    direct_wire.write(direct_first_buffer[0, direct_first.output_written])
    direct_buffer = Bytes.new(4096)
    direct = direct_encoder.close(direct_buffer)
    assert direct.frame_complete?, "large close drains finish to FrameComplete"
    refute direct.closed?, "large close does not report Closed"
    assert_equal 0, direct.input_consumed, "large close consumes no input"
    assert_equal 0, direct.resume_input_offset, "large close cursor zero"
    assert_equal 0, direct_encoder.pending_input_size, "large close pending input empty"
    direct_wire.write(direct_buffer[0, direct.output_written]) if direct.output_written > 0
    assert_equal "hello".to_slice, Zstd.decompress(direct_wire.to_slice.dup),
      "large close drains complete hello frame"
    assert direct_encoder.finished?, "large close finished"
    refute direct_encoder.closed?, "large close remains open-seal false"

    io_encoder = Zstd::StreamingEncoder.new(checksum: true)
    feed_out = IO::Memory.new
    fed = io_encoder.feed("hello".to_slice, feed_out)
    assert_equal 5, fed.input_consumed, "IO feed consumed hello"
    io_first_buffer = Bytes.new(1)
    io_first = io_encoder.finish(io_first_buffer)
    assert io_first.needs_more_output?, "IO-finalization starts backpressured"
    io_wire = IO::Memory.new
    io_wire.write(io_first_buffer[0, io_first.output_written])
    io_done = io_encoder.finish(io_wire)
    assert io_done.frame_complete?, "finish IO drains to FrameComplete"
    assert_equal 0, io_done.input_consumed, "finish IO consumes no input"
    assert_equal 0, io_done.resume_input_offset, "finish IO cursor zero"
    assert_equal 0, io_encoder.pending_input_size, "finish IO pending input empty"
    assert_equal "hello".to_slice, Zstd.decompress(io_wire.to_slice.dup),
      "finish IO drains complete hello frame"

    io_close_encoder = Zstd::StreamingEncoder.new(checksum: true)
    io_close_encoder.feed("hello".to_slice, Bytes.new(4096))
    io_close_first_buffer = Bytes.new(1)
    io_close_first = io_close_encoder.finish(io_close_first_buffer)
    assert io_close_first.needs_more_output?, "IO close finalization pending"
    io_close_wire = IO::Memory.new
    io_close_wire.write(io_close_first_buffer[0, io_close_first.output_written])
    io_closed = io_close_encoder.close(io_close_wire)
    assert io_closed.frame_complete?, "close IO drains finish to FrameComplete"
    refute io_closed.closed?, "close IO does not report Closed"
    assert_equal 0, io_closed.input_consumed, "close IO consumes no input"
    assert_equal 0, io_closed.resume_input_offset, "close IO cursor zero"
    assert_equal 0, io_close_encoder.pending_input_size, "close IO pending input empty"
    assert io_close_encoder.finished?, "close IO finished"
    refute io_close_encoder.closed?, "close IO not sealed open"
    assert_equal "hello".to_slice, Zstd.decompress(io_close_wire.to_slice.dup),
      "close IO drains complete hello frame"
  end

  it "abandon after finalization starts still cancels as Closed" do
    [false, true].each do |feed_via_io|
      encoder = Zstd::StreamingEncoder.new(checksum: true)
      if feed_via_io
        output_io = IO::Memory.new
        enc_feed = encoder.feed("hello".to_slice, output_io)
        assert_equal 5, enc_feed.input_consumed, "IO feed consumed hello"
      else
        enc_feed = encoder.feed("hello".to_slice, Bytes.new(4096))
        assert_equal 5, enc_feed.input_consumed, "slice feed consumed hello"
      end
      cap_buffer = Bytes.new(1)
      first = encoder.finish(cap_buffer)
      assert first.needs_more_output?, "finalization pending before abandon"
      assert_equal 1, first.output_written, "one final byte delivered"
      prefix = cap_buffer[0, first.output_written].dup
      assert encoder.pending_output_size > 0, "final output pending before abandon"

      abandoned = encoder.abandon
      assert_equal Zstd::StreamingEncoder::Status::Closed, abandoned.status, "abandon status Closed"
      assert abandoned.closed?, "abandon reports closed"
      refute abandoned.frame_complete?, "abandon is not FrameComplete"
      assert_equal 0, abandoned.output_written, "abandon emits nothing"
      assert_equal 0, abandoned.input_consumed, "abandon consumes nothing"
      assert_equal 0, abandoned.resume_input_offset, "abandon cursor zero"
      assert_equal 0, encoder.pending_output_size, "abandon discards pending final output"
      assert_equal 0, encoder.pending_input_size, "abandon discards pending input"
      assert encoder.closed?, "encoder closed after abandon"
      assert encoder.finished?, "encoder finished after abandon"
      assert_equal 0_u64, encoder.total_input_size, "abandon clears consumed total"
      assert_end_input_rejected(prefix)
      assert_raises(Zstd::Error) { encoder.finish(Bytes.new(64)) }
      assert_raises(Zstd::Error) { encoder.feed("x".to_slice, Bytes.new(64)) }
      assert_raises(Zstd::Error) { encoder.flush(Bytes.new(64)) }
      closed_again = encoder.close(Bytes.new(64))
      assert closed_again.closed?, "close after abandon is idempotent Closed"
    end
  end
end

describe "zstd streaming encoder output cap and resume cursor" do
  it "16383 byte cap over large incompressible input matches unlimited output" do
    data = random_bytes(200_000, 42_u64)
    unlimited = capped_streaming_compress(data, 1 << 20)
    capped = capped_streaming_compress(data, 16_383)
    assert_equal unlimited, capped, "16383 cap identical to unlimited"
    assert_equal data, Zstd.decompress(capped), "16383 cap decodes"
  end

  it "multiple cap sizes including 1 and 16383 produce identical bytes" do
    data = random_bytes(150_000, 777_u64) + compressible_pattern(50_000)
    expected = capped_streaming_compress(data, 1 << 20)
    [1, 2, 7, 64, 4096, 16_383, 16_384].each do |cap|
      frame_bytes = capped_streaming_compress(data, cap)
      assert_equal expected, frame_bytes, "cap #{cap} identical bytes"
      assert_equal data, Zstd.decompress(frame_bytes), "cap #{cap} decodes"
    end
  end

  it "prefix property holds and no byte is duplicated or dropped across caps" do
    data = random_bytes(80_000, 99_u64)
    expected = capped_streaming_compress(data, 1 << 20)
    [1, 3, 16_383].each do |cap|
      frame_bytes = capped_streaming_compress(data, cap)
      assert_equal expected.size, frame_bytes.size, "prefix length cap #{cap}"
      assert_equal expected, frame_bytes, "prefix equals unlimited cap #{cap}"
      assert_equal expected[0, 1000], frame_bytes[0, 1000], "first bytes prefix cap #{cap}"
    end
  end

  it "resume cursor re-offers unconsumed tail and consumes nothing while pending" do
    encoder = Zstd::StreamingEncoder.new
    data = random_bytes(200_000, 5_u64)
    buffer = Bytes.new(16_383)
    first = encoder.feed(data, buffer)
    assert first.needs_more_output?, "first call backpressured"
    assert first.input_consumed > 0, "first call consumed a block"
    assert_equal first.input_consumed, first.resume_input_offset, "cursor after first call"
    assert_equal 16_383, first.output_written, "cap filled exactly"
    tail = data[first.resume_input_offset, data.size - first.resume_input_offset]
    second_buffer = Bytes.new(10)
    second = encoder.feed(tail, second_buffer)
    assert_equal 0, second.input_consumed, "nothing consumed while pending"
    assert_equal 0, second.resume_input_offset, "cursor at 0 relative to re-offered tail"
    assert_equal 10, second.output_written, "drained into small cap"
    assert second.needs_more_output?, "still pending"
    assert_equal tail, data[first.input_consumed, data.size - first.input_consumed], "tail is unconsumed suffix"
  end

  it "zero cap and one byte cap make progress only via draining" do
    encoder = Zstd::StreamingEncoder.new
    data = compressible_pattern(5000)
    zero = encoder.feed(data, Bytes.empty)
    assert_equal data.size, zero.input_consumed, "zero cap buffers input"
    assert_equal 0, zero.output_written, "zero cap writes nothing"
    assert zero.needs_more_input?, "zero cap not backpressured before a block emits"
    flushed = encoder.flush(Bytes.empty)
    assert flushed.needs_more_output?, "flush pending at zero cap"
    assert_equal 0, flushed.output_written, "flush zero cap writes nothing"
    assert_equal 0, flushed.resume_input_offset, "flush cursor zero"
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(1)
      result = encoder.flush(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break unless result.needs_more_output?
      flunk "one byte flush stalled" if result.output_written == 0
    end
    assert_equal data, decode_flushed_prefix(collected.to_slice.dup, data, checksum: true), "one byte flush prefix decodes"
  end

  it "explicit max_output caps writes and leaves remainder untouched" do
    data = random_bytes(200_000, 31_u64)
    expected = capped_streaming_compress(data, 1 << 20)
    encoder = Zstd::StreamingEncoder.new
    collected = IO::Memory.new
    offset = 0
    sentinel = 0xA5_u8
    while offset < data.size
      buffer = Bytes.new(4096) { sentinel }
      result = encoder.feed_into(data[offset, data.size - offset], buffer, 100)
      assert result.output_written <= 100, "explicit cap respected"
      buffer[result.output_written, buffer.size - result.output_written].each do |byte|
        assert_equal sentinel, byte, "bytes past cap untouched"
      end
      assert_equal result.input_consumed, result.resume_input_offset, "explicit cap cursor"
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "explicit cap stalled" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      buffer = Bytes.new(4096) { sentinel }
      result = encoder.finish_into(buffer, 37)
      assert result.output_written <= 37, "finish explicit cap respected"
      buffer[result.output_written, buffer.size - result.output_written].each do |byte|
        assert_equal sentinel, byte, "finish bytes past cap untouched"
      end
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "explicit finish stalled" if result.output_written == 0
    end
    assert_equal expected, collected.to_slice.dup, "explicit caps identical to unlimited"
    assert_equal data, Zstd.decompress(collected.to_slice.dup), "explicit caps decode"
  end

  it "flush finish and close capped overloads drain exactly under tiny caps" do
    data = compressible_pattern(30_000)
    [1, 5, 16_383].each do |cap|
      encoder = Zstd::StreamingEncoder.new
      collected = IO::Memory.new
      buffer = Bytes.new(8192)
      encoder.feed(data, buffer)
      loop do
        obuf = Bytes.new(cap + 16)
        result = encoder.flush_into(obuf, cap)
        assert result.output_written <= cap, "flush cap #{cap} respected"
        assert_equal 0, result.resume_input_offset, "flush cursor zero cap #{cap}"
        collected.write(obuf[0, result.output_written]) if result.output_written > 0
        break unless result.needs_more_output?
        flunk "flush_into stalled" if result.output_written == 0
      end
      assert_equal data, decode_flushed_prefix(collected.to_slice.dup, data, checksum: true), "flush cap #{cap} prefix"
      loop do
        obuf = Bytes.new(cap + 16)
        result = encoder.finish_into(obuf, cap)
        collected.write(obuf[0, result.output_written]) if result.output_written > 0
        break if result.frame_complete?
        flunk "finish_into stalled" if result.output_written == 0
      end
      assert_equal data, Zstd.decompress(collected.to_slice.dup), "finish cap #{cap} decodes"

      closer = Zstd::StreamingEncoder.new
      closer.feed(data, buffer)
      open_collected = IO::Memory.new
      loop do
        obuf = Bytes.new(cap + 16)
        result = closer.close_into(obuf, cap)
        assert result.output_written <= cap, "close cap #{cap} respected"
        open_collected.write(obuf[0, result.output_written]) if result.output_written > 0
        break if result.closed?
        flunk "close_into stalled" if result.output_written == 0
      end
      assert_equal data, decode_open_prefix(open_collected.to_slice.dup), "close cap #{cap} open prefix"
    end
  end

  it "rejects out of range explicit caps without consuming or writing" do
    encoder = Zstd::StreamingEncoder.new
    data = "hello hello".to_slice
    buffer = Bytes.new(16) { 0xFF_u8 }
    assert_raises(ArgumentError) { encoder.feed_into(data, buffer, -1) }
    assert_raises(ArgumentError) { encoder.feed_into(data, buffer, 17) }
    assert_raises(ArgumentError) { encoder.flush_into(buffer, 17) }
    assert_raises(ArgumentError) { encoder.finish_into(buffer, -2) }
    assert_raises(ArgumentError) { encoder.close_into(buffer, 100) }
    assert_equal 0_u64, encoder.total_input_size, "nothing consumed on bad cap"
    assert_equal 0_u64, encoder.total_output_size, "nothing written on bad cap"
    buffer.each do |byte|
      assert_equal 0xFF_u8, byte, "buffer untouched on bad cap"
    end
    ok = encoder.feed_into(data, buffer, 16)
    assert_equal data.size, ok.input_consumed, "valid cap still works"
  end

  it "distinguishes consumed full and needs another call via status and counts" do
    encoder = Zstd::StreamingEncoder.new
    data = random_bytes(200_000, 2024_u64)
    buffer = Bytes.new(16_383)
    result = encoder.feed(data, buffer)
    assert result.input_consumed > 0, "some input consumed"
    assert result.input_consumed < data.size, "not all input consumed"
    assert_equal 16_383, result.output_written, "output filled to cap"
    assert result.needs_more_output?, "output full needs another call"
    refute result.needs_more_input?, "not needs-input while pending"
    refute result.operation_complete?, "operation not complete while pending"
    assert encoder.pending_output_size > 0, "pending output reported"
    tail_result = encoder.feed(data[result.resume_input_offset, data.size - result.resume_input_offset], Bytes.new(16_383))
    assert_equal 0, tail_result.input_consumed, "tail not consumed until drained"
    assert(tail_result.needs_more_output? || tail_result.output_written > 0, "draining on resume")
  end

  it "capped output decodes with the zstd CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    data = random_bytes(50_000, 8_u64)
    frame_bytes = capped_streaming_compress(data, 16_383)
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI decodes 16383 capped frame"
    one_byte = capped_streaming_compress(data[0, 5000], 1)
    assert_equal data[0, 5000], zstd_cli_decompress(one_byte), "CLI decodes 1 byte capped frame"
  end
end

describe "zstd streaming encoder lz77 history across boundaries" do
  # Deterministic incompressible pattern of `size` bytes from `seed`
  # (the shared helper is `random_bytes`, already seed-deterministic).
  # Joining parts keeps repeated-pattern fixtures explicit.
  it "finds a match for a pattern separated by a feed boundary" do
    pattern = random_bytes(4096, 444_u64)
    filler = random_bytes(4096, 555_u64)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(filler)
    joined.write(pattern)
    data = joined.to_slice.dup

    # Small feed chunks, and a flush right before the repeat: the
    # repeat lands in a later block whose only way to compress is
    # history retained across the feed/flush boundary.
    frame_bytes = streaming_compress(data, input_chunk: 1024, flush_at: [8192])
    assert_equal data, Zstd.decompress(frame_bytes), "feed-boundary roundtrip"
    assert_equal data, streaming_decode_complete(frame_bytes, 1024, 1024), "feed-boundary streaming roundtrip"

    # Baseline: identical layout with an unrelated second pattern has
    # nothing to match, so it must be at least ~3 KiB larger. 4096
    # bytes of incompressible repeats compress to a handful of
    # sequences when the finder reaches back across the boundary.
    baseline_io = IO::Memory.new
    baseline_io.write(pattern)
    baseline_io.write(filler)
    baseline_io.write(random_bytes(4096, 666_u64))
    baseline = streaming_compress(baseline_io.to_slice.dup, input_chunk: 1024, flush_at: [8192])
    assert baseline.size - frame_bytes.size >= 3072,
      "repeat across feed/flush boundary is matched (compressed=#{frame_bytes.size} baseline=#{baseline.size})"
  end

  it "finds a match for a pattern separated by a 128 KiB block boundary" do
    pattern = random_bytes(16_384, 111_u64)
    filler = random_bytes(120_000, 222_u64)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(filler)
    joined.write(pattern)
    data = joined.to_slice.dup

    # 16 KiB pattern + 120 KiB filler puts the repeat start past the
    # first 128 KiB block; the second block (and the final partial
    # block) can only exploit it via retained history. The match
    # distance (~136 KiB) is well inside the default 8 MiB window.
    frame_bytes = streaming_compress(data, input_chunk: 4096)
    assert_equal data, Zstd.decompress(frame_bytes), "block-boundary roundtrip"
    assert block_headers(frame_bytes).size >= 2, "multiple blocks emitted"

    baseline_io = IO::Memory.new
    baseline_io.write(pattern)
    baseline_io.write(filler)
    baseline_io.write(random_bytes(16_384, 333_u64))
    baseline = streaming_compress(baseline_io.to_slice.dup, input_chunk: 4096)
    assert baseline.size - frame_bytes.size >= 12_288,
      "repeat across block boundary is matched (compressed=#{frame_bytes.size} baseline=#{baseline.size})"
  end

  it "does not match a pattern separated by more than one window" do
    pattern = random_bytes(8192, 777_u64)
    filler = random_bytes(100_000, 888_u64)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(filler)
    joined.write(pattern)
    data = joined.to_slice.dup

    # Declared window is 64 KiB; the repeat starts 108 KiB after the
    # original, so no offset reaching it is legal. The frame must
    # still roundtrip (the decoder would reject an over-window
    # offset) and gain nothing from the repeat.
    frame_bytes = streaming_compress(data, input_chunk: 4096, window_size: 65_536_u64)
    assert_equal 65_536_u64, Zstd.frame_info(frame_bytes).window_size, "declared 64 KiB window"
    assert_equal data, Zstd.decompress(frame_bytes), "over-window roundtrip"
    assert_equal data, streaming_decode_complete(frame_bytes, 4096, 1024), "over-window streaming roundtrip"

    baseline_io = IO::Memory.new
    baseline_io.write(pattern)
    baseline_io.write(filler)
    baseline_io.write(random_bytes(8192, 999_u64))
    baseline = streaming_compress(baseline_io.to_slice.dup, input_chunk: 4096, window_size: 65_536_u64)
    assert baseline.size - frame_bytes.size < 1024,
      "repeat beyond window is not matched (compressed=#{frame_bytes.size} baseline=#{baseline.size})"
  end

  it "matches a pattern at exactly one window distance" do
    pattern = random_bytes(8192, 777_u64)
    filler = random_bytes(57_344, 1212_u64)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(filler)
    joined.write(pattern)
    data = joined.to_slice.dup

    # Repeat starts exactly window_size (64 KiB) after the original
    # pattern start: offset == window is legal and must be found.
    frame_bytes = streaming_compress(data, input_chunk: 4096, window_size: 65_536_u64)
    assert_equal data, Zstd.decompress(frame_bytes), "exact-window roundtrip"

    baseline_io = IO::Memory.new
    baseline_io.write(pattern)
    baseline_io.write(filler)
    baseline_io.write(random_bytes(8192, 1313_u64))
    baseline = streaming_compress(baseline_io.to_slice.dup, input_chunk: 4096, window_size: 65_536_u64)
    assert baseline.size - frame_bytes.size >= 4096,
      "repeat at exactly window distance is matched (compressed=#{frame_bytes.size} baseline=#{baseline.size})"
  end

  it "retains long-distance repeats within the window as a ratio regression" do
    pattern = random_bytes(16_384, 2025_u64)
    filler = random_bytes(60_000, 2026_u64)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(filler)
    joined.write(pattern)
    data = joined.to_slice.dup
    assert_equal 16_384 + 60_000 + 16_384, data.size, "regression fixture size"

    # ~200 KiB-scale fixture (92 KiB data): storing both copies of
    # the incompressible 16 KiB pattern costs ~32 KiB; retaining the
    # first copy in history makes the second copy nearly free.
    frame_bytes = streaming_compress(data, input_chunk: 8192)
    assert_equal data, Zstd.decompress(frame_bytes), "ratio regression roundtrip"
    assert frame_bytes.size < data.size - 12_288,
      "second pattern copy matched from history (compressed=#{frame_bytes.size} data=#{data.size})"

    baseline_io = IO::Memory.new
    baseline_io.write(pattern)
    baseline_io.write(filler)
    baseline_io.write(random_bytes(16_384, 2027_u64))
    baseline = streaming_compress(baseline_io.to_slice.dup, input_chunk: 8192)
    assert baseline.size - frame_bytes.size >= 12_288,
      "history saves at least 12 KiB vs unrelated repeat (compressed=#{frame_bytes.size} baseline=#{baseline.size})"
  end

  it "keeps retained history bounded by the declared window" do
    encoder = Zstd::StreamingEncoder.new(window_size: 65_536_u64)
    assert_equal 0, encoder.history_size, "no history at frame start"
    data = random_bytes(300_000, 3030_u64)
    buffer = Bytes.new(8192)
    offset = 0
    while offset < data.size
      result = encoder.feed(data[offset, Math.min(4096, data.size - offset)], buffer)
      offset += result.input_consumed
      assert encoder.history_size <= 65_536, "retained history <= window at offset #{offset}"
      break if result.input_consumed == 0 && result.output_written == 0
    end
    assert_equal 65_536, encoder.history_size, "history saturates at exactly the window"
    fin = encoder.finish(buffer)
    assert fin.frame_complete? || fin.needs_more_output?, "finish started"
  end

  it "clears history on reset so the next frame matches a fresh encoder" do
    data = compressible_pattern(20_000)
    fresh = streaming_compress(data, input_chunk: 4096)

    encoder = Zstd::StreamingEncoder.new
    buffer = Bytes.new(8192)
    collected = IO::Memory.new
    encoder.feed(data, buffer)
    encoder.flush(buffer)
    encoder.reset
    assert_equal 0, encoder.history_size, "history cleared by reset"
    assert_equal({1, 4, 8}, encoder.repeat_offsets, "repeat offsets cleared by reset")

    # Recompress the same data on the reset encoder: if history from
    # the abandoned frame leaked, matches could reference bytes the
    # new frame's decoder never saw (corruption), and the bytes
    # would differ from a fresh encoder.
    offset = 0
    while offset < data.size
      result = encoder.feed(data[offset, data.size - offset], buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "no progress after reset" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "finish stalled after reset" if result.output_written == 0
    end
    assert_equal fresh, collected.to_slice.dup, "post-reset frame identical to fresh encoder"
    assert_equal data, Zstd.decompress(collected.to_slice.dup), "post-reset roundtrip"
  end

  it "clears history on abandon and close before reset" do
    data = random_bytes(5000, 4040_u64)
    buffer = Bytes.new(8192)

    abandoned = Zstd::StreamingEncoder.new(window_size: 65_536_u64, checksum: false)
    abandoned.feed(data, buffer)
    abandoned.flush(buffer)
    assert abandoned.history_size > 0, "history retained mid-frame"
    abandoned.abandon
    assert_equal 0, abandoned.history_size, "abandon clears history"
    abandoned.reset
    assert_equal 0, abandoned.history_size, "history still empty after reset following abandon"

    closed = Zstd::StreamingEncoder.new(window_size: 65_536_u64, checksum: false)
    closed.feed(data, buffer)
    result = closed.close(buffer)
    loop do
      break if result.closed?
      result = closed.close(buffer)
      flunk "close stalled" if result.output_written == 0
    end
    assert_equal 0, closed.history_size, "close clears history"
    closed.reset
    assert_equal 0, closed.history_size, "history still empty after reset following close"
  end

  it "rolls over small windows across long streams with bounded history" do
    io = IO::Memory.new
    io.write(compressible_pattern(4096))
    io.write(random_bytes(4096, 6161_u64))
    io.write(compressible_pattern(4096))
    io.write(random_bytes(4096, 6162_u64))
    io.write(compressible_pattern(4096))
    io.write(random_bytes(4096, 6163_u64))
    io.write(compressible_pattern(4096))
    payload = io.to_slice.dup

    [1024_u64, 4096_u64].each do |window|
      frame = streaming_compress(payload, input_chunk: 333, window_size: window)
      assert_equal window, Zstd.frame_info(frame).window_size, "rollover window header #{window}"
      assert_equal payload, Zstd.decompress(frame), "rollover one-shot window #{window}"
      assert_equal payload, streaming_decode_complete(frame, 257, 333),
        "rollover streaming window #{window}"
    end

    encoder = Zstd::StreamingEncoder.new(window_size: 1024_u64)
    buffer = Bytes.new(4096)
    offset = 0
    while offset < payload.size
      result = encoder.feed(payload[offset, Math.min(333, payload.size - offset)], buffer)
      offset += result.input_consumed
      assert encoder.history_size <= 1024, "history bounded during rollover at #{offset}"
    end
    loop do
      result = encoder.finish(buffer)
      break if result.frame_complete?
    end
    assert encoder.history_size <= 1024, "history bounded after rollover finish"
  end

  it "matches an incompressible pattern across a large block boundary" do
    pattern = random_bytes(65_536, 5151_u64)
    filler = random_bytes(65_536, 5152_u64)
    joined = IO::Memory.new
    joined.write(pattern)
    joined.write(filler)
    joined.write(pattern)
    data = joined.to_slice.dup

    frame_bytes = streaming_compress(data, input_chunk: 16_384)
    assert_equal data, Zstd.decompress(frame_bytes), "large incompressible boundary roundtrip"
    assert block_headers(frame_bytes).size >= 2, "multiple blocks emitted"

    baseline_io = IO::Memory.new
    baseline_io.write(pattern)
    baseline_io.write(filler)
    baseline_io.write(random_bytes(65_536, 5153_u64))
    baseline = streaming_compress(baseline_io.to_slice.dup, input_chunk: 16_384)
    assert baseline.size - frame_bytes.size >= 49_152,
      "incompressible repeat matched across block boundary (compressed=#{frame_bytes.size} baseline=#{baseline.size})"
  end

  it "emits incompressible blocks as raw without per-block blowup" do
    data = random_bytes(400_000, 6060_u64)
    frame_bytes = streaming_compress(data, input_chunk: 16_384)
    assert_equal data, Zstd.decompress(frame_bytes), "incompressible gate roundtrip"
    headers = block_headers(frame_bytes)
    assert headers.size >= 3, "multiple blocks emitted"
    assert headers.all? { |header| header[1] == 0_u8 || header[1] == 1_u8 },
      "incompressible blocks are raw/rle only: #{headers.inspect}"
    assert frame_bytes.size <= data.size + 64, "raw fallback overhead bounded"
    assert_equal data, streaming_decode_complete(frame_bytes, 4096, 4096),
      "incompressible gate streaming decode"
  end
end

describe "zstd streaming encoder repeat offsets" do
  it "emits repeat codes 1 2 and 3 for initial repeat matches" do
    # ll > 0 matches at the initial repeat slots {1, 4, 8}:
    # offset 8 -> code 3, offset 4 -> code 2, offset 1 -> code 1.
    {
      ("abcdefgh" * 50 + "abcdefgh").to_slice.dup => [{8, 3, 8}],
      ("abcd" * 20_000).to_slice.dup              => [{4, 2, 4}],
    }.each do |data, expected|
      frame_bytes = streaming_compress(data, input_chunk: 4096)
      assert_equal data, Zstd.decompress(frame_bytes), "initial repeat roundtrip"
      assert_equal expected, zstd_repeat_offset_sequences(frame_bytes),
        "initial repeat code emitted"
    end

    io = IO::Memory.new
    io.write(("x" * 300).to_slice)
    io.write_byte('y'.ord.to_u8)
    io.write(("x" * 300).to_slice)
    frame_bytes = streaming_compress(io.to_slice.dup, input_chunk: 4096)
    assert_equal io.to_slice.dup, Zstd.decompress(frame_bytes), "offset one roundtrip"
    assert_equal [{1, 1, 1}, {1, 22, 19}, {0, 1, 1}],
      zstd_repeat_offset_sequences(frame_bytes), "offset one uses repeat code 1"
  end

  it "emits repeat codes for zero literals repeated offsets" do
    data = (("abcdefgh" * 500) + ("xyz12345" * 500) +
            ("abcdefgh" * 500) + ("xyz12345" * 500)).to_slice.dup
    frame_bytes = streaming_compress(data, input_chunk: 4096)
    assert_equal data, Zstd.decompress(frame_bytes), "ll0 roundtrip"
    sequences = zstd_repeat_offset_sequences(frame_bytes)
    assert_equal([{8, 3, 8}, {8, 1, 8}, {0, 4067, 4064}, {0, 1, 8}, {0, 1, 4064}, {0, 1, 8}],
      sequences, "ll0 matches reuse repeat offsets")
    ll_zero = sequences.select { |seq| seq[0] == 0 }
    assert_equal [4064, 8, 4064, 8], ll_zero.map { |seq| seq[2] }, "ll0 resolved offsets"
  end

  it "handles zero literals under the r1 minus one rule" do
    data = (("abcdefgh" * 100) + "ZZ" + ("abcdefgh" * 100) +
            "ZZ" + ("abcdefgh" * 100)).to_slice.dup
    frame_bytes = streaming_compress(data, input_chunk: 1024)
    assert_equal data, Zstd.decompress(frame_bytes), "r1 minus one roundtrip"
    sequences = zstd_repeat_offset_sequences(frame_bytes)
    sequences.each do |seq|
      assert seq[2] > 0, "resolved offset positive: #{seq.inspect}"
      refute(seq[0] == 0 && seq[1] == 3 && seq[2] == 0,
        "ll0 code 3 never resolves to zero: #{seq.inspect}")
    end
    assert_equal data, zstd_cli_decompress(frame_bytes) if zstd_cli
  end

  it "persists repeat state across flush and block boundaries" do
    # Period 8 over >128 KiB with a flush in the middle: block 2's
    # first match (ll > 0, offset 8) is r1 by then, so code 1; a
    # reset-per-block encoder would emit code 3 again.
    data = Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 }
    frame_bytes = streaming_compress(data, input_chunk: 16_384, flush_at: [100_000])
    assert_equal data, Zstd.decompress(frame_bytes), "cross-block roundtrip"
    assert_equal data, streaming_decode_complete(frame_bytes, 4096, 4096),
      "cross-block streaming roundtrip"
    sequences = zstd_repeat_offset_sequences(frame_bytes)
    assert_equal [{8, 3, 8}, {0, 11, 8}, {0, 1, 8}], sequences,
      "repeat state persists across flush/block boundaries"
    # Blocks 2 and 3 both resolve offset 8 through the persisted
    # repeat state (ll == 0 code 1 selects r2; explicit 11 would be
    # offset 8 spelled out, repeat code 1 proves the slot carried).
    assert_equal 8, sequences[2][2], "third block resolves persisted offset 8"
    assert_equal 1, sequences[2][1], "third block uses repeat code 1"
  end

  it "exposes repeat_offsets tracking the emitted sequences" do
    encoder = Zstd::StreamingEncoder.new
    assert_equal({1, 4, 8}, encoder.repeat_offsets, "initial repeat offsets")
    buffer = Bytes.new(64 * 1024)
    collected = IO::Memory.new
    feeds = [
      ("abcdefgh" * 500).to_slice.dup,
      ("xyz12345" * 500).to_slice.dup,
      ("abcdefgh" * 500).to_slice.dup,
    ]
    feeds.each do |chunk|
      result = encoder.feed(chunk, buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset = result.input_consumed
      while offset < chunk.size
        result = encoder.feed(chunk[offset, chunk.size - offset], buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        offset += result.input_consumed
        flunk "feed stalled" if result.input_consumed == 0 && result.output_written == 0
      end
      flush_result = encoder.flush(buffer)
      collected.write(buffer[0, flush_result.output_written]) if flush_result.output_written > 0
    end
    # Final state after the three flushed blocks: block 1 leaves
    # {8, 1, 4}, block 2 (offset 4128 explicit) leaves {4128, 8, 1},
    # block 3 reuses 4096-iteration offset... the third feed repeats
    # "abcdefgh", whose match offset is 4096+... see simulation:
    # sequences are [{8,3,8}] then explicit offsets; asserting the
    # public getter moved off the initial state and reset restores it.
    refute_equal({1, 4, 8}, encoder.repeat_offsets, "repeat offsets moved during frame")
    assert_equal 8, encoder.repeat_offsets[0], "r1 is the last period-8 offset"
    encoder.reset
    assert_equal({1, 4, 8}, encoder.repeat_offsets, "repeat offsets reset per frame")
  end

  it "resets repeat offsets on close and abandon before reuse" do
    buffer = Bytes.new(8192)
    data = ("abcd" * 5000).to_slice.dup

    closed = Zstd::StreamingEncoder.new(checksum: false)
    closed.feed(data, buffer)
    closed.flush(buffer)
    refute_equal({1, 4, 8}, closed.repeat_offsets, "repeat offsets moved during frame")
    result = closed.close(buffer)
    loop do
      break if result.closed?
      result = closed.close(buffer)
      flunk "close stalled" if result.output_written == 0
    end
    assert_equal({1, 4, 8}, closed.repeat_offsets, "close resets repeat offsets")

    abandoned = Zstd::StreamingEncoder.new(checksum: false)
    abandoned.feed(data, buffer)
    abandoned.flush(buffer)
    abandoned.abandon
    assert_equal({1, 4, 8}, abandoned.repeat_offsets, "abandon resets repeat offsets")
  end

  it "decodes repeat offset frames with decoder and CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    payloads = [
      ("abcd" * 20_000).to_slice.dup,
      (("abcdefgh" * 2000) + ("ABCDEFGH" * 2000) +
       ("abcdefgh" * 2000) + ("ABCDEFGH" * 2000)).to_slice.dup,
      Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 },
    ]
    payloads.each_with_index do |data, index|
      frame_bytes = streaming_compress(data, input_chunk: 4096)
      sequences = zstd_repeat_offset_sequences(frame_bytes)
      assert(sequences.any? { |seq| seq[1] >= 1 && seq[1] <= 3 },
        "payload #{index} uses repeat codes")
      assert_equal data, Zstd.decompress(frame_bytes), "decoder roundtrip #{index}"
      assert_equal data, streaming_decode_complete(frame_bytes, 1024, 1024),
        "streaming decoder roundtrip #{index}"
      assert_equal data, zstd_cli_decompress(frame_bytes), "CLI roundtrip #{index}"
    end
  end

  it "improves ratio on periodic streaming data via repeat offsets" do
    data = (("abcdefgh" * 2000) + ("ABCDEFGH" * 2000) +
            ("abcdefgh" * 2000) + ("ABCDEFGH" * 2000)).to_slice.dup
    frame_bytes = streaming_compress(data, input_chunk: 4096)
    assert_equal data, Zstd.decompress(frame_bytes), "ratio roundtrip"
    sequences = zstd_repeat_offset_sequences(frame_bytes)
    assert_equal [3, 1, 16067, 1, 1, 1], sequences.map { |seq| seq[1] },
      "streaming ratio offset values"
    assert frame_bytes.size < 100,
      "repeat offsets keep periodic frame small (size=#{frame_bytes.size})"
  end
end

describe "zstd streaming encoder custom FSE sequence tables" do
  it "roundtrips skewed data emitted with custom FSE tables" do
    rng = Random.new(4242_u64)
    data = Bytes.new(120_000) { (97 + ((rng.rand(5) * rng.rand(5)) % 11)).to_u8 }
    frame_bytes = streaming_compress(data, input_chunk: 8192, output_size: 8192)
    assert_equal data, Zstd.decompress(frame_bytes), "streaming custom FSE roundtrip"
    assert_equal data, streaming_decode_complete(frame_bytes, 777, 333), "streaming decoder roundtrip"
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI roundtrip" if zstd_cli
  end

  it "emits predefined LL tables for predefined-favoring distributions" do
    state = 0x1234_5678_9ABC_DEF0_u64
    next_byte = -> do
      state = state &* 6364136223846793005_u64 &+ 1442695040888963407_u64
      (state >> 56).to_u8
    end
    counts = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
              2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
              -1, -1, -1, -1]
    gaps = [] of Int32
    counts.each_with_index { |count, symbol| (count == -1 ? 1 : count).times { gaps << symbol } }
    seed = Bytes.new(4096) { next_byte.call }
    io = IO::Memory.new
    io.write(seed)
    50.times do |i|
      gaps[i % gaps.size].times { io.write_byte(next_byte.call) }
      io.write(seed[0, 1300])
    end
    data = io.to_slice.dup
    frame_bytes = streaming_compress(data, input_chunk: 4096)
    modes = zstd_streaming_sequence_modes(frame_bytes)
    refute modes.empty?, "streaming modes present"
    assert_equal 0_u8, modes.first[:ll],
      "streaming encoder selects predefined LL table: #{modes.inspect}"
    assert_equal data, Zstd.decompress(frame_bytes), "streaming predefined roundtrip"
    assert_equal data, streaming_decode_complete(frame_bytes, 333, 257),
      "streaming decoder predefined roundtrip"
    assert_equal data, zstd_cli_decompress(frame_bytes), "streaming predefined CLI" if zstd_cli
  end

  it "roundtrips single-symbol sequence distributions" do
    data = ("abcdefgh" * 20_000).to_slice.dup
    frame_bytes = streaming_compress(data, input_chunk: 4096)
    assert_equal data, Zstd.decompress(frame_bytes), "streaming single-symbol roundtrip"
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI single-symbol" if zstd_cli
  end

  it "emits repeat sequence table mode across blocks in one frame" do
    data = Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 }
    frame_bytes = streaming_compress(data, input_chunk: 16384)
    assert_equal data, Zstd.decompress(frame_bytes), "streaming repeat-table roundtrip"
    modes = zstd_streaming_sequence_modes(frame_bytes)
    refute modes.empty?, "modes present: #{modes.inspect}"
    first = modes.first
    assert(first[:ll] != 3_u8 && first[:of] != 3_u8 && first[:ml] != 3_u8,
      "first block cannot repeat a previous table: #{first.inspect}")
    assert modes.skip(1).any? { |mode| mode[:ll] == 3_u8 },
      "LL repeat mode emitted in a later block: #{modes.inspect}"
    assert modes.skip(1).any? { |mode| mode[:of] == 3_u8 },
      "OF repeat mode emitted in a later block: #{modes.inspect}"
    assert modes.skip(1).any? { |mode| mode[:ml] == 3_u8 },
      "ML repeat mode emitted in a later block: #{modes.inspect}"
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI repeat-table" if zstd_cli
  end

  it "resets sequence table repeat state between frames on reuse" do
    data = Bytes.new(150_000) { |i| (97 + (i % 8)).to_u8 }
    fresh = streaming_compress(data)
    encoder = Zstd::StreamingEncoder.new
    first = stream_frame(encoder, data)
    assert_equal fresh, first, "first frame matches a fresh encoder"
    assert encoder.finished?, "first frame finished"
    first_modes = zstd_streaming_sequence_modes(first)
    refute first_modes.empty?, "modes present: #{first_modes.inspect}"
    assert first_modes.skip(1).any? { |mode| mode[:ll] == 3_u8 } &&
           first_modes.skip(1).any? { |mode| mode[:of] == 3_u8 } &&
           first_modes.skip(1).any? { |mode| mode[:ml] == 3_u8 },
      "first frame leaves repeat tables active for its later blocks: #{first_modes.inspect}"

    # Reuse the same encoder for a second frame. If reset leaked the
    # previous frame's sequence tables, the second frame's first block
    # could select repeat mode (illegal with no previous table in the
    # frame) and its bytes would differ from a fresh encoder's.
    encoder.reset
    assert_equal 0_u64, encoder.total_input_size, "reset clears totals"
    refute encoder.finished?, "reset clears finished"
    second = stream_frame(encoder, data)
    assert_equal fresh, second, "post-reset frame matches a fresh encoder"
    assert_equal data, Zstd.decompress(second), "second frame roundtrip"
    second_modes = zstd_streaming_sequence_modes(second)
    assert_equal first_modes, second_modes, "post-reset mode triples match fresh frame"
    second_first = second_modes.first
    assert(second_first[:ll] != 3_u8 && second_first[:of] != 3_u8 && second_first[:ml] != 3_u8,
      "post-reset first block must not repeat a previous frame's table: #{second_first.inspect}")
  end

  it "produces CLI decodable frames with custom tables at small caps" do
    skip "zstd CLI not installed" unless zstd_cli
    data = ("streaming custom table sample " * 3000).to_slice.dup
    frame_bytes = capped_streaming_compress(data, 257)
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI capped custom frame"
    assert_equal data, Zstd.decompress(frame_bytes), "decoder capped custom frame"
  end
end

describe "zstd streaming encoder full-range Huffman literals" do
  it "uses Huffman literals for skewed bytes above 128" do
    rng = Random.new(2026_u64)
    data = Bytes.new(60_000) do
      r = rng.rand(100)
      if r < 50
        200_u8
      elsif r < 70
        180_u8
      elsif r < 85
        255_u8
      elsif r < 95
        129_u8
      else
        170_u8
      end
    end
    frame_bytes = streaming_compress(data)
    assert_equal data, Zstd.decompress(frame_bytes), "streaming >128 roundtrip"
    assert frame_bytes.size < data.size, "expected Huffman compression"
    info = Zstd.frame_info(frame_bytes)
    block_header = Zstd.read_u24_le(frame_bytes, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = frame_bytes[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8, "expected Huffman literals"
    assert_equal data, streaming_decode_complete(frame_bytes, 4096, 4096), "streaming decoder roundtrip"
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI roundtrip" if zstd_cli
  end

  it "roundtrips chunked full-range alphabets through the streaming decoder" do
    [2, 17, 129, 256].each do |count|
      rng = Random.new(4000_u64 + count.to_u64)
      start = count >= 200 ? 0 : 256 - count
      data = Bytes.new(count * 200) { (start + rng.rand(count)).to_u8 }
      frame_bytes = streaming_compress(data, input_chunk: 777, output_size: 333)
      assert_equal data, Zstd.decompress(frame_bytes), "alphabet #{count} streaming roundtrip"
      assert_equal data, streaming_decode_complete(frame_bytes, 1024, 1024),
        "alphabet #{count} streaming decoder"
      assert_equal data, zstd_cli_decompress(frame_bytes), "alphabet #{count} CLI" if zstd_cli
    end
  end

  it "selects raw output for uniform random full-range data" do
    rng = Random.new(2027_u64)
    data = Bytes.new(60_000) { rng.rand(256).to_u8 }
    frame_bytes = streaming_compress(data)
    assert_equal data, Zstd.decompress(frame_bytes), "streaming raw-selection roundtrip"
    assert frame_bytes.size >= data.size - 64, "expected near-raw size-selection output"
    assert_equal data, zstd_cli_decompress(frame_bytes), "CLI raw-selection" if zstd_cli
  end
end

class StreamingEncoderBoundsProbe < Zstd::StreamingEncoder
  def ring_capacities : {Int32, Int32}
    {data_ring_capacity, chain_ring_capacity}
  end

  def pending_input_id : UInt64
    pending_input_object_id
  end

  def scratch_capacities : {Int32, Int32, Int32, Int32}
    sequence_scratch_capacities
  end
end

class StreamingEncoderFailWriteIO < IO
  getter written : Int32 = 0
  getter write_attempts : Int32 = 0

  def initialize(@fail_after : Int32)
    @buffer = IO::Memory.new
  end

  def read(slice : Bytes) : Int32
    raise IO::Error.new("simulated read failure")
  end

  def write(slice : Bytes) : Nil
    @write_attempts += 1
    remaining = @fail_after - @written
    if remaining > 0
      take = Math.min(remaining, slice.size)
      @buffer.write(slice[0, take])
      @written += take
      slice = slice[take, slice.size - take]
      return if slice.empty?
    end
    raise IO::Error.new("simulated write failure after #{@written} bytes")
  end

  def data : Bytes
    @buffer.to_slice.dup
  end
end

module StreamingEncoderRegressionHelpers
  # Streams *data* through *encoder* in 128 KiB chunks, discarding
  # output into *outbuf*, and finishes the frame.
  def se_stream_discard(encoder : Zstd::StreamingEncoder, data : Bytes,
                        outbuf : Bytes, chunk_size : Int32 = Zstd::MAX_BLOCK_SIZE) : Nil
    offset = 0
    while offset < data.size
      take = Math.min(chunk_size, data.size - offset)
      chunk = data[offset, take]
      while chunk.size > 0
        result = encoder.feed(chunk, outbuf)
        if result.input_consumed > 0
          chunk = chunk[result.input_consumed, chunk.size - result.input_consumed]
        end
        flunk "stream made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset += take
    end
    loop do
      result = encoder.finish(outbuf)
      break if result.frame_complete?
      flunk "finish made no progress" if result.output_written == 0
    end
    nil
  end

  def se_stream_collect(encoder : Zstd::StreamingEncoder, data : Bytes,
                        chunk_size : Int32 = 4096, output_size : Int32 = 4096) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      take = Math.min(chunk_size, data.size - offset)
      chunk = data[offset, take]
      while chunk.size > 0
        buffer = Bytes.new(output_size)
        result = encoder.feed(chunk, buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        if result.input_consumed > 0
          chunk = chunk[result.input_consumed, chunk.size - result.input_consumed]
        end
        flunk "stream made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset += take
    end
    do_finish(encoder, collected, output_size)
    collected.to_slice.dup
  end

  def se_assert_failed_latch(encoder : Zstd::StreamingEncoder) : Nil
    sentinel = Bytes.new(64) { 0xA5_u8 }
    assert_raises(Zstd::Error) { encoder.feed("more".to_slice, sentinel) }
    sentinel.each { |byte| assert_equal 0xA5_u8, byte, "failed feed left buffer untouched" }
    assert_raises(Zstd::Error) { encoder.flush(sentinel) }
    assert_raises(Zstd::Error) { encoder.finish(sentinel) }
    assert_raises(Zstd::Error) { encoder.close(sentinel) }
    assert_raises(Zstd::Error) { encoder.abandon }
    output = IO::Memory.new
    input = IO::Memory.new("more")
    assert_raises(Zstd::Error) { encoder.feed("more".to_slice, output) }
    assert_equal 0, output.size, "failed-latch IO feed wrote nothing"
    assert_raises(Zstd::Error) { encoder.compress_to_io(input, output) }
    assert_equal 0, input.pos, "failed-latch compress_to_io did not read input"
    assert_equal 0, output.size, "failed-latch compress_to_io wrote nothing"
    # The original input is never re-fed: retrying with a working output
    # still raises without consuming/writing.
    retry_out = Bytes.new(128) { 0x3C_u8 }
    assert_raises(Zstd::Error) { encoder.feed("retry".to_slice, retry_out) }
    retry_out.each { |byte| assert_equal 0x3C_u8, byte, "retry feed touched output" }
  end
end

class Minitest::Spec
  include StreamingEncoderRegressionHelpers
end

describe "zstd streaming encoder buffer reuse and allocation bounds (issues 80 and 97)" do
  # GC.stats.total_bytes is process-wide; run with all other tests quiesced
  # so allocation guards measure only this encoder.
  exclusive!

  it "records low allocation for sequence-dense streaming input" do
    rng = Random.new(42_u64)
    size = 512 * 1024
    data = Bytes.new(size) { rng.rand(4).to_u8 }
    outbuf = Bytes.new(300_000)
    encoder = StreamingEncoderBoundsProbe.new(level: 3, checksum: true, window_size: 131_072_u64)
    se_stream_discard(encoder, data, outbuf)
    encoder.reset
    scratch_before = encoder.scratch_capacities
    assert scratch_before.all? { |cap| cap > 0 },
      "persistent sequence scratch buffers were sized: #{scratch_before}"
    limit = 4_u64 * size.to_u64
    allocated = UInt64::MAX
    4.times do |attempt|
      GC.collect
      before = GC.stats.total_bytes
      se_stream_discard(encoder, data, outbuf)
      after = GC.stats.total_bytes
      delta = after >= before ? after - before : 0_u64
      allocated = delta if delta < allocated
      break if allocated <= limit
      encoder.reset if attempt < 3
    end
    assert allocated <= limit,
      "sequence-dense 512 KiB streaming allocated #{allocated} bytes (limit #{limit})"
    assert_equal scratch_before, encoder.scratch_capacities,
      "sequence scratch capacity reused across blocks (no per-block growth)"
  end

  it "reuses pending input and stays within ring bounds after warmup across 16 MiB" do
    total_size = 16 * 1024 * 1024
    rng = Random.new(97_u64)
    data = Bytes.new(total_size) { rng.rand(256).to_u8 }
    outbuf = Bytes.new(300_000)
    encoder = StreamingEncoderBoundsProbe.new(level: 3, checksum: true)
    se_stream_discard(encoder, data, outbuf)
    encoder.reset
    id_before = encoder.pending_input_id
    limit = (total_size // 2).to_u64
    allocated = UInt64::MAX
    3.times do |attempt|
      GC.collect
      before = GC.stats.total_bytes
      se_stream_discard(encoder, data, outbuf)
      after = GC.stats.total_bytes
      delta = after >= before ? after - before : 0_u64
      allocated = delta if delta < allocated
      break if allocated <= limit
      encoder.reset if attempt < 2
    end
    id_after = encoder.pending_input_id
    assert_equal id_before, id_after, "pending-input buffer object is reused"
    assert allocated <= limit,
      "16 MiB streaming allocated #{allocated} bytes post-warmup (limit #{limit})"
    assert encoder.history_size <= encoder.window_size,
      "history bounded by window after 16 MiB"
  end

  it "keeps pending-input identity stable and power-of-two ring bounds" do
    probe = StreamingEncoderBoundsProbe.new(level: 1, checksum: true, window_size: 65_536_u64)
    outbuf = Bytes.new(200_000)
    first_id = probe.pending_input_id
    data = Bytes.new(3 * 65_536) { |i| (i % 251).to_u8 }
    se_stream_discard(probe, data, outbuf, chunk_size: 4096)
    assert_equal first_id, probe.pending_input_id,
      "pending input buffer reused (clear, not replace) across blocks"
    data_ring, chain_ring = probe.ring_capacities
    assert probe.history_size <= probe.window_size.to_i32,
      "retained history never exceeds window"
    assert data_ring >= probe.window_size.to_i32 + probe.effective_block_size,
      "data ring covers window plus block"
    assert data_ring <= 2 * (probe.window_size.to_i32 + probe.effective_block_size),
      "data ring capacity is next power-of-two rounded (bounded by 2x)"
    assert chain_ring <= probe.window_size.to_i32 * 2,
      "chain ring capacity bounded by power-of-two of window"
  end
end

describe "zstd streaming encoder IO failure contract and seal counters (issue 104)" do
  it "latches failed state after feed IO write failure until reset" do
    data = Bytes.new(140_000) { |i| (97 + (i % 7)).to_u8 }
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    failing = StreamingEncoderFailWriteIO.new(4)
    error = assert_raises(IO::Error) { encoder.feed(data, failing) }
    assert_equal 4, failing.written, "partial write occurred before raising"
    assert error.message.to_s.includes?("simulated write failure")
    se_assert_failed_latch(encoder)
    encoder.reset
    frame = se_stream_collect(encoder, "recovered feed frame".to_slice)
    assert_equal "recovered feed frame".to_slice, Zstd.decompress(frame),
      "reset clears failed state and no consumed bytes leak"
  end

  it "latches failed state after flush IO write failure until reset" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    encoder.feed("hello flush".to_slice, Bytes.new(1024))
    failing = StreamingEncoderFailWriteIO.new(1)
    assert_raises(IO::Error) { encoder.flush(failing) }
    assert_equal 1, failing.written, "flush partial write"
    se_assert_failed_latch(encoder)
    encoder.reset
    frame = se_stream_collect(encoder, "recovered flush frame".to_slice)
    assert_equal "recovered flush frame".to_slice, Zstd.decompress(frame),
      "reset after flush failure works"
  end

  it "latches failed state after finish IO write failure until reset" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    encoder.feed("hello finish".to_slice, Bytes.new(1024))
    failing = StreamingEncoderFailWriteIO.new(1)
    assert_raises(IO::Error) { encoder.finish(failing) }
    assert_equal 1, failing.written, "finish partial write"
    se_assert_failed_latch(encoder)
    encoder.reset
    frame = se_stream_collect(encoder, "recovered finish frame".to_slice)
    assert_equal "recovered finish frame".to_slice, Zstd.decompress(frame),
      "reset after finish failure works"
  end

  it "latches failed state after close IO write failure until reset" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    encoder.feed("hello close".to_slice, Bytes.new(1024))
    failing = StreamingEncoderFailWriteIO.new(1)
    assert_raises(IO::Error) { encoder.close(failing) }
    assert_equal 1, failing.written, "close partial write"
    se_assert_failed_latch(encoder)
    encoder.reset
    frame = se_stream_collect(encoder, "recovered close frame".to_slice)
    assert_equal "recovered close frame".to_slice, Zstd.decompress(frame),
      "reset after close failure works"
  end

  it "latches failed state after compress_to_io write failure until reset" do
    data = Bytes.new(140_000) { |i| (97 + (i % 7)).to_u8 }
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    input = IO::Memory.new(data)
    failing = StreamingEncoderFailWriteIO.new(4)
    assert_raises(IO::Error) { encoder.compress_to_io(input, failing) }
    assert_equal 4, failing.written, "compress_to_io partial write"
    se_assert_failed_latch(encoder)
    encoder.reset
    io_out = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new("recovered io"), io_out)
    assert_equal "recovered io".to_slice, Zstd.decompress(io_out.to_slice.dup),
      "reset after compress_to_io failure works"
  end

  it "zeroes counters and frame state on abandon and close seals" do
    data = ("abcdefgh" * 1000).to_slice.dup
    data2 = "fresh next frame payload".to_slice.dup

    abandoned = Zstd::StreamingEncoder.new(checksum: true)
    outbuf = Bytes.new(16_384)
    abandoned.feed(data, outbuf)
    abandoned.flush(outbuf)
    assert abandoned.total_input_size > 0_u64, "input counted before abandon"
    assert abandoned.total_output_size > 0_u64, "output counted before abandon"
    abandoned.abandon
    assert_equal 0_u64, abandoned.total_input_size, "abandon clears input counter"
    assert_equal 0_u64, abandoned.total_output_size, "abandon clears output counter"
    assert_equal 0, abandoned.history_size, "abandon clears history"
    assert_equal({1, 4, 8}, abandoned.repeat_offsets, "abandon resets repeats")
    assert_equal 0, abandoned.pending_input_size, "abandon clears pending input"
    assert_equal 0, abandoned.pending_output_size, "abandon clears pending output"
    abandoned.reset
    reused = se_stream_collect(abandoned, data2)
    fresh = se_stream_collect(Zstd::StreamingEncoder.new(checksum: true), data2)
    assert_equal fresh, reused, "abandoned frame state does not leak after reset"
    assert_equal data2, Zstd.decompress(reused), "reused frame decodes"

    closed = Zstd::StreamingEncoder.new(checksum: true)
    closed.feed(data, outbuf)
    closed.flush(outbuf)
    assert closed.total_input_size > 0_u64, "input counted before close"
    assert closed.total_output_size > 0_u64, "output counted before close"
    collected = IO::Memory.new
    drain_close(closed, collected, 16_384)
    assert closed.closed?, "close sealed"
    assert_equal 0_u64, closed.total_input_size, "close seal clears input counter"
    assert_equal 0_u64, closed.total_output_size, "close seal clears output counter"
    assert_equal 0, closed.history_size, "close seal clears history"
    assert_equal({1, 4, 8}, closed.repeat_offsets, "close seal resets repeats")
    assert_equal 0, closed.pending_input_size, "close seal clears pending input"
    assert_equal 0, closed.pending_output_size, "close seal clears pending output"
    closed.reset
    reused_close = se_stream_collect(closed, data2)
    assert_equal fresh, reused_close, "closed frame state does not leak after reset"
  end
end
