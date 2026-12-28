require "./spec_helper"
require "../src/zstd/streaming_decoder"

module StreamingDecoderSpecHelpers
  # Feeds `compressed` through a fresh StreamingDecoder in fixed-size
  # input chunks, draining into fixed-size output buffers, and returns
  # the full decoded output. Terminates via `finish` at a frame boundary.
  def streaming_decode(compressed : Bytes, input_chunk : Int32 = 4096,
                       output_size : Int32 = 4096,
                       max_size : Int32? = nil,
                       max_window_size : UInt64 = Zstd::DEFAULT_MAX_WINDOW_SIZE,
                       verify_checksum : Bool = true) : Bytes
    decoder = Zstd::StreamingDecoder.new(max_size: max_size,
      max_window_size: max_window_size, verify_checksum: verify_checksum)
    collected = IO::Memory.new
    offset = 0
    # Feed every chunk (presented anew until fully consumed).
    while offset < compressed.size
      end_pos = Math.min(offset + input_chunk, compressed.size)
      chunk = compressed[offset, end_pos - offset]
      offset_in_chunk = 0
      while offset_in_chunk < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(chunk[offset_in_chunk,
          chunk.size - offset_in_chunk], buffer)
        if result.output_produced > 0
          collected.write(buffer[0, result.output_produced])
        end
        offset_in_chunk += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder made no progress on input chunk"
        end
      end
      offset = end_pos
    end
    # Drain any pending output, then finish.
    loop do
      buffer = Bytes.new(output_size)
      result = decoder.finished? ? decoder.finish(buffer) : drain_or_finish(decoder, buffer)
      if result.output_produced > 0
        collected.write(buffer[0, result.output_produced])
      end
      break if decoder.finished?
      if result.needs_input? && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "streaming decoder did not finish"
      end
    end
    collected.to_slice.dup
  end

  # Entropy-rich deterministic payloads exercising Huffman literals,
  # long literal runs, and overlapping matches. `kind` selects the
  # shape; the CLI tests pick levels that emit custom FSE tables.
  def sd_entropy_payload(kind : String, size : Int32) : Bytes
    io = IO::Memory.new
    case kind
    when "skewed-words"
      words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
               "dog", "zstd", "huffman", "fse", "stream", "block",
               "literal", "sequence", "offset", "match", "window",
               "entropy", "a", "ab", "abc", "hello", "world", "crystal",
               "programming", "language", "data", "compression", "format"]
      rng = Random.new(4242_u64)
      while io.size < size
        u = rng.rand
        idx = (u * u * words.size).to_i
        io.write(words[idx].to_slice)
        io.write_byte(32_u8)
      end
    when "small-alphabet"
      rng = Random.new(777_u64)
      while io.size < size
        io.write_byte("abcdefghij".byte_at(rng.rand(10)).to_u8)
      end
    when "overlap"
      io.write(Bytes.new(512) { |i| (i % 7).to_u8 })
      while io.size < size
        io.write(("abcababcab" * 40).to_slice)
      end
    else
      rng = Random.new(1234_u64)
      while io.size < size
        io.write_byte(rng.rand(256).to_u8)
      end
    end
    io.to_slice[0, size].dup
  end

  # Length (bytes) of the literals section of a compressed block
  # starting at `content`, or raise on a malformed header.
  def sd_literals_section_length(content : Bytes) : Int32
    fb = content[0]
    sf = (fb >> 2) & 3_u8
    if (fb & 3_u8) <= 1_u8
      sd_raw_literals_length(content, fb, sf)
    else
      sd_huffman_literals_length(content, sf)
    end
  end

  def sd_raw_literals_length(content : Bytes, fb : UInt8, sf : UInt8) : Int32
    lh, regen = case sf
                when 0_u8, 2_u8 then {1, (fb >> 3).to_i32}
                when 1_u8
                  {2, (Zstd.read_u16_le(content, 0).to_u32 >> 4).to_i32}
                else
                  {3, (Zstd.read_u24_le(content, 0) >> 4).to_i32}
                end
    (fb & 3_u8) == 0_u8 ? lh + regen : lh + 1
  end

  def sd_huffman_literals_length(content : Bytes, sf : UInt8) : Int32
    lh, comp = case sf
               when 0_u8, 1_u8
                 v = Zstd.read_u24_le(content, 0)
                 {3, ((v >> 14) & 0x3FF_u32).to_i32}
               when 2_u8
                 v = Zstd.read_u32_le(content, 0)
                 {4, ((v >> 18) & 0x3FFF_u32).to_i32}
               else
                 v = Zstd.read_u32_le(content, 0).to_u64 |
                     (content[4].to_u64 << 32)
                 {5, ((v >> 22) & 0x3FFFF_u64).to_i32}
               end
    lh + comp
  end

  # Offset in `seq` just past the sequence count, modes byte, and any
  # FSE/RLE table descriptions (0-prefixed) for a nonempty section.
  def sd_seq_header_length(seq : Bytes) : Int32
    s0 = seq[0].to_i32
    cur = 1
    count = s0
    if s0 >= 255
      count = seq[cur].to_i32 + (seq[cur + 1].to_i32 << 8) + 0x7F00
      cur += 2
    elsif s0 >= 128
      count = ((s0 - 128) << 8) + seq[cur].to_i32
      cur += 1
    end
    return cur if count == 0
    m = seq[cur]
    cur += 1
    {(m >> 6) & 3_u8, (m >> 4) & 3_u8, (m >> 2) & 3_u8}.each_with_index do |mode, i|
      cur += sd_seq_table_length(mode, i, seq, cur)
    end
    cur
  end

  def sd_seq_table_length(mode : UInt8, index : Int32, seq : Bytes,
                          cur : Int32) : Int32
    return 1 if mode == 1_u8
    return 0 unless mode == 2_u8
    kind = index == 0 ? :ll : index == 1 ? :of : :ml
    maxsym = kind == :ll ? 35 : kind == :of ? 31 : 52
    maxal = kind == :of ? 8 : 9
    _t, consumed = Zstd::FSE.read_table_description(
      seq[cur, seq.size - cur], maxsym, maxal)
    consumed
  end

  # Absolute frame offsets delimiting a compressed block's sections:
  # literals-section end and sequence-table-descriptions end
  # (exclusive), so specs can assert splits land inside Huffman
  # streams and FSE table descriptions.
  def sd_compressed_section_bounds(frame : Bytes, block_index : Int32 = 0) : NamedTuple(lit_end: Int32, seq_tables_end: Int32, block_start: Int32, block_end: Int32)
    pos = Zstd.frame_info(frame).header_size
    blk = 0
    loop do
      value = Zstd.read_u24_le(frame, pos)
      last = (value & 1_u32) != 0
      block_type = ((value >> 1) & 3_u32).to_u8
      block_size = (value >> 3).to_i32
      payload_len = block_type == 1_u8 ? 1 : block_size
      if blk == block_index
        raise "block #{block_index} is not compressed" unless block_type == 2_u8
        content = frame[pos + 3, block_size]
        lit_len = sd_literals_section_length(content)
        lit_end = pos + 3 + lit_len
        seq = content[lit_len, content.size - lit_len]
        return {lit_end: lit_end,
                seq_tables_end: lit_end + sd_seq_header_length(seq),
                block_start: pos, block_end: pos + 3 + block_size}
      end
      blk += 1
      pos += 3 + payload_len
      raise "no block #{block_index}" if last
    end
  end

  # Decodes `frame` with a two-chunk split at `split`, with tiny output
  # drains (size 2) in both phases.
  def sd_decode_at_split(frame : Bytes, split : Int32, expected : Bytes) : Nil
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, frame[0, split], 2))
    collected.write(sd_collect(decoder, frame[split, frame.size - split], 2))
    collected.write(streaming_finish(decoder))
    assert_equal expected, collected.to_slice, "split #{split}"
    nil
  end

  def drain_or_finish(decoder : Zstd::StreamingDecoder, buffer : Bytes) \
     : Zstd::StreamingDecoder::Result
      if decoder.pending_output_size > 0
        decoder.next_output(buffer)
      else
        decoder.finish(buffer)
      end
    end

  # Decodes with the decoder under test after a frame completes; used to
  # assert trailing garbage is rejected.
  def streaming_finish(decoder : Zstd::StreamingDecoder) : Bytes
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(64)
      result = decoder.finished? ? decoder.finish(buffer) : drain_or_finish(decoder, buffer)
      if result.output_produced > 0
        collected.write(buffer[0, result.output_produced])
      end
      break if decoder.finished?
      flunk "no progress while finishing" if result.needs_input? &&
                                             result.output_produced == 0 &&
                                             decoder.pending_output_size == 0
    end
    collected.to_slice.dup
  end

  def skippable_frame(payload : Bytes, variant : UInt8 = 0_u8) : Bytes
    io = IO::Memory.new
    magic = 0x184D2A50_u32 | variant.to_u32
    io.write_bytes(magic, IO::ByteFormat::LittleEndian)
    io.write_bytes(payload.size.to_u32, IO::ByteFormat::LittleEndian)
    io.write(payload)
    io.to_slice.dup
  end

  def join_frames(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end

  def dictionary_frame(data : Bytes) : Bytes
    # Hand-built standard frame: descriptor with a one-byte nonzero
    # dictionary id, a window descriptor, then one raw last block.
    io = IO::Memory.new
    io.write_bytes(Zstd::MAGIC, IO::ByteFormat::LittleEndian)
    io.write_byte(0x01_u8)                         # dictionary-id flag 1, no FCS, not single segment
    io.write_byte(0x00_u8)                         # window descriptor (1 KiB window)
    io.write_byte(0xAB_u8)                         # nonzero dictionary id
    block_header = 1_u32 | (data.size.to_u32 << 3) # last, raw type 0
    io.write_byte((block_header & 0xFF).to_u8)
    io.write_byte(((block_header >> 8) & 0xFF).to_u8)
    io.write_byte(((block_header >> 16) & 0xFF).to_u8)
    io.write(data)
    io.to_slice.dup
  end

  def streaming_via(decoder : Zstd::StreamingDecoder,
                    compressed : Bytes) : Bytes
    collected = IO::Memory.new
    buffer = Bytes.new(128)
    result = decoder.feed(compressed, buffer)
    collected.write(buffer[0, result.output_produced]) \
      if result.output_produced > 0
    collected.write(streaming_finish(decoder))
    collected.to_slice.dup
  end

  # Little-endian encoding of `value` in `size` bytes, for hand-built
  # headers in the resumable-header specs.
  def sd_le_bytes(value : UInt32, size : Int32) : Bytes
    Bytes.new(size) { |i| ((value >> (8 * i)) & 0xFF_u32).to_u8 }
  end

  def sd_le64(value : UInt64) : Bytes
    Bytes.new(8) { |i| ((value >> (8 * i)) & 0xFF_u64).to_u8 }
  end

  # Window descriptor byte encoding `window` (must be exactly
  # representable: 1024 * 2^n plus a multiple of base/8).
  def sd_window_descriptor(window : UInt64) : UInt8
    (0..31).each do |exp|
      base = 1_u64 << (10 + exp)
      next if window < base
      step = base >> 3
      next if window >= base + (step << 3)
      rest = window - base
      next if (rest % step) != 0
      return ((exp << 3) | (rest / step).to_i).to_u8
    end
    raise "window size #{window} is not representable"
  end

  def sd_did_field_size(flag : UInt8) : Int32
    case flag
    when 0_u8 then 0
    when 1_u8 then 1
    when 2_u8 then 2
    else           4
    end
  end

  def sd_fcs_field_size(flag : UInt8, single_segment : Bool) : Int32
    return single_segment ? 1 : 0 if flag == 0_u8
    case flag
    when 1_u8 then 2
    when 2_u8 then 4
    else           8
    end
  end

  def sd_write_content_size(io : IO::Memory, fcs_size : Int32,
                            content_size : UInt64?) : Nil
    return if fcs_size == 0
    fcs = content_size || raise "content_size required for this descriptor"
    case fcs_size
    when 1 then io.write_byte(fcs.to_u8)
    when 2
      raise "2-byte content size needs a value >= 256" if fcs < 256_u64
      io.write(sd_le_bytes((fcs - 256_u64).to_u32, 2))
    when 4 then io.write(sd_le_bytes(fcs.to_u32, 4))
    else        io.write(sd_le64(fcs))
    end
    nil
  end

  # Hand-built standard frame with a single last block whose header
  # fields are selected by `descriptor`: window (from `window_size`,
  # unless single-segment), dictionary id field (`dictionary_id`
  # truncated to the flag's field size), and frame content size
  # field (`content_size`, required when the flag selects a field;
  # written as value-256 for the 2-byte field). With `rle`, the block
  # is an RLE block repeating payload's first byte `payload.size`
  # times. When the descriptor's checksum bit is set, the correct
  # content checksum of `payload` is appended.
  def sd_hand_frame(payload : Bytes, descriptor : UInt8,
                    window_size : UInt64 = 1024_u64,
                    dictionary_id : UInt32 = 0_u32,
                    content_size : UInt64? = nil,
                    rle : Bool = false) : Bytes
    io = IO::Memory.new
    io.write(sd_le_bytes(Zstd::MAGIC, 4))
    io.write_byte(descriptor)
    single_segment = (descriptor & 0x20_u8) != 0
    unless single_segment
      io.write_byte(sd_window_descriptor(window_size))
    end
    did_size = sd_did_field_size(descriptor & 0x03_u8)
    io.write(sd_le_bytes(dictionary_id, did_size)) if did_size > 0
    fcs_size = sd_fcs_field_size((descriptor >> 6) & 0x03_u8, single_segment)
    sd_write_content_size(io, fcs_size, content_size)
    block_type = rle ? 1_u32 : 0_u32
    block_header = 1_u32 | (block_type << 1) | (payload.size.to_u32 << 3)
    io.write(sd_le_bytes(block_header, 3))
    if rle
      io.write_byte(payload.empty? ? 0_u8 : payload[0])
    else
      io.write(payload)
    end
    if (descriptor & 0x04_u8) != 0
      digest = (Zstd::XXH64.digest(payload) & 0xFFFFFFFF_u64).to_u32
      io.write(sd_le_bytes(digest, 4))
    end
    io.to_slice.dup
  end

  # Offsets of every block header in a single standard frame.
  def sd_block_header_offsets(frame : Bytes) : Array(Int32)
    offsets = [] of Int32
    pos = Zstd.frame_info(frame).header_size
    loop do
      offsets << pos
      value = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (value & 1_u32) != 0
      block_type = ((value >> 1) & 3_u32).to_u8
      size = (value >> 3).to_i32
      pos += block_type == 1_u8 ? 1 : size
      break if last
    end
    offsets
  end

  # Feeds all of `input` to `decoder` (re-presenting any unconsumed
  # tail), collects the output produced, and drains pending output.
  def sd_collect(decoder : Zstd::StreamingDecoder, input : Bytes,
                 output_size : Int32 = 64) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < input.size
      buffer = Bytes.new(output_size)
      result = decoder.feed(input[offset, input.size - offset], buffer)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      offset += result.input_consumed
      if result.input_consumed == 0 && result.output_produced == 0
        flunk "streaming decoder made no progress in sd_collect"
      end
    end
    while decoder.pending_output_size > 0
      buffer = Bytes.new(output_size)
      result = decoder.next_output(buffer)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      flunk "streaming decoder made no progress draining" \
             if result.output_produced == 0
    end
    collected.to_slice.dup
  end

  # Hand-built raw frame whose blocks obey the decoder's block maximum
  # (min(window, 128 KiB)): `payload` split into sequential raw blocks,
  # the last flagged final. With `declared_size` (4-byte FCS field,
  # descriptor 0x80) the declared content size may differ from
  # `payload.size` for frame-content-size validation specs.
  def sd_windowed_raw_frame(payload : Bytes, window_size : UInt64,
                            declared_size : UInt64? = nil) : Bytes
    io = IO::Memory.new
    io.write(sd_le_bytes(Zstd::MAGIC, 4))
    io.write_byte(declared_size ? 0x80_u8 : 0x00_u8)
    io.write_byte(sd_window_descriptor(window_size))
    if declared = declared_size
      io.write(sd_le_bytes(declared.to_u32, 4))
    end
    chunk = Math.min(window_size, Zstd::MAX_BLOCK_SIZE.to_u64).to_i32
    chunk = 1 if chunk <= 0
    offset = 0
    loop do
      remaining = payload.size - offset
      take = Math.min(chunk, remaining)
      last = offset + take >= payload.size
      header = (last ? 1_u32 : 0_u32) | (take.to_u32 << 3)
      io.write(sd_le_bytes(header, 3))
      io.write(payload[offset, take]) if take > 0
      break if last
      offset += take
    end
    io.to_slice.dup
  end

  def sd_fcs4_frame(payload : Bytes, window_size : UInt64,
                    declared : UInt64) : Bytes
    sd_windowed_raw_frame(payload, window_size, declared)
  end

  # Feeds all of `input` to `decoder` (re-presenting any unconsumed
  # tail), collects the output produced, and drains pending output.
  # When `observe` is given it is called (with its output discarded)
  # after every feed/next_output step, so specs can sample decoder
  # instrumentation such as `history_size` between calls.
  def sd_collect_observed(decoder : Zstd::StreamingDecoder, input : Bytes,
                          output_size : Int32 = 64,
                          &observe : Zstd::StreamingDecoder -> Nil) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < input.size
      buffer = Bytes.new(output_size)
      result = decoder.feed(input[offset, input.size - offset], buffer)
      observe.call(decoder)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      offset += result.input_consumed
      flunk "streaming decoder made no progress in sd_collect_observed" \
             if result.input_consumed == 0 && result.output_produced == 0
    end
    while decoder.pending_output_size > 0
      buffer = Bytes.new(output_size)
      result = decoder.next_output(buffer)
      observe.call(decoder)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      flunk "streaming decoder made no progress draining" \
             if result.output_produced == 0
    end
    collected.to_slice.dup
  end

  # Drains `decoder` to a clean finish (through `streaming_finish`),
  # calling `observe` after every step. Returns the drained bytes.
  def sd_finish_observed(decoder : Zstd::StreamingDecoder,
                         &observe : Zstd::StreamingDecoder -> Nil) : Bytes
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(64)
      result = decoder.finished? ? decoder.finish(buffer) : drain_or_finish(decoder, buffer)
      observe.call(decoder)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      break if decoder.finished?
      flunk "no progress while finishing" if result.needs_input? &&
                                             result.output_produced == 0 &&
                                             decoder.pending_output_size == 0
    end
    collected.to_slice.dup
  end

  # Feeds one byte to `decoder`, reporting `:limit` when the decoder
  # rejects it with `LimitError`, else `:ok`.
  def sd_feed_outcome(decoder : Zstd::StreamingDecoder, byte : Bytes) : Symbol
    decoder.feed(byte, Bytes.new(16))
    :ok
  rescue Zstd::LimitError
    :limit
  end

  # Multi-megabyte deterministic payload for the bounded-history specs:
  # a small-alphabet word soup (compressible, exercising matches whose
  # offsets cross many output chunks) with no incidental megabyte runs.
  def sd_big_payload(size : Int32) : Bytes
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstd", "huffman", "fse", "stream", "block",
             "literal", "sequence", "offset", "match", "window",
             "entropy", "history", "crystal", "bounded", "sliding"]
    rng = Random.new(10_2026_u64)
    io = IO::Memory.new
    while io.size < size
      io.write(words[rng.rand(words.size)].to_slice)
      io.write_byte(32_u8)
    end
    io.to_slice[0, size].dup
  end

  # Feeds `frame` one byte at a time, asserting the complete-frame
  # `frame_info` fields become visible exactly when the header's last
  # byte arrives, then returns the decoder positioned after the
  # header (any output already produced is discarded by the caller
  # via `sd_collect` on the remainder).
  def sd_feed_header_bytewise(decoder : Zstd::StreamingDecoder,
                              frame : Bytes) : Nil
    info = Zstd.frame_info(frame)
    header_size = info.header_size
    (0...header_size).each do |i|
      buffer = Bytes.new(16)
      decoder.feed(frame[i, 1], buffer)
      if i + 1 < header_size
        assert_nil decoder.frame_header,
          "header visible early after #{i + 1} bytes"
        assert_nil decoder.frame_info,
          "frame_info visible early after #{i + 1} bytes"
        refute decoder.current_frame?,
          "current_frame? early after #{i + 1} bytes"
      else
        header = decoder.frame_header ||
                 raise "frame_header missing after complete header"
        assert decoder.current_frame?, "current_frame? after header"
        snapshot = decoder.frame_info ||
                   raise "frame_info missing after complete header"
        assert_equal info.window_size, snapshot.window_size, "window size"
        assert_equal info.frame_content_size, snapshot.content_size,
          "content size"
        assert_equal info.dictionary_id, snapshot.dictionary_id,
          "dictionary id"
        assert_equal info.content_checksum?, snapshot.checksum?,
          "checksum flag"
        assert_equal info.single_segment?, snapshot.single_segment?,
          "single-segment flag"
        assert_equal info.descriptor, snapshot.descriptor, "descriptor"
        assert_equal info.header_size, snapshot.header_size, "header size"
        assert_equal info.frame_content_size_flag,
          snapshot.content_size_flag, "content-size flag"
        assert_equal info.dictionary_id_flag, snapshot.dictionary_id_flag,
          "dictionary-id flag"
        assert_equal info.window_size, header.window_size,
          "frame_header window size"
        assert_equal info.frame_content_size,
          header.frame_content_size, "frame_header content size"
      end
    end
    nil
  end

  # Encodes `parts` through a fresh StreamingEncoder, flushing after
  # every part except implicitly closing (non-final flush) at the end
  # when `close` is true. `close: false` stops after the last flush,
  # i.e. flush-only output. Either way no final block or checksum is
  # emitted, so the result is an open (unterminated) frame.
  def sd_encoder_collect(encoder : Zstd::StreamingEncoder,
                         collected : IO::Memory, out_buffer : Bytes,
                         result : Zstd::StreamingEncoder::Result) : Nil
    if result.output_written > 0
      collected.write(out_buffer[0, result.output_written])
    end
    nil
  end

  def sd_encoder_open_frame(parts : Array(Bytes), checksum : Bool = true,
                            close : Bool = true) : Bytes
    encoder = Zstd::StreamingEncoder.new(checksum: checksum)
    collected = IO::Memory.new
    out_buffer = Bytes.new(4096)
    parts.each do |part|
      offset = 0
      while offset < part.size
        result = encoder.feed(part[offset, part.size - offset], out_buffer)
        sd_encoder_collect(encoder, collected, out_buffer, result)
        if result.input_consumed == 0 && result.output_written == 0
          flunk "encoder made no progress feeding"
        end
        offset += result.input_consumed
      end
      loop do
        result = encoder.flush(out_buffer)
        sd_encoder_collect(encoder, collected, out_buffer, result)
        break unless result.needs_more_output?
        flunk "encoder made no progress flushing" if result.output_written == 0
      end
    end
    if close
      loop do
        result = encoder.close(out_buffer)
        sd_encoder_collect(encoder, collected, out_buffer, result)
        break if result.closed? || result.frame_complete?
        flunk "encoder made no progress closing" if result.output_written == 0
      end
    end
    collected.to_slice.dup
  end

  # Drains `decoder` through `end_input` (or `close` when `use_close`)
  # in small buffers until finished, returning the drained bytes.
  def sd_end_input_collect(decoder : Zstd::StreamingDecoder,
                           output_size : Int32 = 64,
                           use_close : Bool = false) : Bytes
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(output_size)
      result = if decoder.finished?
                 decoder.finish(buffer)
               elsif use_close
                 decoder.close(buffer)
               else
                 decoder.end_input(buffer)
               end
      if result.output_produced > 0
        collected.write(buffer[0, result.output_produced])
      end
      break if decoder.finished?
      if result.needs_input? && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "streaming decoder made no progress ending input"
      end
    end
    collected.to_slice.dup
  end

  # Feeds all of `compressed`, then ends input via `end_input`,
  # collecting everything decoded. Returns `{bytes, final_status}`.
  def sd_decode_open(compressed : Bytes, input_chunk : Int32 = 4096,
                     output_size : Int32 = 64,
                     max_size : Int32? = nil) : {Bytes, Zstd::StreamingDecoder::Status}
    decoder = Zstd::StreamingDecoder.new(max_size: max_size)
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, compressed, output_size))
    final_status = Zstd::StreamingDecoder::Status::NeedsInput
    loop do
      buffer = Bytes.new(output_size)
      result = decoder.end_input(buffer)
      final_status = result.status
      if result.output_produced > 0
        collected.write(buffer[0, result.output_produced])
      end
      break if decoder.finished?
      if result.needs_input? && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "streaming decoder made no progress at open end"
      end
    end
    {collected.to_slice.dup, final_status}
  end

  # `sd_hand_frame` variant ended mid-frame: same single raw/RLE block
  # but with `Last_Block = 0` and no trailing checksum bytes, i.e. an
  # open frame ending exactly after one flushed block.
  def sd_hand_open_frame(payload : Bytes, descriptor : UInt8,
                         content_size : UInt64? = nil,
                         rle : Bool = false) : Bytes
    frame = sd_hand_frame(payload, descriptor,
      content_size: content_size, rle: rle).dup
    header_size = Zstd.frame_info(frame).header_size
    frame[header_size] = frame[header_size] & 0xFE_u8
    if (descriptor & 0x04_u8) != 0
      frame = frame[0, frame.size - 4]
    end
    frame
  end

  # Feeds `frame` up to `prefix_len` with ample output, asserts the
  # parser state and `required_input_size`, then offers exactly the
  # remaining requirement bytes and asserts the step consumes exactly
  # that requirement.
  def sd_assert_requirement(name : String, frame : Bytes, prefix_len : Int32,
                            expected_state : Zstd::StreamingDecoder::ParserState,
                            expected_required : Int32) : Nil
    decoder = Zstd::StreamingDecoder.new
    output = Bytes.new(32_768)
    fed = 0
    while fed < prefix_len
      result = decoder.feed(frame[fed, prefix_len - fed], output)
      if result.input_consumed == 0 && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "requirement fixture stalled feeding #{name}"
      end
      fed += result.input_consumed
    end
    assert_equal expected_state, decoder.parser_state,
      "#{name} parser state"
    assert_equal expected_required, decoder.required_input_size,
      "#{name} required_input_size"
    remaining = expected_required - decoder.buffered_input_size
    if remaining > 0
      assert fed + remaining <= frame.size,
        "#{name} fixture lacks bytes for the next field"
      result = decoder.feed(frame[fed, remaining], output)
      assert_equal remaining, result.input_consumed,
        "#{name} step consumed exactly its requirement"
    end
    nil
  end

  # GC total allocation counter when available on this Crystal version,
  # nil when the runtime does not expose it.
  def sd_gc_total_bytes : UInt64?
    {% if GC::Stats.methods.map(&.name).includes?("total_bytes") %}
      GC.stats.total_bytes
    {% else %}
      nil
    {% end %}
  end
end

# Test subclasses exercising defensive parser-consistency paths.
class SdUndersizedRequirementDecoder < Zstd::StreamingDecoder
  # Reports a requirement smaller than the parser's actual field width,
  # simulating requirement/step drift.
  def required_input_size : Int32
    1
  end
end

class SdStallingFeedDecoder < Zstd::StreamingDecoder
  # Simulates a NeedsInput result that leaves offered input unconsumed.
  def feed(input : Bytes, output : Bytes) : Result
    Result.new(0, 0, Status::NeedsInput)
  end
end

class Minitest::Spec
  include StreamingDecoderSpecHelpers
end

describe "zstd streaming decoder chunk boundaries" do
  it "decodes one byte at a time identically to Decoder" do
    payloads = [
      bytes_of(""),
      bytes_of("hello streaming world"),
      ("abc123" * 300).to_slice.dup,
      Bytes.new(256, &.to_u8),
      random_bytes(4096, 7001_u64),
    ]
    payloads.each do |data|
      compressed = Zstd.compress(data)
      expected = Zstd.decompress(compressed)
      actual = streaming_decode(compressed, input_chunk: 1, output_size: 13)
      assert_equal expected, actual, "byte-at-a-time mismatch size=#{data.size}"
      assert_equal data, actual, "roundtrip mismatch size=#{data.size}"
    end
  end

  it "decodes identical output for every input split offset" do
    data = join_frames([("pattern-0123456789-" * 40).to_slice.dup,
                        random_bytes(257, 7002_u64)])
    compressed = Zstd.compress(data)
    expected = Zstd.decompress(compressed)
    (0..compressed.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      # Phase 1: bytes before the split, drained with a tiny buffer.
      first = compressed[0, split]
      offset = 0
      while offset < first.size
        chunk = first[offset, first.size - offset]
        buffer = Bytes.new(7)
        result = decoder.feed(chunk, buffer)
        collected.write(buffer[0, result.output_produced]) \
          if result.output_produced > 0
        offset += result.input_consumed
        flunk "no progress at split #{split}" \
          if result.input_consumed == 0 && result.output_produced == 0
      end
      # Phase 2: the remainder, one byte at a time.
      pos = split
      while pos < compressed.size
        buffer = Bytes.new(5)
        result = decoder.feed(compressed[pos, 1], buffer)
        collected.write(buffer[0, result.output_produced]) \
          if result.output_produced > 0
        pos += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "no progress in phase 2 at split #{split}"
        end
      end
      collected.write(streaming_finish(decoder))
      assert_equal expected, collected.to_slice,
        "mismatch for split=#{split}"
    end
  end

  it "handles splits inside magic, header, block, literals, and checksum" do
    data = ("literals and sequences split everywhere " * 30).to_slice.dup
    compressed = Zstd.compress(data, level: 9)
    # Split at every single offset with a single-byte second chunk.
    (0...compressed.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      buffer = Bytes.new(4096)
      result = decoder.feed(compressed[0, split], buffer)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      rest = compressed[split, compressed.size - split]
      offset = 0
      while offset < rest.size
        chunk = rest[offset, Math.min(3, rest.size - offset)]
        buffer = Bytes.new(11)
        result = decoder.feed(chunk, buffer)
        collected.write(buffer[0, result.output_produced]) \
          if result.output_produced > 0
        offset += result.input_consumed
      end
      collected.write(streaming_finish(decoder))
      assert_equal data, collected.to_slice, "mismatch at split=#{split}"
    end
  end
end

describe "zstd streaming decoder bounded output" do
  it "drains with tiny output buffers of 1, 7, and 64 bytes" do
    data = ("tiny buffer draining works " * 120).to_slice.dup
    compressed = Zstd.compress(data)
    [1, 7, 64].each do |size|
      actual = streaming_decode(compressed, input_chunk: 4096,
        output_size: size)
      assert_equal data, actual, "output buffer size #{size}"
    end
  end

  it "reports output full then needs input as it makes progress" do
    data = "status reporting payload " * 40
    compressed = Zstd.compress(data.to_slice)
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(1)
    saw_full = false
    saw_needs = false
    saw_frame_complete = false
    offset = 0
    result = decoder.feed(compressed, buffer)
    offset += result.input_consumed
    saw_full ||= result.output_full?
    saw_needs ||= result.needs_input?
    saw_frame_complete ||= result.frame_complete?
    while !decoder.finished?
      result = if decoder.pending_output_size > 0
                 decoder.next_output(buffer)
               elsif offset < compressed.size
                 decoder.feed(compressed[offset, compressed.size - offset],
                   buffer)
               else
                 decoder.finish(buffer)
               end
      offset += result.input_consumed
      saw_full ||= result.output_full?
      saw_needs ||= result.needs_input?
      saw_frame_complete ||= result.frame_complete?
      break if decoder.finished?
    end
    unless decoder.finished?
      result = decoder.finish(buffer)
      saw_frame_complete ||= result.frame_complete?
    end
    assert saw_full || saw_frame_complete,
      "expected progress through a full output buffer"
    assert saw_frame_complete, "expected a FrameComplete status"
    assert decoder.finished?, "decoder should be finished"
    assert decoder.frames_completed >= 1, "expected completed frame count"
  end

  it "accepts an empty output buffer without losing output" do
    data = bytes_of("empty output buffer payload")
    compressed = Zstd.compress(data)
    decoder = Zstd::StreamingDecoder.new
    result = decoder.feed(compressed, Bytes.empty)
    # No output could be written; decoding must be resumable by draining
    # and re-offering the unconsumed input tail.
    assert_equal 0, result.output_produced
    offset = result.input_consumed
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(4)
      step = if decoder.pending_output_size > 0
               decoder.next_output(buffer)
             elsif offset < compressed.size
               decoder.feed(compressed[offset, compressed.size - offset],
                 buffer)
             else
               decoder.finish(buffer)
             end
      offset += step.input_consumed
      collected.write(buffer[0, step.output_produced]) \
        if step.output_produced > 0
      break if decoder.finished?
    end
    assert_equal data, collected.to_slice
  end

  it "decompress_chunk returns bounded chunks that reassemble" do
    data = ("chunked convenience api " * 200).to_slice.dup
    compressed = Zstd.compress(data)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    # Feed in 32-byte pieces; each call returns what it can produce.
    offset = 0
    while offset < compressed.size
      piece = compressed[offset, Math.min(32, compressed.size - offset)]
      chunk = decoder.decompress_chunk(piece, max_output: 17)
      collected.write(chunk)
      offset += piece.size
    end
    collected.write(streaming_finish(decoder))
    assert_equal data, collected.to_slice
  end
end

describe "zstd streaming decoder bounded input buffering" do
  it "bounds buffered input for a large single-offer backpressured frame" do
    data = random_bytes(2 * 1024 * 1024, 4201_u64)
    compressed = Zstd.compress(data, level: 3)
    info = Zstd.frame_info(compressed)
    assert info.window_size > 0_u64, "fixture needs a positive window"
    decoder = Zstd::StreamingDecoder.new
    one_out = Bytes.new(1)
    result = decoder.feed(compressed, one_out)
    assert_equal 1, result.output_produced, "one-byte output"
    assert result.output_full?, "output full under backpressure"
    assert result.input_consumed < compressed.size,
      "single feed must leave the tail unconsumed"
    max_consumed = info.header_size + 3 + Zstd::MAX_BLOCK_SIZE + 4
    assert result.input_consumed <= max_consumed,
      "consumed #{result.input_consumed} exceeds one block plus header"
    assert decoder.buffered_input_size <= Zstd::MAX_BLOCK_SIZE + 32,
      "buffered input #{decoder.buffered_input_size} exceeds one block"
    assert decoder.buffered_input_capacity <= Zstd::MAX_BLOCK_SIZE + 4096,
      "input backing capacity #{decoder.buffered_input_capacity} oversized"
    assert decoder.pending_output_size <= Zstd::MAX_BLOCK_SIZE,
      "pending output exceeds one block"
    collected = IO::Memory.new
    collected.write(one_out[0, result.output_produced])
    collected.write(sd_collect(decoder,
      compressed[result.input_consumed,
        compressed.size - result.input_consumed], 4096))
    collected.write(streaming_finish(decoder))
    assert_equal data, collected.to_slice, "resumed 2 MiB frame roundtrip"
  end

  it "skips a large skippable frame without retaining its payload backing" do
    payload = Bytes.new(2 * 1024 * 1024) do |i|
      ((i * 17 + (i >> 8)) & 0xFF).to_u8
    end
    skip = skippable_frame(payload, 0x0A_u8)
    after = bytes_of("after the large skippable frame")
    standard = Zstd.compress(after)
    stream = join_frames([skip, standard])
    decoder = Zstd::StreamingDecoder.new
    one_out = Bytes.new(1)
    result = decoder.feed(stream, one_out)
    assert result.output_full?, "standard frame output backpressured"
    assert result.input_consumed >= skip.size,
      "skippable payload consumed in one offer"
    assert decoder.buffered_input_size <= Zstd::MAX_BLOCK_SIZE + 32,
      "skippable payload was buffered"
    assert decoder.buffered_input_capacity <= 4096,
      "skippable payload backing retained: #{decoder.buffered_input_capacity}"
    collected = IO::Memory.new
    collected.write(one_out[0, result.output_produced])
    collected.write(sd_collect(decoder,
      stream[result.input_consumed,
        stream.size - result.input_consumed], 64))
    collected.write(streaming_finish(decoder))
    assert_equal after, collected.to_slice, "frame after large skippable"

    # A standalone large skippable offer also leaves no oversized
    # backing allocation behind when the logical buffer is empty.
    only = Zstd::StreamingDecoder.new
    r = only.feed(skip, Bytes.new(16))
    assert_equal skip.size, r.input_consumed, "whole skippable consumed"
    assert_equal 0, only.buffered_input_size, "no skippable payload buffered"
    assert only.buffered_input_capacity <= 4096,
      "oversized input backing retained: #{only.buffered_input_capacity}"
    assert_equal Bytes.empty, streaming_finish(only), "skippable-only drain"
  end
end

describe "zstd streaming decoder multi-block and multi-frame" do
  it "decodes multi-block frames larger than 128 KiB incrementally" do
    pattern = "0123456789abcdef" * 8
    data = (pattern * 2400).to_slice.dup # ~300 KiB, several blocks
    compressed = Zstd.compress(data)
    assert compressed.size < data.size, "expected compressible frame"
    assert_equal data, streaming_decode(compressed, input_chunk: 1024,
      output_size: 512)
    assert_equal data, streaming_decode(compressed, input_chunk: 65536,
      output_size: 1)
  end

  it "decodes concatenated frames in order" do
    parts = [bytes_of("first frame payload "), bytes_of(""),
             ("second" * 500).to_slice.dup, random_bytes(2048, 7003_u64)]
    stream = join_frames(parts.map { |part| Zstd.compress(part) })
    expected = Zstd.decompress(stream)
    actual = streaming_decode(stream, input_chunk: 13, output_size: 29)
    assert_equal expected, actual
    expected_concat = IO::Memory.new
    parts.each { |part| expected_concat.write(part) }
    assert_equal expected_concat.to_slice, actual
  end

  it "skips skippable frames between standard frames" do
    first = Zstd.compress(bytes_of("before skippable"))
    skipped = skippable_frame(bytes_of("skip me please"), 0x0F_u8)
    empty_skip = skippable_frame(Bytes.empty)
    last = Zstd.compress(bytes_of(" after skippable"))
    stream = join_frames([skipped, first, empty_skip, last, skipped])
    expected = bytes_of("before skippable after skippable")
    assert_equal expected, Zstd.decompress(stream)
    assert_equal expected, streaming_decode(stream, input_chunk: 3,
      output_size: 7)
  end

  it "decodes an empty frame and finishes cleanly" do
    compressed = Zstd.compress(Bytes.empty)
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(16)
    result = decoder.feed(compressed, buffer)
    assert_equal 0, result.output_produced
    assert_equal compressed.size, result.input_consumed
    assert result.frame_complete?, "expected FrameComplete for empty frame"
    assert_equal 0, streaming_finish(decoder).size
    assert decoder.finished?
  end

  it "finishes when only a skippable frame was fed" do
    stream = skippable_frame(bytes_of("only skippable"))
    assert_equal Bytes.empty, streaming_decode(stream, input_chunk: 2,
      output_size: 4)
  end
end

describe "zstd streaming decoder truncation and completion" do
  it "waits for more input on truncated data then completes" do
    data = ("truncated then completed " * 60).to_slice.dup
    compressed = Zstd.compress(data)
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(128)
    result = decoder.feed(compressed[0, compressed.size - 5], buffer)
    assert result.needs_input? || result.output_full?,
      "expected need-more-input state, got #{result.status}"
    # Supplying the tail completes the frame.
    collected = IO::Memory.new
    collected.write(buffer[0, result.output_produced]) \
      if result.output_produced > 0
    tail = compressed[compressed.size - 5, 5]
    offset = 0
    while offset < tail.size
      chunk = tail[offset, tail.size - offset]
      buffer = Bytes.new(33)
      step = decoder.feed(chunk, buffer)
      collected.write(buffer[0, step.output_produced]) \
        if step.output_produced > 0
      offset += step.input_consumed
    end
    collected.write(streaming_finish(decoder))
    assert_equal data, collected.to_slice
  end

  it "raises when finished mid-frame" do
    compressed = Zstd.compress(bytes_of("mid frame finish payload"))
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(64)
    decoder.feed(compressed[0, compressed.size - 2], buffer)
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(64)) }
  end

  it "raises when finished with no input at all" do
    decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(8)) }
  end

  it "raises on truncated magic at finish" do
    decoder = Zstd::StreamingDecoder.new
    decoder.feed(Bytes.new(2) { |i| [0x28_u8, 0xB5_u8][i] }, Bytes.new(8))
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(8)) }
  end
end

describe "zstd streaming decoder malformed input" do
  it "raises CorruptionError on invalid magic" do
    decoder = Zstd::StreamingDecoder.new
    garbage = bytes_of("this is not a zstd frame at all.....")
    assert_raises(Zstd::CorruptionError) do
      decoder.feed(garbage, Bytes.new(64))
    end
  end

  it "raises CorruptionError on trailing garbage after a frame" do
    compressed = Zstd.compress(bytes_of("clean frame payload"))
    decoder = Zstd::StreamingDecoder.new
    buffer = Bytes.new(64)
    decoder.feed(compressed, buffer)
    garbage = bytes_of("trailing garbage bytes!")
    assert_raises(Zstd::CorruptionError) do
      decoder.feed(garbage, Bytes.new(64))
    end
  end

  it "raises CorruptionError on a corrupted compressed block" do
    data = ("corruption target payload " * 80).to_slice.dup
    compressed = Zstd.compress(data, level: 9).dup
    # Turn the first block into the reserved block type (bits 2..1 = 3).
    offset = Zstd.frame_info(compressed).header_size
    compressed[offset] = (compressed[offset] | 0x06_u8)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(compressed, input_chunk: 4096, output_size: 4096)
    end
  end

  it "raises CorruptionError on a flipped compressed payload byte" do
    data = ("corruption target payload " * 80).to_slice.dup
    compressed = Zstd.compress(data, level: 9).dup
    flip_at = Math.min(compressed.size - 2, 40)
    compressed[flip_at] = (compressed[flip_at] ^ 0xFF_u8)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(compressed, input_chunk: 4096, output_size: 4096)
    end
  end

  it "raises UnsupportedError on a nonzero dictionary id" do
    frame = dictionary_frame(bytes_of("dictionary payload"))
    decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::UnsupportedError) do
      decoder.feed(frame, Bytes.new(64))
    end
  end

  it "raises after finish until reset" do
    compressed = Zstd.compress(bytes_of("reuse after finish"))
    decoder = Zstd::StreamingDecoder.new
    decoder.feed(compressed, Bytes.new(64))
    streaming_finish(decoder)
    assert decoder.finished?
    assert_raises(Zstd::Error) do
      decoder.feed(compressed, Bytes.new(64))
    end
  end
end

describe "zstd streaming decoder limits and checksum" do
  it "enforces max_size across the whole stream" do
    data = ("limit enforcement payload " * 100).to_slice.dup
    compressed = Zstd.compress(data)
    assert_raises(Zstd::LimitError) do
      streaming_decode(compressed, max_size: 128)
    end
    # Exactly at the limit succeeds.
    assert_equal data, streaming_decode(compressed, max_size: data.size)
  end

  it "enforces max_size cumulatively over concatenated frames" do
    first = Zstd.compress(bytes_of("a" * 100))
    second = Zstd.compress(bytes_of("b" * 100))
    stream = join_frames([first, second])
    assert_raises(Zstd::LimitError) do
      streaming_decode(stream, max_size: 150)
    end
  end

  it "enforces max_window_size" do
    data = ("window limit payload " * 500).to_slice.dup
    compressed = Zstd.compress(data, level: 19)
    info = Zstd.frame_info(compressed)
    assert info.window_size > 1024_u64, "test needs a larger window fixture"
    assert_raises(Zstd::LimitError) do
      streaming_decode(compressed, max_window_size: 1024_u64)
    end
  end

  it "verifies the content checksum" do
    data = ("checksum payload " * 100).to_slice.dup
    compressed = Zstd.compress(data).dup
    # Corrupt the final checksum byte.
    last = compressed.size - 1
    compressed[last] = (compressed[last] ^ 0xFF_u8)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(compressed)
    end
    # With verificationdisabled the same frame decodes.
    assert_equal data, streaming_decode(compressed, verify_checksum: false)
  end

  it "decodes frames without a checksum flag" do
    data = ("no checksum payload " * 100).to_slice.dup
    compressed = Zstd.compress(data, checksum: false)
    assert_equal data, streaming_decode(compressed, input_chunk: 7,
      output_size: 9)
  end
end

describe "zstd streaming decoder reuse" do
  it "supports repeated sessions after reset" do
    decoder = Zstd::StreamingDecoder.new
    payloads = [bytes_of("session one"), ("session two " * 200).to_slice.dup,
                Bytes.empty, random_bytes(3000, 7004_u64)]
    payloads.each do |data|
      compressed = Zstd.compress(data)
      collected = IO::Memory.new
      offset = 0
      while offset < compressed.size
        chunk = compressed[offset, Math.min(64, compressed.size - offset)]
        buffer = Bytes.new(31)
        result = decoder.feed(chunk, buffer)
        collected.write(buffer[0, result.output_produced]) \
          if result.output_produced > 0
        offset += result.input_consumed
      end
      collected.write(streaming_finish(decoder))
      assert_equal data, collected.to_slice
      decoder.reset
      refute decoder.finished?, "reset must clear finished state"
    end
  end

  it "can be reused for a second stream without reset after finishing" do
    # Finishing one stream and starting another requires reset; verify
    # counters restart.
    decoder = Zstd::StreamingDecoder.new
    first = Zstd.compress(bytes_of("first stream"))
    output = streaming_via(decoder, first)
    assert_equal bytes_of("first stream"), output
    assert_equal 1, decoder.frames_completed
    decoder.reset
    assert_equal 0_i32, decoder.frames_completed
    assert_equal 0_u64, decoder.total_produced
    second = Zstd.compress(bytes_of("second stream payload"))
    assert_equal bytes_of("second stream payload"),
      streaming_via(decoder, second)
  end
end

describe "zstd streaming decoder CLI interop" do
  it "decodes CLI frames byte at a time" do
    skip "zstd CLI not installed" unless zstd_cli
    data = ("cli generated streaming payload " * 300).to_slice.dup
    ["-1", "-3", "-9", "-19"].each do |level|
      frame = zstd_cli_compress(data, [level])
      expected = Zstd.decompress(frame)
      actual = streaming_decode(frame, input_chunk: 1, output_size: 17)
      assert_equal expected, actual, "level #{level}"
      assert_equal data, actual, "level #{level}"
    end
  end

  it "decodes CLI frames with custom tables and RLE or raw blocks" do
    skip "zstd CLI not installed" unless zstd_cli
    cases = [] of NamedTuple(name: String, data: Bytes, args: Array(String))
    cases << {name: "rle", data: Bytes.new(50_000) { 0x61_u8 },
              args: ["-3"]}
    cases << {name: "random", data: random_bytes(70_000, 7005_u64),
              args: ["-3"]}
    cases << {name: "text19", data: ("entropy rich text! " * 4000).to_slice.dup,
              args: ["-19"]}
    cases << {name: "nocheck", data: bytes_of("no checksum from cli"),
              args: ["--no-check"]}
    cases.each do |test_case|
      frame = zstd_cli_compress(test_case[:data], test_case[:args])
      assert_equal test_case[:data],
        streaming_decode(frame, input_chunk: 333, output_size: 129),
        "case #{test_case[:name]}"
    end
  end

  it "decodes a CLI multi-block frame incrementally" do
    skip "zstd CLI not installed" unless zstd_cli
    data = (("0123456789abcdef" * 8) * 3000).to_slice.dup
    frame = zstd_cli_compress(data, ["-3"])
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    while offset < frame.size
      chunk = frame[offset, Math.min(8192, frame.size - offset)]
      buffer = Bytes.new(1024)
      result = decoder.feed(chunk, buffer)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      offset += result.input_consumed
    end
    collected.write(streaming_finish(decoder))
    assert_equal data, collected.to_slice
    assert decoder.frames_completed >= 1
  end
end

describe "zstd streaming decoder resumable frame headers" do
  it "parses every header byte prefix one byte at a time for all field sizes" do
    payloads = {
      "none"   => bytes_of("header fields none"),
      "window" => ("window descriptor payload " * 20).to_slice.dup,
      "did0"   => bytes_of("zero dictionary id payload"),
      "check"  => bytes_of("checksum flagged payload"),
      "single" => bytes_of("single segment payload"),
    }
    cases = [] of NamedTuple(name: String, frame: Bytes, payload: Bytes)
    cases << {name: "no optional fields", payload: payloads["none"],
              frame: sd_hand_frame(payloads["none"], 0x00_u8,
                window_size: 4096_u64)}
    # Window descriptor, dictionary-id flag 1 (zero id), checksum on.
    cases << {name: "window did1 zero checksum", payload: payloads["window"],
              frame: sd_hand_frame(payloads["window"], 0x05_u8,
                window_size: 8192_u64, dictionary_id: 0_u32)}
    # Dictionary-id flag 2 (zero id), no content size.
    cases << {name: "window did2 zero", payload: payloads["did0"],
              frame: sd_hand_frame(payloads["did0"], 0x02_u8,
                window_size: 2048_u64, dictionary_id: 0_u32)}
    # Dictionary-id flag 3 (zero id), checksum on.
    cases << {name:    "window did3 zero checksum",
              payload: payloads["check"],
              frame:   sd_hand_frame(payloads["check"], 0x07_u8,
                window_size: 1024_u64, dictionary_id: 0_u32)}
    # Single-segment with implicit 1-byte content size.
    cases << {name: "single segment fcs1", payload: payloads["single"],
              frame: sd_hand_frame(payloads["single"], 0x20_u8,
                content_size: payloads["single"].size.to_u64)}
    # Single-segment with 2-byte content size (value stored minus 256).
    single2 = ("single segment two byte " * 20).to_slice.dup
    cases << {name: "single segment fcs2", payload: single2,
              frame: sd_hand_frame(single2, 0x60_u8,
                content_size: single2.size.to_u64)}
    # Non-single-segment content sizes of every field size.
    fcs2 = ("content size two bytes " * 30).to_slice.dup
    cases << {name: "fcs2 did0", payload: fcs2,
              frame: sd_hand_frame(fcs2, 0x40_u8, window_size: 4096_u64,
                content_size: fcs2.size.to_u64)}
    fcs4 = ("content size four bytes payload " * 10).to_slice.dup
    cases << {name: "fcs4 did1 zero checksum", payload: fcs4,
              frame: sd_hand_frame(fcs4, 0x85_u8, window_size: 4096_u64,
                dictionary_id: 0_u32, content_size: fcs4.size.to_u64)}
    fcs8 = bytes_of("content size eight bytes")
    cases << {name: "fcs8 did2 zero", payload: fcs8,
              frame: sd_hand_frame(fcs8, 0xC2_u8, window_size: 1024_u64,
                dictionary_id: 0_u32, content_size: fcs8.size.to_u64)}
    cases << {name: "fcs8 did3 zero checksum", payload: fcs8,
              frame: sd_hand_frame(fcs8, 0xC7_u8, window_size: 2048_u64,
                dictionary_id: 0_u32, content_size: fcs8.size.to_u64)}
    cases.each do |test_case|
      frame = test_case[:frame]
      payload = test_case[:payload]
      assert_equal payload, Zstd.decompress(frame),
        "hand-built frame must decode in Decoder: #{test_case[:name]}"
      # Every two-chunk split of the header, then byte-at-a-time.
      header_size = Zstd.frame_info(frame).header_size
      (0..header_size).each do |split|
        decoder = Zstd::StreamingDecoder.new
        collected = IO::Memory.new
        collected.write(sd_collect(decoder, frame[0, split]))
        assert (decoder.frame_header.nil? || split == header_size),
          "header completed early at split #{split}: #{test_case[:name]}"
        rest_offset = split
        while rest_offset < frame.size
          buffer = Bytes.new(32)
          result = decoder.feed(frame[rest_offset, 1], buffer)
          collected.write(buffer[0, result.output_produced]) \
            if result.output_produced > 0
          rest_offset += result.input_consumed
          flunk "no progress at #{test_case[:name]} split #{split}" \
            if result.input_consumed == 0 && result.output_produced == 0
          if split < header_size && rest_offset == header_size
            assert decoder.frame_header,
              "header missing after completion: #{test_case[:name]}"
          end
        end
        collected.write(streaming_finish(decoder))
        assert_equal payload, collected.to_slice,
          "split #{split}: #{test_case[:name]}"
      end
      # Byte-at-a-time with full field visibility assertions.
      decoder = Zstd::StreamingDecoder.new
      sd_feed_header_bytewise(decoder, frame)
      collected = IO::Memory.new
      collected.write(sd_collect(decoder,
        frame[Zstd.frame_info(frame).header_size,
          frame.size - Zstd.frame_info(frame).header_size]))
      collected.write(streaming_finish(decoder))
      assert_equal payload, collected.to_slice,
        "bytewise fields: #{test_case[:name]}"
    end
  end

  it "exposes encoder frame fields bytewise and per flag combination" do
    combos = [] of NamedTuple(name: String, data: Bytes,
      checksum: Bool, level: Int32)
    combos << {name: "empty checksum", data: Bytes.empty,
               checksum: true, level: 3}
    combos << {name: "empty no checksum", data: Bytes.empty,
               checksum: false, level: 3}
    combos << {name: "small checksum", data: bytes_of("small"),
               checksum: true, level: 3}
    combos << {name: "small no checksum", data: bytes_of("small"),
               checksum: false, level: 1}
    combos << {name: "larger level 19", data: ("level nineteen " * 200).to_slice.dup,
               checksum: true, level: 19}
    combos << {name: "larger no checksum", data: random_bytes(5000, 8001_u64),
               checksum: false, level: 3}
    combos.each do |combo|
      frame = Zstd.compress(combo[:data], level: combo[:level],
        checksum: combo[:checksum])
      decoder = Zstd::StreamingDecoder.new
      sd_feed_header_bytewise(decoder, frame)
      rest = frame[Zstd.frame_info(frame).header_size,
        frame.size - Zstd.frame_info(frame).header_size]
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, rest))
      collected.write(streaming_finish(decoder))
      assert_equal combo[:data], collected.to_slice, combo[:name]
      assert_nil decoder.frame_header,
        "header cleared after frame: #{combo[:name]}"
      assert_nil decoder.frame_info,
        "frame_info cleared after frame: #{combo[:name]}"
      refute decoder.current_frame?,
        "current_frame? cleared after frame: #{combo[:name]}"
    end
  end

  it "splits the magic and descriptor at every offset" do
    frame = Zstd.compress(bytes_of("magic and descriptor splits"))
    header_size = Zstd.frame_info(frame).header_size
    (0..header_size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, frame[0, split]))
      if split < 4
        assert_equal Zstd::StreamingDecoder::ParserState::FrameMagic,
          decoder.parser_state, "state inside magic split #{split}"
      elsif split < header_size
        assert_equal Zstd::StreamingDecoder::ParserState::FrameHeader,
          decoder.parser_state, "state inside header split #{split}"
      end
      collected.write(sd_collect(decoder,
        frame[split, frame.size - split]))
      collected.write(streaming_finish(decoder))
      assert_equal bytes_of("magic and descriptor splits"),
        collected.to_slice, "split #{split}"
    end
  end

  it "reports parser states across block header payload and checksum" do
    payload = bytes_of("parser state transitions payload")
    frame = sd_hand_frame(payload, 0x04_u8, window_size: 4096_u64)
    info = Zstd.frame_info(frame)
    header_size = info.header_size
    checksum_at = frame.size - 4
    decoder = Zstd::StreamingDecoder.new
    assert_equal Zstd::StreamingDecoder::ParserState::FrameMagic,
      decoder.parser_state, "initial state"
    assert_nil decoder.frame_header, "no header initially"
    assert_nil decoder.frame_info, "no frame_info initially"
    assert_nil decoder.current_block_last?, "no block initially"
    (0...header_size).each do |i|
      decoder.feed(frame[i, 1], Bytes.new(16))
    end
    assert decoder.current_frame?, "frame in progress after header"
    assert_equal Zstd::StreamingDecoder::ParserState::BlockHeader,
      decoder.parser_state, "awaiting block header"
    assert_nil decoder.current_block_type, "block header not parsed yet"
    (header_size...(header_size + 2)).each do |i|
      decoder.feed(frame[i, 1], Bytes.new(16))
      assert_equal Zstd::StreamingDecoder::ParserState::BlockHeader,
        decoder.parser_state, "state inside block header at #{i}"
      assert_nil decoder.current_block_size,
        "block visible before its header completes at #{i}"
    end
    decoder.feed(frame[header_size + 2, 1], Bytes.new(16))
    assert_equal Zstd::StreamingDecoder::ParserState::BlockPayload,
      decoder.parser_state, "awaiting block payload"
    assert_equal true, decoder.current_block_last?, "last block"
    assert_equal Zstd::BlockType::RAW, decoder.current_block_type,
      "raw block type"
    assert_equal payload.size.to_u64, decoder.current_block_size,
      "block size"
    collected = IO::Memory.new
    collected.write(sd_collect(decoder,
      frame[header_size + 3, payload.size]))
    assert_equal Zstd::StreamingDecoder::ParserState::Checksum,
      decoder.parser_state, "awaiting checksum"
    assert_nil decoder.current_block_type, "block cleared after payload"
    (checksum_at...(checksum_at + 3)).each do |i|
      decoder.feed(frame[i, 1], Bytes.new(16))
      assert_equal Zstd::StreamingDecoder::ParserState::Checksum,
        decoder.parser_state, "state inside checksum at #{i}"
    end
    collected.write(sd_collect(decoder, frame[checksum_at + 3, 1]))
    assert_equal Zstd::StreamingDecoder::ParserState::FrameMagic,
      decoder.parser_state, "back at frame boundary"
    assert_nil decoder.frame_header, "header cleared at frame end"
    collected.write(streaming_finish(decoder))
    assert_equal payload, collected.to_slice
  end

  it "exposes multi-block headers and resets info at concatenated boundaries" do
    first_data = ("0123456789abcdef" * 8 * 1200).to_slice.dup
    first = Zstd.compress(first_data)
    block_offsets = sd_block_header_offsets(first)
    assert block_offsets.size >= 2, "fixture needs multiple blocks"
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    first_info = Zstd.frame_info(first)
    # Feed to just after the first block header.
    first_start = block_offsets[0]
    collected.write(sd_collect(decoder, first[0, first_start + 3]))
    assert_equal first_info.window_size, decoder.frame_info.try(&.window_size)
    expected = Zstd.read_u24_le(first, first_start)
    assert_equal ((expected >> 1) & 3_u32).to_u8,
      decoder.current_block_type, "first block type"
    assert_equal (expected >> 3).to_u64, decoder.current_block_size,
      "first block size"
    assert_equal false, decoder.current_block_last?, "first block not last"
    # Feed the rest byte-at-a-time; each later block header updates
    # the exposed fields and clears again once its payload is consumed
    # when output drains are interleaved generously.
    offset = first_start + 3
    seen_blocks = 1
    while offset < first.size
      buffer = Bytes.new(8192)
      result = decoder.feed(first[offset, 1], buffer)
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      offset += result.input_consumed
      if seen_blocks < block_offsets.size &&
         offset == block_offsets[seen_blocks] + 3
        value = Zstd.read_u24_le(first, block_offsets[seen_blocks])
        assert_equal ((value >> 1) & 3_u32).to_u8,
          decoder.current_block_type, "block #{seen_blocks} type"
        assert_equal (value >> 3).to_u64, decoder.current_block_size,
          "block #{seen_blocks} size"
        assert_equal ((value & 1_u32) != 0), decoder.current_block_last?,
          "block #{seen_blocks} last flag"
        seen_blocks += 1
      end
    end
    collected.write(sd_collect(decoder, Bytes.empty))
    assert_equal first_data, collected.to_slice, "multi-block payload"
    assert_nil decoder.frame_header, "header cleared between frames"
    assert_nil decoder.frame_info, "frame_info cleared between frames"
    refute decoder.current_frame?, "no current frame between frames"
    refute decoder.finished?, "concatenated stream still open"
    # A second, differently-flagged frame installs its own header.
    second_data = bytes_of("second frame with different flags")
    second = Zstd.compress(second_data, checksum: false)
    second_info = Zstd.frame_info(second)
    refute_equal first_info.content_checksum?, second_info.content_checksum?,
      "fixture flags must differ"
    sd_feed_header_bytewise(decoder, second)
    assert_equal second_info.window_size,
      decoder.frame_info.try(&.window_size), "second frame window"
    assert_equal second_info.content_checksum?,
      decoder.frame_info.try(&.checksum?), "second frame checksum flag"
    rest = second[second_info.header_size,
      second.size - second_info.header_size]
    assert_equal second_data, sd_collect(decoder, rest)
    collected2 = IO::Memory.new
    collected2.write(streaming_finish(decoder))
    assert_equal Bytes.empty, collected2.to_slice
    assert decoder.finished?
  end
end

describe "zstd streaming decoder resumable skippable frames" do
  it "splits skippable size and payload at every offset" do
    payload = bytes_of("skippable payload split at every offset")
    skipped = skippable_frame(payload, 0x05_u8)
    standard = Zstd.compress(bytes_of("standard after skippable"))
    stream = join_frames([skipped, standard, skipped])
    assert_equal bytes_of("standard after skippable"),
      Zstd.decompress(stream)
    (0..stream.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, stream[0, split]))
      if split > 0 && split < 4
        assert_equal Zstd::StreamingDecoder::ParserState::FrameMagic,
          decoder.parser_state, "inside skippable magic split #{split}"
      elsif split >= 4 && split < skipped.size
        expected_state = split < 8 ? Zstd::StreamingDecoder::ParserState::SkippableSize : Zstd::StreamingDecoder::ParserState::SkippablePayload
        assert_equal expected_state, decoder.parser_state,
          "inside skippable frame split #{split}"
      end
      rest_offset = split
      while rest_offset < stream.size
        buffer = Bytes.new(48)
        result = decoder.feed(stream[rest_offset, 1], buffer)
        collected.write(buffer[0, result.output_produced]) \
          if result.output_produced > 0
        rest_offset += result.input_consumed
        flunk "no progress in remainder at split #{split}" \
          if result.input_consumed == 0 && result.output_produced == 0
      end
      collected.write(streaming_finish(decoder))
      assert_equal bytes_of("standard after skippable"),
        collected.to_slice, "split #{split}"
    end
  end

  it "splits an empty skippable frame at every offset within concatenated frames" do
    empty_skip = skippable_frame(Bytes.empty, 0x0F_u8)
    first = Zstd.compress(bytes_of("before empty skip"))
    last = Zstd.compress(bytes_of("after empty skip"))
    stream = join_frames([first, empty_skip, last])
    start = first.size
    (start..(start + empty_skip.size)).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, stream[0, split]))
      collected.write(sd_collect(decoder, stream[split, stream.size - split]))
      collected.write(streaming_finish(decoder))
      assert_equal bytes_of("before empty skipafter empty skip"),
        collected.to_slice, "split #{split}"
    end
  end
end

describe "zstd streaming decoder header error parity" do
  it "raises CorruptionError on reserved descriptor bit at every header split" do
    payload = bytes_of("reserved bit payload")
    frame = sd_hand_frame(payload, 0x28_u8, window_size: 1024_u64,
      content_size: payload.size.to_u64).dup
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    (0..8).each do |split|
      decoder = Zstd::StreamingDecoder.new
      error = assert_raises(Zstd::CorruptionError) do
        collected = IO::Memory.new
        collected.write(sd_collect(decoder, frame[0, split]))
        rest_offset = split
        while rest_offset < frame.size
          buffer = Bytes.new(16)
          result = decoder.feed(frame[rest_offset, 1], buffer)
          collected.write(buffer[0, result.output_produced]) \
            if result.output_produced > 0
          rest_offset += result.input_consumed
          flunk "no progress at split #{split}" \
            if result.input_consumed == 0 && result.output_produced == 0
        end
      end
      assert error.message.to_s.includes?("reserved"),
        "reserved-bit message at split #{split}: #{error.message}"
    end
  end

  it "raises CorruptionError on invalid magic at split offsets" do
    (0..3).each do |split|
      decoder = Zstd::StreamingDecoder.new
      garbage = Bytes.new(8) do |i|
        i < 4 ? [0xDE_u8, 0xAD_u8, 0xBE_u8, 0xEF_u8][i] : i.to_u8
      end
      assert_raises(Zstd::CorruptionError) { Zstd.decompress(garbage) }
      collected = IO::Memory.new
      error = assert_raises(Zstd::CorruptionError) do
        collected.write(sd_collect(decoder, garbage[0, split]))
        collected.write(sd_collect(decoder, garbage[split, garbage.size - split]))
      end
      assert error.message.to_s.includes?("invalid zstd frame magic"),
        "magic message at split #{split}: #{error.message}"
    end
  end

  it "raises UnsupportedError on nonzero dictionary ids at header splits" do
    payloads = [bytes_of("did one payload"), bytes_of("did two payload"),
                bytes_of("did three payload"), bytes_of("did four payload")]
    descriptors = [0x01_u8, 0x02_u8, 0x03_u8, 0x03_u8]
    ids = [0xABu32, 0xBEEFu32, 0xDEADBEEFu32, 1_u32]
    descriptors.each_with_index do |descriptor, index|
      payload = payloads[index]
      frame = sd_hand_frame(payload, descriptor, window_size: 1024_u64,
        dictionary_id: ids[index])
      assert_raises(Zstd::UnsupportedError) { Zstd.decompress(frame) }
      header_size = Zstd.frame_info(frame).header_size
      (0..header_size).each do |split|
        decoder = Zstd::StreamingDecoder.new
        assert_raises(Zstd::UnsupportedError) do
          collected = IO::Memory.new
          collected.write(sd_collect(decoder, frame[0, split]))
          rest_offset = split
          while rest_offset < frame.size
            buffer = Bytes.new(16)
            decoder.feed(frame[rest_offset, 1], buffer)
            rest_offset += 1
          end
        end
      end
      # Byte-at-a-time: raises exactly when the header completes.
      decoder = Zstd::StreamingDecoder.new
      (0...(header_size - 1)).each do |i|
        decoder.feed(frame[i, 1], Bytes.new(16))
        assert_nil decoder.frame_header,
          "header visible before error case #{index}"
      end
      assert_raises(Zstd::UnsupportedError) do
        decoder.feed(frame[header_size - 1, 1], Bytes.new(16))
      end
    end
  end

  it "raises LimitError on oversized window at header splits" do
    payload = bytes_of("oversized window payload")
    frame = sd_hand_frame(payload, 0x00_u8, window_size: 1_u64 << 24)
    assert_raises(Zstd::LimitError) { Zstd.decompress(frame, max_window_size: 1024_u64) }
    header_size = Zstd.frame_info(frame).header_size
    (0..header_size).each do |split|
      decoder = Zstd::StreamingDecoder.new(max_window_size: 1024_u64)
      assert_raises(Zstd::LimitError) do
        collected = IO::Memory.new
        collected.write(sd_collect(decoder, frame[0, split]))
        rest_offset = split
        while rest_offset < frame.size
          decoder.feed(frame[rest_offset, 1], Bytes.new(16))
          rest_offset += 1
        end
      end
    end
    # Byte-at-a-time: raises exactly when the header completes.
    decoder = Zstd::StreamingDecoder.new(max_window_size: 1024_u64)
    (0...(header_size - 1)).each do |i|
      decoder.feed(frame[i, 1], Bytes.new(16))
      assert_nil decoder.frame_header, "header visible before window error"
    end
    assert_raises(Zstd::LimitError) do
      decoder.feed(frame[header_size - 1, 1], Bytes.new(16))
    end
  end

  it "accepts 2^40 declared content size on open prefixes" do
    payload = bytes_of("hi")
    # Reproduction for issue #48: window 1 KiB, 8-byte FCS 2^40,
    # non-final raw block "hi", no max_size budget.
    open_frame = sd_hand_open_frame(payload, 0xC0_u8, content_size: 1_u64 << 40)
    info = Zstd.frame_info(open_frame)
    assert_equal 1_u64 << 40, info.frame_content_size, "2^40 declared FCS"
    assert_equal 1024_u64, info.window_size, "1 KiB declared window"
    # The one-shot decoder still rejects it because its Bytes result
    # requires Int32-sized frames.
    assert_raises(Zstd::LimitError) { Zstd.decompress(open_frame) }
    # Streaming accepts the open prefix and reports OpenEnded.
    bytes, status = sd_decode_open(open_frame, input_chunk: 1, output_size: 1)
    assert_equal payload, bytes, "2^40 open prefix output"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "2^40 open prefix status"
    # Header-only open prefix also ends OpenEnded.
    header_only = open_frame[0, info.header_size]
    bytes2, status2 = sd_decode_open(header_only, input_chunk: 1, output_size: 1)
    assert_equal Bytes.empty, bytes2, "2^40 header-only output"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status2,
      "2^40 header-only status"
    # Strict finish still rejects the open frame as truncated.
    decoder = Zstd::StreamingDecoder.new
    assert_equal payload, sd_collect(decoder, open_frame, 2),
      "fed 2^40 open prefix output"
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(16)) }
    # Actual output beyond max_size raises LimitError incrementally,
    # regardless of the huge declared FCS.
    assert_raises(Zstd::LimitError) do
      sd_decode_open(open_frame, input_chunk: 1, output_size: 1, max_size: 1)
    end
  end

  it "accepts declared content sizes at and above Int64::MAX" do
    payload = bytes_of("hi")
    [Int64::MAX.to_u64, Int64::MAX.to_u64 + 1_u64, UInt64::MAX].each do |fcs|
      open_frame = sd_hand_open_frame(payload, 0xC0_u8, content_size: fcs)
      assert_equal fcs, Zstd.frame_info(open_frame).frame_content_size,
        "wire FCS #{fcs}"
      bytes, status = sd_decode_open(open_frame, input_chunk: 1, output_size: 1)
      assert_equal payload, bytes, "open prefix output for FCS #{fcs}"
      assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
        "open prefix status for FCS #{fcs}"
      # Complete frame whose actual size differs from the huge declared
      # size is a strict CorruptionError (no signed overflow).
      complete = sd_hand_frame(payload, 0xC0_u8, content_size: fcs)
      assert_raises(Zstd::CorruptionError) do
        streaming_decode(complete, input_chunk: 1, output_size: 1)
      end
      # The deferred declared-FCS budget check still raises LimitError
      # in UInt64 arithmetic.
      assert_raises(Zstd::LimitError) do
        streaming_decode(complete, max_size: 16)
      end
    end
  end

  it "defers 2^40 FCS max_size rejection until the final block" do
    payload = bytes_of("oversized content size")
    frame = sd_hand_frame(payload, 0xC0_u8, window_size: 1024_u64,
      content_size: 1_u64 << 40)
    header_size = Zstd.frame_info(frame).header_size
    # Header bytes alone are accepted even with max_size 1024: no
    # LimitError until the final block header arrives.
    decoder = Zstd::StreamingDecoder.new(max_size: 1024)
    decoder.feed(frame[0, header_size], Bytes.new(16))
    assert_equal 1_u64 << 40,
      decoder.frame_header.try(&.frame_content_size),
      "header accepted with 2^40 FCS before final block"
    # Feeding the final block header raises LimitError at every split.
    (0..header_size).each do |split|
      decoder = Zstd::StreamingDecoder.new(max_size: 1024)
      assert_raises(Zstd::LimitError) do
        collected = IO::Memory.new
        collected.write(sd_collect(decoder, frame[0, split]))
        rest_offset = split
        while rest_offset < frame.size
          decoder.feed(frame[rest_offset, 1], Bytes.new(16))
          rest_offset += 1
        end
      end
    end
  end

  it "raises CorruptionError on reserved block type at block header splits" do
    payload = bytes_of("reserved block type payload")
    # Hand-built last block with reserved type 3.
    io = IO::Memory.new
    io.write(sd_le_bytes(Zstd::MAGIC, 4))
    io.write_byte(0x00_u8)
    io.write_byte(0x00_u8)
    bad_header = 1_u32 | (3_u32 << 1) | (payload.size.to_u32 << 3)
    io.write(sd_le_bytes(bad_header, 3))
    io.write(payload)
    frame = io.to_slice.dup
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    header_size = Zstd.frame_info(frame).header_size
    (header_size..(header_size + 3)).each do |split|
      decoder = Zstd::StreamingDecoder.new
      error = assert_raises(Zstd::CorruptionError) do
        collected = IO::Memory.new
        collected.write(sd_collect(decoder, frame[0, split]))
        collected.write(sd_collect(decoder,
          frame[split, frame.size - split]))
      end
      assert error.message.to_s.includes?("reserved"),
        "block type message at split #{split}: #{error.message}"
    end
    # Byte-at-a-time: raises exactly when the third header byte lands.
    decoder = Zstd::StreamingDecoder.new
    (0...(header_size + 2)).each do |i|
      decoder.feed(frame[i, 1], Bytes.new(16))
    end
    assert_raises(Zstd::CorruptionError) do
      decoder.feed(frame[header_size + 2, 1], Bytes.new(16))
    end
  end

  it "raises CorruptionError on oversized block size at block header completion" do
    payload = Bytes.new(64) { 0x61_u8 }
    # Window-size 1 KiB => block_max 1024; declare a 2048-byte raw block.
    io = IO::Memory.new
    io.write(sd_le_bytes(Zstd::MAGIC, 4))
    io.write_byte(0x00_u8)
    io.write_byte(0x00_u8)
    block_header = 1_u32 | (2048_u32 << 3)
    io.write(sd_le_bytes(block_header, 3))
    io.write(payload)
    frame = io.to_slice.dup
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
    header_size = Zstd.frame_info(frame).header_size
    decoder = Zstd::StreamingDecoder.new
    sd_collect(decoder, frame[0, header_size + 2])
    error = assert_raises(Zstd::CorruptionError) do
      decoder.feed(frame[header_size + 2, 1], Bytes.new(16))
    end
    assert error.message.to_s.includes?("block size exceeds"),
      "oversized block message: #{error.message}"
  end

  it "raises same errors for truncated and oversized values at finish" do
    payload = bytes_of("truncation parity payload")
    frame = sd_hand_frame(payload, 0xC7_u8, window_size: 2048_u64,
      dictionary_id: 0_u32, content_size: payload.size.to_u64)
    info = Zstd.frame_info(frame)
    assert info.content_checksum?, "fixture needs checksum"
    [0, 1, 2, 3, 4, 5, 9, info.header_size, frame.size - 4,
     frame.size - 1].uniq.each do |cut|
      assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame[0, cut]) }
      decoder = Zstd::StreamingDecoder.new
      # Feed every available byte, then finish must raise corruption.
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, frame[0, cut]))
      assert_raises(Zstd::CorruptionError) do
        decoder.finish(Bytes.new(64))
      end
    end
    # Oversized values: same error classes as Decoder.
    oversized_window = sd_hand_frame(payload, 0x00_u8,
      window_size: 1_u64 << 24)
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(oversized_window, max_window_size: 1024_u64)
    end
    decoder = Zstd::StreamingDecoder.new(max_window_size: 1024_u64)
    assert_raises(Zstd::LimitError) do
      sd_collect(decoder, oversized_window)
    end
  end
end

describe "zstd streaming decoder resumable block payloads" do
  it "splits raw RLE and compressed block headers and payloads" do
    raw_payload = random_bytes(300, 8002_u64)
    raw_frame = sd_hand_frame(raw_payload, 0x00_u8, window_size: 4096_u64)
    assert_equal raw_payload, Zstd.decompress(raw_frame)
    assert_equal raw_payload, streaming_decode(raw_frame, input_chunk: 1,
      output_size: 7)
    # Split inside the raw block header and payload at every offset.
    header_size = Zstd.frame_info(raw_frame).header_size
    (header_size..raw_frame.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, raw_frame[0, split]))
      collected.write(sd_collect(decoder,
        raw_frame[split, raw_frame.size - split]))
      collected.write(streaming_finish(decoder))
      assert_equal raw_payload, collected.to_slice, "raw split #{split}"
    end
    # RLE block: header declares the repeated length; one payload byte.
    rle_payload = Bytes.new(500) { 0x7A_u8 }
    rle_frame = sd_hand_frame(rle_payload, 0x04_u8, window_size: 4096_u64,
      rle: true)
    assert_equal rle_payload, Zstd.decompress(rle_frame)
    assert_equal rle_payload, streaming_decode(rle_frame, input_chunk: 1,
      output_size: 11)
    rle_offsets = sd_block_header_offsets(rle_frame)
    (rle_offsets[0]..rle_frame.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, rle_frame[0, split]))
      collected.write(sd_collect(decoder,
        rle_frame[split, rle_frame.size - split]))
      collected.write(streaming_finish(decoder))
      assert_equal rle_payload, collected.to_slice, "rle split #{split}"
    end
    # Compressed blocks (encoder output) split at every offset in the
    # first block header region and byte-at-a-time overall.
    compressed_data = ("compressed block payload " * 300).to_slice.dup
    compressed = Zstd.compress(compressed_data, level: 9)
    cinfo = Zstd.frame_info(compressed)
    (cinfo.header_size..(cinfo.header_size + 3)).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, compressed[0, split], 128))
      collected.write(sd_collect(decoder,
        compressed[split, compressed.size - split], 128))
      collected.write(streaming_finish(decoder))
      assert_equal compressed_data, collected.to_slice,
        "compressed split #{split}"
    end
    assert_equal compressed_data,
      streaming_decode(compressed, input_chunk: 1, output_size: 3)
  end

  it "splits checksum bytes at every offset and verifies bytewise" do
    data = ("checksum resume payload " * 40).to_slice.dup
    frame = Zstd.compress(data)
    assert Zstd.frame_info(frame).content_checksum?, "fixture has checksum"
    checksum_at = frame.size - 4
    (checksum_at..frame.size).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, frame[0, split], 128))
      if split < frame.size
        assert decoder.frame_header, "frame still open at split #{split}"
      end
      collected.write(sd_collect(decoder,
        frame[split, frame.size - split], 128))
      assert_nil decoder.frame_header, "frame closed at split #{split}"
      collected.write(streaming_finish(decoder))
      assert_equal data, collected.to_slice, "checksum split #{split}"
    end
    # Corrupted checksum fed byte-at-a-time raises only when the
    # final checksum byte arrives.
    corrupted = frame.dup
    corrupted[frame.size - 1] = (corrupted[frame.size - 1] ^ 0xFF_u8)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, corrupted[0, checksum_at], 128))
    (checksum_at...(frame.size - 1)).each do |i|
      decoder.feed(corrupted[i, 1], Bytes.new(16))
      assert decoder.frame_header, "frame open during checksum at #{i}"
    end
    assert_raises(Zstd::CorruptionError) do
      decoder.feed(corrupted[frame.size - 1, 1], Bytes.new(16))
    end
  end

  it "keeps header fields stable while feeding payload one byte at a time" do
    payload = ("stable header fields " * 60).to_slice.dup
    frame = sd_hand_frame(payload, 0x85_u8, window_size: 4096_u64,
      dictionary_id: 0_u32, content_size: payload.size.to_u64)
    expected = Zstd.frame_info(frame)
    decoder = Zstd::StreamingDecoder.new
    sd_feed_header_bytewise(decoder, frame)
    offset = expected.header_size
    while offset < frame.size
      buffer = Bytes.new(9)
      result = decoder.feed(frame[offset, 1], buffer)
      offset += result.input_consumed
      flunk "no progress at #{offset}" \
        if result.input_consumed == 0 && result.output_produced == 0
      info = decoder.frame_info
      next unless info
      assert_equal expected.window_size, info.window_size,
        "window stable at #{offset}"
      assert_equal expected.frame_content_size, info.content_size,
        "content size stable at #{offset}"
      assert_equal expected.content_checksum?, info.checksum?,
        "checksum flag stable at #{offset}"
    end
    while decoder.pending_output_size > 0
      buffer = Bytes.new(64)
      result = decoder.next_output(buffer)
      flunk "no progress draining stable-fields output" \
             if result.output_produced == 0
    end
    collected = IO::Memory.new
    collected.write(streaming_finish(decoder))
    assert_nil decoder.frame_header, "header cleared after finish"
  end
end

describe "zstd streaming decoder resumable compressed blocks" do
  it "splits every offset of a pure compressed block with Huffman literals" do
    data = sd_entropy_payload("small-alphabet", 6000)
    frame = Zstd.compress(data, level: 19)
    bounds = sd_compressed_section_bounds(frame, 0)
    lit_type = frame[bounds[:block_start] + 3] & 3_u8
    assert lit_type >= 2_u8, "fixture needs Huffman literals, got #{lit_type}"
    assert_equal data, Zstd.decompress(frame), "fixture decodes in Decoder"
    start = Zstd.frame_info(frame).header_size
    (start..frame.size).each do |split|
      sd_decode_at_split(frame, split, data)
    end
  end

  it "splits every offset inside Huffman streams and FSE table descriptions" do
    data = sd_entropy_payload("skewed-words", 9000)
    frame = Zstd.compress(data, level: 9)
    bounds = sd_compressed_section_bounds(frame, 0)
    assert bounds[:seq_tables_end] > bounds[:lit_end],
      "fixture needs FSE table descriptions"
    assert bounds[:lit_end] - bounds[:block_start] > 20,
      "fixture needs a multi-byte Huffman stream"
    # Every split inside the literals (Huffman) stream, the sequence
    # header/table descriptions, and the sequence bitstream.
    (bounds[:block_start]..bounds[:block_end]).each do |split|
      sd_decode_at_split(frame, split, data)
    end
    # Byte-at-a-time input with 1-byte output drains identically.
    assert_equal data, streaming_decode(frame, input_chunk: 1,
      output_size: 1), "byte-at-a-time with 1-byte output"
  end

  it "resumes mid-literal copy and mid-overlapping-match with tiny outputs" do
    data = sd_entropy_payload("overlap", 30_000)
    frame = Zstd.compress(data, level: 19)
    [1, 2, 7].each do |out_size|
      assert_equal data, streaming_decode(frame, input_chunk: 4096,
        output_size: out_size), "output size #{out_size}"
      assert_equal data, streaming_decode(frame, input_chunk: 1,
        output_size: out_size), "byte input, output size #{out_size}"
    end
    # Decompress_chunk with max_output 1 reassembles without loss.
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    while offset < frame.size
      piece = frame[offset, Math.min(997, frame.size - offset)]
      collected.write(decoder.decompress_chunk(piece, max_output: 1))
      offset += piece.size
    end
    collected.write(streaming_finish(decoder))
    assert_equal data, collected.to_slice, "decompress_chunk max_output 1"
    # Empty output buffers interleaved with draining lose nothing.
    decoder2 = Zstd::StreamingDecoder.new
    result = decoder2.feed(frame, Bytes.empty)
    assert_equal 0, result.output_produced, "empty output produces nothing"
    offset2 = result.input_consumed
    collected2 = IO::Memory.new
    loop do
      buffer = Bytes.new(7)
      step = if decoder2.pending_output_size > 0
               decoder2.next_output(buffer)
             elsif offset2 < frame.size
               decoder2.feed(frame[offset2, frame.size - offset2], buffer)
             else
               decoder2.finish(buffer)
             end
      offset2 += step.input_consumed
      collected2.write(buffer[0, step.output_produced]) \
        if step.output_produced > 0
      break if decoder2.finished?
    end
    assert_equal data, collected2.to_slice, "empty-output then drain by 7"
  end

  it "decodes huge-window frames without overflow when max window raised" do
    io = IO::Memory.new
    io.write_bytes(Zstd::MAGIC, IO::ByteFormat::LittleEndian)
    io.write_byte(0x00_u8)
    io.write_byte(0xF8_u8) # window 2^41, above Int32::MAX
    payload = Bytes.new(100) { 0x61_u8 }
    block_header = 1_u32 | (100_u32 << 3)
    io.write(sd_le_bytes(block_header, 3))
    io.write(payload)
    frame = io.to_slice.dup
    assert Zstd.frame_info(frame).window_size > Int32::MAX.to_u64,
      "fixture window exceeds Int32::MAX"
    decoder = Zstd::StreamingDecoder.new(max_window_size: 1_u64 << 42)
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, frame[0, 7], 2))
    collected.write(sd_collect(decoder, frame[7, frame.size - 7], 2))
    collected.write(streaming_finish(decoder))
    assert_equal payload, collected.to_slice, "huge window raw payload"
  end
end

describe "zstd streaming decoder CLI compressed block boundaries" do
  it "splits every offset of a CLI minus19 Huffman and FSE frame" do
    skip "zstd CLI not installed" unless zstd_cli
    data = sd_entropy_payload("skewed-words", 24_000)
    frame = zstd_cli_compress(data, ["-19"])
    bounds = sd_compressed_section_bounds(frame, 0)
    lit_type = frame[bounds[:block_start] + 3] & 3_u8
    assert_equal 2_u8, lit_type, "fixture has expanded Huffman table"
    assert bounds[:seq_tables_end] > bounds[:lit_end],
      "fixture has FSE table descriptions"
    assert_equal data, Zstd.decompress(frame), "fixture decodes in Decoder"
    assert_equal data, zstd_cli_decompress(frame), "fixture decodes in CLI"
    (bounds[:block_start]..bounds[:block_end]).each do |split|
      sd_decode_at_split(frame, split, data)
    end
  end

  it "splits every offset of a CLI frame with a long Huffman literal run" do
    skip "zstd CLI not installed" unless zstd_cli
    data = sd_entropy_payload("small-alphabet", 6000)
    frame = zstd_cli_compress(data, ["-19"])
    bounds = sd_compressed_section_bounds(frame, 0)
    lit_type = frame[bounds[:block_start] + 3] & 3_u8
    assert lit_type >= 2_u8, "fixture needs Huffman literals, got #{lit_type}"
    assert bounds[:lit_end] - bounds[:block_start] > 1000,
      "fixture needs a long Huffman literal section"
    assert_equal data, Zstd.decompress(frame), "fixture decodes in Decoder"
    # Every split inside the first block, draining with 7-byte output.
    (bounds[:block_start]..bounds[:block_end]).each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, frame[0, split], 7))
      collected.write(sd_collect(decoder,
        frame[split, frame.size - split], 7))
      collected.write(streaming_finish(decoder))
      assert_equal data, collected.to_slice, "split #{split}"
    end
    [1, 2, 7].each do |out_size|
      assert_equal data, streaming_decode(frame, input_chunk: 8192,
        output_size: out_size), "output size #{out_size}"
    end
  end

  it "preserves repeat FSE modes and treeless literals across blocks from CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    # 400 KiB over a 10-symbol alphabet: CLI -19 emits repeat FSE
    # modes (mode 3) in the last block; CLI -3 emits treeless Huffman
    # literals (lit_type 3) after the first block. Both reuse tables
    # built in earlier blocks of the same frame.
    data = sd_entropy_payload("small-alphabet", 400_000)
    frame19 = zstd_cli_compress(data, ["-19"])
    assert_equal 4, sd_block_header_offsets(frame19).size,
      "minus19 fixture is multi-block"
    last_bounds = sd_compressed_section_bounds(frame19, 3)
    assert_equal data, Zstd.decompress(frame19), "minus19 decodes in Decoder"
    assert_equal data, streaming_decode(frame19, input_chunk: 8192,
      output_size: 511), "minus19 repeat modes chunked"
    assert_equal data, streaming_decode(frame19, input_chunk: 1,
      output_size: 4099), "minus19 repeat modes byte-at-a-time"
    # Sampled splits inside the repeat-mode block (block 3); every
    # split here would re-decode 400 KiB per offset.
    sampled = [] of Int32
    s = last_bounds[:block_start]
    while s <= last_bounds[:block_end]
      sampled << s
      s += 997
    end
    sampled << last_bounds[:block_end]
    sampled.each do |split|
      sd_decode_at_split(frame19, split, data)
    end
    frame3 = zstd_cli_compress(data, ["-3"])
    blocks3 = sd_block_header_offsets(frame3)
    assert blocks3.size >= 2, "minus3 fixture is multi-block"
    second_pos = blocks3[1]
    assert_equal 3_u8, frame3[second_pos + 3] & 3_u8,
      "minus3 second block uses treeless literals"
    assert_equal data, Zstd.decompress(frame3), "minus3 decodes in Decoder"
    assert_equal data, streaming_decode(frame3, input_chunk: 1,
      output_size: 4099), "minus3 treeless literals byte-at-a-time"
    # Sampled splits inside the treeless second block.
    b2 = sd_compressed_section_bounds(frame3, 1)
    treeless_splits = [] of Int32
    s2 = b2[:block_start]
    while s2 <= b2[:block_end]
      treeless_splits << s2
      s2 += 997
    end
    treeless_splits << b2[:block_end]
    treeless_splits.each do |split|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      collected.write(sd_collect(decoder, frame3[0, split], 13))
      collected.write(sd_collect(decoder,
        frame3[split, frame3.size - split], 13))
      collected.write(streaming_finish(decoder))
      assert_equal data, collected.to_slice, "treeless split #{split}"
    end
  end

  it "resumes overlapping matches from CLI frames with output sizes 1, 2, and 7" do
    skip "zstd CLI not installed" unless zstd_cli
    data = sd_entropy_payload("overlap", 40_000)
    ["-19", "-3"].each do |level|
      frame = zstd_cli_compress(data, [level])
      assert_equal data, Zstd.decompress(frame), "level #{level} Decoder"
      [1, 2, 7].each do |out_size|
        assert_equal data, streaming_decode(frame, input_chunk: 4096,
          output_size: out_size), "level #{level} output #{out_size}"
      end
      # Cross-check the CLI itself accepts the fixture.
      assert_equal data, zstd_cli_decompress(frame), "level #{level} CLI"
    end
  end
end

describe "zstd streaming decoder bounded sliding history" do
  it "streams a 4 MiB frame without retaining more than the window" do
    data = sd_big_payload(4 * 1024 * 1024)
    compressed = Zstd.compress(data, level: 19)
    expected = Zstd.decompress(compressed)
    window = Zstd.frame_info(compressed).window_size
    assert window > 0_u64, "fixture needs a positive window"
    assert_equal data.size.to_u64, expected.size.to_u64,
      "complete-frame size"
    decoder = Zstd::StreamingDecoder.new
    max_history = 0
    saw_trim = false
    observe = ->(d : Zstd::StreamingDecoder) {
      h = d.history_size
      assert_equal h, d.buffered_history_size, "history alias agrees"
      if d.current_frame?
        assert d.history_size.to_u64 <= d.current_window_size,
          "history #{h} exceeds window #{d.current_window_size} " \
          "after #{d.current_frame_decoded} decoded bytes"
      else
        assert_equal 0, h, "history retained between frames"
      end
      max_history = Math.max(max_history, h)
      saw_trim = true if h > 0 && d.current_frame_decoded > d.current_window_size
      # Output/buffer instrumentation: pending is at most one decoded
      # block; buffered compressed input is at most one block plus a
      # header's worth of slack (the caller chunk is drained into the
      # bounded input buffer only as the parser consumes it).
      if d.current_frame?
        assert d.pending_output_size <= Zstd::MAX_BLOCK_SIZE,
          "pending output exceeds one block"
      end
      assert d.buffered_input_size <= Zstd::MAX_BLOCK_SIZE + 32,
        "buffered input #{d.buffered_input_size} exceeds one block plus slack"
      assert d.buffered_input_capacity <= Zstd::MAX_BLOCK_SIZE + 4096,
        "buffered input capacity #{d.buffered_input_capacity} oversized"
    }
    collected = IO::Memory.new
    offset = 0
    while offset < compressed.size
      chunk = compressed[offset, Math.min(65_536, compressed.size - offset)]
      collected.write(sd_collect_observed(decoder, chunk, 4096, &observe))
      offset += chunk.size
    end
    assert((decoder.current_frame? || decoder.frames_completed >= 1),
      "expected an in-progress or completed frame")
    collected.write(sd_finish_observed(decoder, &observe))
    assert_equal data, collected.to_slice, "4 MiB streamed output"
    assert_equal expected, collected.to_slice, "matches complete-frame Decoder"
    assert((saw_trim || window >= data.size.to_u64),
      "history sample past the window (trim observed) or single-segment fixture")
    assert max_history.to_u64 <= window,
      "max retained history #{max_history} exceeds window #{window}"
    assert max_history > 0, "history instrumentation never observed bytes"
    assert_equal 0, decoder.history_size, "history released at frame end"
  end

  it "streams a 4 MiB single-segment frame matching Decoder output" do
    # The encoder emits single-segment frames (window == content size),
    # so the retained-history bound is the content size; streaming must
    # still emit incrementally and agree with the complete-frame decoder.
    data = sd_big_payload(4 * 1024 * 1024)
    compressed = Zstd.compress(data, level: 3)
    info = Zstd.frame_info(compressed)
    assert info.single_segment?, "encoder fixture is single-segment"
    assert_equal info.frame_content_size, info.window_size,
      "single-segment window equals content size"
    decoder = Zstd::StreamingDecoder.new
    max_history = 0
    observe = ->(d : Zstd::StreamingDecoder) {
      if d.current_frame?
        assert d.history_size.to_u64 <= d.current_window_size,
          "history exceeds single-segment window"
        max_history = Math.max(max_history, d.history_size)
      end
    }
    collected = IO::Memory.new
    collected.write(sd_collect_observed(decoder, compressed, 1024, &observe))
    collected.write(sd_finish_observed(decoder, &observe))
    assert_equal data, collected.to_slice, "4 MiB single-segment output"
    assert_equal Zstd.decompress(compressed), collected.to_slice,
      "matches complete-frame Decoder"
    assert max_history > 0, "history observed during single-segment frame"
  end

  it "trims history to a small declared window as it advances" do
    # Hand-built non-single-segment frame: 1 KiB window, 300_000 bytes of
    # raw blocks. History must plateau at the window, not the frame size.
    payload = Bytes.new(300_000) { |i| (((i * 31) + 7) % 256).to_u8 }
    frame = sd_windowed_raw_frame(payload, 1024_u64)
    assert_equal 1024_u64, Zstd.frame_info(frame).window_size,
      "fixture window is 1 KiB"
    decoder = Zstd::StreamingDecoder.new
    max_history = 0
    saw_full_window = false
    observe = ->(d : Zstd::StreamingDecoder) {
      h = d.history_size
      if d.current_frame?
        assert h <= 1024, "history #{h} exceeds 1 KiB window"
        assert_equal 1024_u64, d.current_window_size, "current window"
      end
      max_history = Math.max(max_history, h)
      saw_full_window = true if h == 1024
    }
    collected = IO::Memory.new
    collected.write(sd_collect_observed(decoder, frame, 4096, &observe))
    collected.write(sd_finish_observed(decoder, &observe))
    assert_equal payload, collected.to_slice, "raw small-window output"
    assert_equal 1024, max_history, "history plateaued at the window"
    assert saw_full_window, "history reached the window bound"
    assert_equal 0, decoder.history_size, "history released at frame end"
  end

  it "releases history between concatenated frames" do
    big = bytes_of("a" * 5000)
    frame1 = sd_windowed_raw_frame(big, 2048_u64)
    frame2 = sd_windowed_raw_frame(bytes_of("second frame payload"), 4096_u64)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect_observed(decoder, frame1, 512) do |dec|
      if dec.current_frame?
        assert dec.history_size.to_u64 <= dec.current_window_size,
          "first frame history bounded by its window"
      end
    end)
    # Frame 1 may already be complete (history released) or still
    # draining pending output of its final block.
    assert decoder.history_size.to_u64 <= 2048_u64,
      "first frame history bounded"
    collected.write(sd_collect_observed(decoder, frame2, 512) do |dec|
      if dec.current_frame?
        assert dec.history_size.to_u64 <= dec.current_window_size,
          "second frame history bounded by its own window"
      end
    end)
    collected.write(sd_finish_observed(decoder) do |dec|
      if dec.current_frame?
        assert dec.history_size.to_u64 <= dec.current_window_size,
          "finishing history bounded"
      end
    end)
    assert_equal big + bytes_of("second frame payload"), collected.to_slice,
      "concatenated output"
    assert_equal 0, decoder.history_size, "no history after last frame"
  end

  it "rejects a window larger than max_window_size with LimitError" do
    for_window = sd_hand_frame(bytes_of("window payload"), 0x00_u8,
      window_size: 1_u64 << 20)
    assert_raises(Zstd::LimitError) do
      Zstd.decompress(for_window, max_window_size: 4096_u64)
    end
    decoder = Zstd::StreamingDecoder.new(max_window_size: 4096_u64)
    assert_raises(Zstd::LimitError) do
      decoder.feed(for_window, Bytes.new(16))
    end
    # Byte-at-a-time feeding raises exactly when the header completes.
    decoder2 = Zstd::StreamingDecoder.new(max_window_size: 4096_u64)
    raised_at = -1
    (0...12).each do |i|
      outcome = sd_feed_outcome(decoder2, for_window[i, 1])
      if outcome == :limit
        raised_at = i
        break
      end
    end
    assert raised_at >= 0, "oversized window rejected byte-at-a-time"
    assert_equal 0, decoder2.history_size, "no history retained on reject"
  end

  it "bounds huge declared windows without preallocating them" do
    # 2^41 window (above Int32::MAX) with a tiny frame: accepted when
    # max_window_size is raised, retained history is only the decoded
    # bytes, and the default 128 MiB cap rejects the same header.
    payload = Bytes.new(100) { 0x61_u8 }
    frame = sd_hand_frame(payload, 0x00_u8, window_size: 1_u64 << 41)
    assert Zstd.frame_info(frame).window_size > Int32::MAX.to_u64,
      "fixture window exceeds Int32::MAX"
    default_decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::LimitError) do
      default_decoder.feed(frame, Bytes.new(16))
    end
    decoder = Zstd::StreamingDecoder.new(max_window_size: 1_u64 << 42)
    collected = IO::Memory.new
    max_history = 0
    observe = ->(d : Zstd::StreamingDecoder) {
      if d.current_frame?
        assert_equal 1_u64 << 41, d.current_window_size, "huge window"
        assert d.history_size.to_u64 <= d.current_window_size,
          "history bounded by huge window"
        # No pre-allocation: retained history tracks decoded bytes only.
        assert_equal d.current_frame_decoded.to_i32 < 100 ? d.history_size : 100,
          d.history_size, "history tracks decoded bytes, not the window"
      end
      max_history = Math.max(max_history, d.history_size)
    }
    collected.write(sd_collect_observed(decoder, frame, 16, &observe))
    collected.write(sd_finish_observed(decoder, &observe))
    assert_equal payload, collected.to_slice, "huge-window payload"
    assert max_history <= 100, "huge window not preallocated as history"
  end

  it "decodes offset 1 matches and RLE blocks across tiny chunks" do
    # RLE blocks (encoder) plus runs via compressed offset-1 matches:
    # alternating 1 KiB runs force offset-1 extension matches after the
    # first byte of each run.
    io = IO::Memory.new
    300.times do
      io.write(Bytes.new(1000) { 0x61_u8 })
      io.write(Bytes.new(1000) { 0x62_u8 })
    end
    runs = io.to_slice.dup
    [1, 3].each do |out_size|
      enc = Zstd.compress(runs, level: 19)
      assert_equal runs, Zstd.decompress(enc), "Decoder fixture out=#{out_size}"
      assert_equal runs,
        streaming_decode(enc, input_chunk: 4096, output_size: out_size),
        "offset-1 runs output=#{out_size}"
    end
    pure = Bytes.new(300_000) { 0x5A_u8 }
    enc = Zstd.compress(pure)
    assert_equal pure, streaming_decode(enc, input_chunk: 7, output_size: 5),
      "pure RLE run byte-at-a-time"
    # Hand-built RLE block frame (block size 50_000 < window).
    rle_frame = sd_hand_frame(Bytes.new(50_000) { 0x41_u8 }, 0x00_u8,
      window_size: 65_536_u64, rle: true)
    assert_equal Bytes.new(50_000) { 0x41_u8 },
      streaming_decode(rle_frame, input_chunk: 1, output_size: 3),
      "hand-built RLE frame"
  end

  it "decodes overlapping matches with tiny outputs" do
    overlap = sd_entropy_payload("overlap", 120_000)
    [1, 2, 7, 97].each do |out_size|
      enc = Zstd.compress(overlap, level: 19)
      assert_equal overlap,
        streaming_decode(enc, input_chunk: 8192, output_size: out_size),
        "overlap output=#{out_size}"
    end
    # Pattern whose matches overlap their own period (offset 3, len >> 3).
    pattern = ("abc" * 40_000).to_slice.dup
    enc = Zstd.compress(pattern, level: 19)
    assert_equal pattern, streaming_decode(enc, input_chunk: 13,
      output_size: 5), "period-3 overlap"
    assert_equal pattern, Zstd.decompress(enc), "Decoder period-3 overlap"
  end

  it "decodes match offsets larger than the output chunk" do
    words = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta",
             "theta", "lambda", "sigma", "omega", "crystal", "zstd",
             "stream", "window", "history", "match", "bounded"]
    rng = Random.new(99_u64)
    chunk = ->(n : Int32) {
      o = IO::Memory.new
      while o.size < n
        o.write(words[rng.rand(words.size)].to_slice)
        o.write_byte(32_u8)
      end
      o.to_slice[0, n].dup
    }
    a = chunk.call(60_000)
    filler = chunk.call(60_000)
    io = IO::Memory.new
    io.write(a)
    io.write(filler)
    io.write(a)
    data = io.to_slice.dup
    [3, 19].each do |level|
      enc = Zstd.compress(data, level: level)
      assert_equal data, Zstd.decompress(enc), "level #{level} Decoder"
      [7, 97, 1024].each do |out_size|
        assert_equal data,
          streaming_decode(enc, input_chunk: 4096, output_size: out_size),
          "large offset level=#{level} output=#{out_size}"
      end
    end
    # Offset ~120 KiB: larger than any single output chunk above and
    # spanning the 1 KiB/64 KiB windows, via CLI when available.
    skip "zstd CLI not installed" unless zstd_cli
    frame = zstd_cli_compress(data, ["-19"])
    assert_equal data, Zstd.decompress(frame), "CLI Decoder"
    assert_equal data,
      streaming_decode(frame, input_chunk: 4096, output_size: 97),
      "CLI large-offset matches"
  end

  it "keeps frame-content-size validation independent of retained history" do
    # Small declared window, larger content: FCS counting must keep
    # working after history has been trimmed past the window.
    payload = Bytes.new(200_000) { |i| (((i * 17) + 3) % 256).to_u8 }
    good = sd_fcs4_frame(payload, 4096_u64, 200_000_u64)
    assert_equal payload,
      streaming_decode(good, input_chunk: 8192, output_size: 1024),
      "FCS within small window"
    # Declared content size larger than the actual frame: rejected at
    # frame end even though history was trimmed to the window.
    short = sd_fcs4_frame(payload, 4096_u64, 200_001_u64)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(short, input_chunk: 8192, output_size: 1024)
    end
    # Declared content size smaller than the actual frame: rejected as
    # soon as decoding would exceed it.
    over = sd_fcs4_frame(payload, 4096_u64, 199_999_u64)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(over, input_chunk: 8192, output_size: 1024)
    end
  end
end

describe "zstd streaming decoder circular history regression" do
  it "decodes multi-block compressed frames across many small windows" do
    block = Bytes.new(900) { |i| (((i * 37) + 11) % 251).to_u8 }
    io = IO::Memory.new
    while io.size < 260_000
      io.write(block)
      io.write(block)
      io.write(("abc" * 40).to_slice)
    end
    data = io.to_slice[0, 260_000].dup
    encoder = Zstd::StreamingEncoder.new(level: 9, window_size: 1024_u64)
    output = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), output, chunk_size: 4096)
    frame = output.to_slice.dup
    assert_equal 1024_u64, Zstd.frame_info(frame).window_size,
      "fixture window is 1 KiB"
    assert(sd_block_header_offsets(frame).size >= 2,
      "fixture spans multiple blocks")
    assert_equal data, Zstd.decompress(frame),
      "one-shot decoder agrees on fixture"
    [97, 4096].each do |out_size|
      decoder = Zstd::StreamingDecoder.new
      max_history = 0
      observe = ->(d : Zstd::StreamingDecoder) {
        if d.current_frame?
          assert_equal 1024_u64, d.current_window_size, "current window"
          assert d.history_size <= 1024,
            "history #{d.history_size} exceeds 1 KiB window"
          max_history = Math.max(max_history, d.history_size)
        end
      }
      collected = IO::Memory.new
      collected.write(sd_collect_observed(decoder, frame, out_size, &observe))
      collected.write(sd_finish_observed(decoder, &observe))
      assert_equal data, collected.to_slice,
        "multi-block compressed output=#{out_size}"
      assert_equal 1024, max_history,
        "history plateaued at the 1 KiB window"
      assert_equal 0, decoder.history_size, "history released at frame end"
    end
  end

  it "streams raw blocks across many windows with full-window history" do
    window = 512_u64 * 1024_u64
    payload = Bytes.new(1_300_000) { |i| (((i * 29) + 5) % 256).to_u8 }
    frame = sd_windowed_raw_frame(payload, window)
    assert_equal window, Zstd.frame_info(frame).window_size,
      "fixture window is 512 KiB"
    decoder = Zstd::StreamingDecoder.new
    max_history = 0
    saw_plateau = false
    observe = ->(d : Zstd::StreamingDecoder) {
      if d.current_frame?
        assert d.history_size.to_u64 <= window,
          "history #{d.history_size} exceeds window #{window}"
        max_history = Math.max(max_history, d.history_size)
        saw_plateau = true if d.history_size == window.to_i32
      end
    }
    collected = IO::Memory.new
    collected.write(sd_collect_observed(decoder, frame, 4096, &observe))
    collected.write(sd_finish_observed(decoder, &observe))
    assert_equal payload, collected.to_slice, "raw multi-window output"
    assert_equal window.to_i32, max_history,
      "history plateaued at the 512 KiB window"
    assert saw_plateau, "observed full window history"
    assert_equal 0, decoder.history_size, "history released at frame end"
  end
end

describe "zstd streaming decoder open stream end" do
  it "accepts two flushed encoder blocks with no final block via end_input" do
    first = ("flush boundary open stream first part " * 40).to_slice.dup
    second = ("second flushed part with matches " * 40).to_slice.dup
    expected = first + second
    open_frame = sd_encoder_open_frame([first, second])
    # Sanity: the encoder really left the frame unterminated, and the
    # strict finish still rejects it.
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, open_frame, 128))
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(64)) }
    refute decoder.finished?, "rejected strict finish must not mark finished"
    refute decoder.open_ended?, "rejected strict finish must not mark open-ended"
    # The open-end API accepts the very same flushed stream.
    collected.write(sd_end_input_collect(decoder, 128))
    assert_equal expected, collected.to_slice, "two flushed blocks"
    assert decoder.finished?, "open end must mark finished"
    assert decoder.open_ended?, "open end at flush boundary must be open-ended"
  end

  it "accepts flush-only encoder output with no close call" do
    first = ("flush only first chunk " * 50).to_slice.dup
    second = ("flush only second chunk " * 50).to_slice.dup
    open_frame = sd_encoder_open_frame([first, second], close: false)
    bytes, status = sd_decode_open(open_frame, input_chunk: 7, output_size: 17)
    assert_equal first + second, bytes, "flush-only output"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "flush-only status"
  end

  it "accepts header-only and empty-block open frames at end_input" do
    # Header only: magic + descriptor + window descriptor, no blocks.
    header_only = Zstd.compress(Bytes.empty)[0, 6]
    decoder = Zstd::StreamingDecoder.new
    decoder.feed(header_only, Bytes.new(16))
    assert_equal Zstd::StreamingDecoder::ParserState::BlockHeader,
      decoder.parser_state, "header-only parser state"
    result = decoder.end_input(Bytes.new(16))
    assert result.open_ended?, "header-only open end"
    assert decoder.finished?, "header-only finished"
    assert decoder.open_ended?, "header-only open-ended"
    # One empty non-final raw block (from an open hand-built frame).
    empty_block = sd_hand_open_frame(Bytes.empty, 0x00_u8)
    bytes, status = sd_decode_open(empty_block)
    assert_equal Bytes.empty, bytes, "empty non-final block output"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "empty non-final block status"
  end

  it "rejects end mid-frame-header with end_input" do
    compressed = Zstd.compress(bytes_of("header truncation payload"))
    header_size = Zstd.frame_info(compressed).header_size
    decoder = Zstd::StreamingDecoder.new
    # All but the last frame-header byte.
    decoder.feed(compressed[0, header_size - 1], Bytes.new(16))
    assert_raises(Zstd::CorruptionError) { decoder.end_input(Bytes.new(16)) }
    refute decoder.finished?, "mid-header rejection must not finish"
  end

  it "rejects end with partial block header bytes with end_input" do
    open_frame = sd_encoder_open_frame([("partial block header payload " * 20).to_slice.dup])
    first_payload = 3 + Math.min(open_frame.size - 3, 10)
    _ = first_payload
    # Cut the open frame inside its first block header (1-2 bytes).
    header_size = Zstd.frame_info(open_frame).header_size
    decoder = Zstd::StreamingDecoder.new
    decoder.feed(open_frame[0, header_size + 2], Bytes.new(16))
    assert_equal Zstd::StreamingDecoder::ParserState::BlockHeader,
      decoder.parser_state, "partial block header state"
    assert_raises(Zstd::CorruptionError) { decoder.end_input(Bytes.new(16)) }
    # Also after a complete flushed block, 1 stray header byte rejects.
    decoder2 = Zstd::StreamingDecoder.new
    sd_collect(decoder2, open_frame, 64)
    decoder2.feed(Bytes.new(1) { |i| (0x10 + i).to_u8 }, Bytes.new(16))
    assert_raises(Zstd::CorruptionError) { decoder2.end_input(Bytes.new(16)) }
  end

  it "rejects end mid-block payload with end_input" do
    payload = ("mid block payload truncation " * 100).to_slice.dup
    open_frame = sd_encoder_open_frame([payload])
    header_size = Zstd.frame_info(open_frame).header_size
    cut = header_size + 3 + 2
    decoder = Zstd::StreamingDecoder.new
    assert cut < open_frame.size, "cut must land inside the block payload"
    decoder.feed(open_frame[0, cut], Bytes.new(64))
    assert_equal Zstd::StreamingDecoder::ParserState::BlockPayload,
      decoder.parser_state, "mid-block parser state"
    assert_raises(Zstd::CorruptionError) { decoder.end_input(Bytes.new(64)) }
    # Strict finish rejects the same truncation too.
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(64)) }
  end

  it "rejects a complete non-final block whose bitstream is malformed" do
    data = ("malformed flushed compressed block payload " * 120).to_slice.dup
    open_frame = sd_encoder_open_frame([data], close: false)
    bounds = sd_compressed_section_bounds(open_frame, 0)
    # Zeroing the tail of the compressed payload (inside the backward
    # sequence bitstream) keeps the block size/flags intact, so the
    # failure is an incomplete/malformed bitstream inside a block
    # whose header claims a complete payload -- corruption, not a
    # flushed boundary.
    assert bounds[:block_end] - 1 > bounds[:seq_tables_end],
      "fixture must leave a sequence-bitstream byte past the FSE tables " \
      "(block_end=#{bounds[:block_end]} seq_tables_end=#{bounds[:seq_tables_end]})"
    corrupted = open_frame.dup
    tail = bounds[:block_end] - 1
    corrupted[tail] = 0_u8
    if corrupted[tail - 1] != 0_u8
      corrupted[tail - 1] = 0_u8
    end
    assert_raises(Zstd::CorruptionError) do
      sd_decode_open(corrupted, output_size: 128)
    end
  end

  it "still rejects a truncated compressed payload presented as complete" do
    # Block header declares N payload bytes but the bitstream inside
    # is cut short: shrink the payload in the block header and keep
    # only that many bytes, so exactly the declared (but internally
    # truncated) payload arrives.
    payload = ("declared complete but internally cut " * 100).to_slice.dup
    open_frame = sd_encoder_open_frame([payload], close: false)
    header_size = Zstd.frame_info(open_frame).header_size
    value = Zstd.read_u24_le(open_frame, header_size)
    block_size = (value >> 3).to_i32
    assert block_size > 16, "fixture needs a multi-byte compressed block"
    truncated_size = block_size - 8
    truncated_header = (value & 0x7_u32) | (truncated_size.to_u32 << 3)
    broken = IO::Memory.new
    broken.write(open_frame[0, header_size])
    broken.write(sd_le_bytes(truncated_header, 3))
    broken.write(open_frame[header_size + 3, truncated_size])
    assert_raises(Zstd::CorruptionError) do
      sd_decode_open(broken.to_slice, output_size: 128)
    end
  end

  it "validates checksum and FCS after a complete final block via end_input" do
    data = ("final block validation payload " * 100).to_slice.dup
    compressed = Zstd.compress(data)
    # Corrupt the content checksum: end_input must not wave it through.
    corrupted = compressed.dup
    last = corrupted.size - 1
    corrupted[last] = (corrupted[last] ^ 0xFF_u8)
    decoder = Zstd::StreamingDecoder.new
    assert_raises(Zstd::CorruptionError) do
      sd_collect(decoder, corrupted, 128)
      sd_end_input_collect(decoder, 128)
    end
    # Clean complete frame: end_input reports FrameComplete, not open.
    bytes, status = sd_decode_open(compressed, output_size: 128)
    assert_equal data, bytes, "complete final block via end_input"
    assert_equal Zstd::StreamingDecoder::Status::FrameComplete, status,
      "complete final block status"
    # Partial checksum after a final block is still truncation.
    partial = Zstd.compress(data)
    decoder2 = Zstd::StreamingDecoder.new
    sd_collect(decoder2, partial[0, partial.size - 2], 128)
    assert_raises(Zstd::CorruptionError) { decoder2.end_input(Bytes.new(64)) }
    assert_raises(Zstd::CorruptionError) { decoder2.finish(Bytes.new(64)) }
  end

  it "accepts open end when checksum flag set but no final block sent" do
    first = ("checksum flagged open first " * 60).to_slice.dup
    second = ("checksum flagged open second " * 60).to_slice.dup
    open_frame = sd_encoder_open_frame([first, second], checksum: true)
    info = Zstd.frame_info(open_frame)
    assert info.content_checksum?, "fixture must set the checksum flag"
    bytes, status = sd_decode_open(open_frame, output_size: 128)
    assert_equal first + second, bytes, "checksum-flagged open frame"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "checksum-flagged open status"
    # Hand-built variant: checksum flag, non-final raw block, and
    # deliberately no checksum bytes.
    hand = sd_hand_open_frame(bytes_of("hand checksum flagged open"), 0x04_u8)
    bytes2, status2 = sd_decode_open(hand)
    assert_equal bytes_of("hand checksum flagged open"), bytes2,
      "hand-built checksum-flagged open frame"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status2,
      "hand-built open status"
  end

  it "does not enforce declared FCS on open end but enforces it on final block" do
    payload = bytes_of("declared larger than flushed payload here")
    # FCS declares more than the flushed payload: open end accepts the
    # prefix (documented behavior), strict finish rejects it.
    open_frame = sd_hand_open_frame(payload, 0x80_u8,
      content_size: (payload.size + 100).to_u64)
    bytes, status = sd_decode_open(open_frame)
    assert_equal payload, bytes, "open end with larger declared FCS"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "larger declared FCS open status"
    decoder = Zstd::StreamingDecoder.new
    sd_collect(decoder, open_frame, 64)
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(64)) }
    # Declared FCS smaller than decoded data is corruption as soon as
    # it is exceeded, even in an open frame.
    over = sd_hand_open_frame(payload, 0x80_u8,
      content_size: (payload.size - 1).to_u64)
    assert_raises(Zstd::CorruptionError) { sd_decode_open(over) }
    # A complete final block with a mismatched FCS is rejected by
    # both finish and end_input.
    finished = sd_hand_frame(payload, 0x80_u8,
      content_size: (payload.size + 5).to_u64)
    assert_raises(Zstd::CorruptionError) { sd_decode_open(finished) }
  end

  it "rejects empty input and partial magic or skippable frames at end_input" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::StreamingDecoder.new.end_input(Bytes.new(8))
    end
    decoder = Zstd::StreamingDecoder.new
    decoder.feed(Bytes.new(2) { |i| [0x28_u8, 0xB5_u8][i] }, Bytes.new(8))
    assert_raises(Zstd::CorruptionError) { decoder.end_input(Bytes.new(8)) }
    skip_frame = skippable_frame(bytes_of("skip me please"))
    decoder2 = Zstd::StreamingDecoder.new
    decoder2.feed(skip_frame[0, skip_frame.size - 3], Bytes.new(8))
    assert_raises(Zstd::CorruptionError) { decoder2.end_input(Bytes.new(8)) }
    # A complete skippable-only stream ends as FrameComplete.
    bytes, status = sd_decode_open(skip_frame)
    assert_equal Bytes.empty, bytes, "skippable-only output"
    assert_equal Zstd::StreamingDecoder::Status::FrameComplete, status,
      "skippable-only status"
  end

  it "drains pending output across small buffers before opening the end" do
    payload = ("tiny drain open stream payload " * 200).to_slice.dup
    open_frame = sd_encoder_open_frame([payload], close: false)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, open_frame, 3))
    # Pending decoded output may remain; end_input must drain it over
    # repeated tiny buffers and only then report OpenEnded.
    statuses = [] of Zstd::StreamingDecoder::Status
    loop do
      before = decoder.pending_output_size
      result = decoder.end_input(Bytes.new(3))
      statuses << result.status
      _ = before
      break if decoder.finished?
      flunk "end_input made no progress" if result.output_produced == 0 &&
                                            decoder.pending_output_size == 0
    end
    assert statuses.all? { |status| status.output_full? || status.open_ended? },
      "intermediate statuses must be OutputFull, got #{statuses}"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, statuses.last,
      "final tiny-drain status"
    assert decoder.open_ended?, "tiny-drain open-ended"
    # Full byte-exact check with a collecting tiny drain on a fresh
    # decoder (the loop above only exercised the status sequence).
    decoder2 = Zstd::StreamingDecoder.new
    collected2 = IO::Memory.new
    collected2.write(sd_collect(decoder2, open_frame, 3))
    collected2.write(sd_end_input_collect(decoder2, 3))
    assert_equal payload, collected2.to_slice, "tiny drain bytes"
  end

  it "aliases close to end_input for open streams" do
    first = ("close alias first part " * 50).to_slice.dup
    second = ("close alias second part " * 50).to_slice.dup
    open_frame = sd_encoder_open_frame([first, second])
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, open_frame, 97))
    collected.write(sd_end_input_collect(decoder, 97, use_close: true))
    assert_equal first + second, collected.to_slice, "close alias bytes"
    assert decoder.finished?, "close alias finished"
    assert decoder.open_ended?, "close alias open-ended"
    # Mid-block close is still corruption.
    cut = Zstd.frame_info(open_frame).header_size + 5
    decoder2 = Zstd::StreamingDecoder.new
    decoder2.feed(open_frame[0, cut], Bytes.new(32))
    assert_raises(Zstd::CorruptionError) { decoder2.close(Bytes.new(32)) }
  end

  it "rejects feeding after open end and supports reuse after reset" do
    first = ("reuse after open end payload " * 40).to_slice.dup
    open_frame = sd_encoder_open_frame([first], close: false)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    collected.write(sd_collect(decoder, open_frame, 64))
    collected.write(sd_end_input_collect(decoder, 64))
    assert_equal first, collected.to_slice, "first open stream"
    assert decoder.finished?, "finished after open end"
    assert decoder.open_ended?, "open-ended after open end"
    assert_raises(Zstd::Error) { decoder.feed(open_frame, Bytes.new(64)) }
    assert_raises(Zstd::Error) { decoder.next_output(Bytes.new(64)) }
    # Re-ending a finished open stream is a no-op status echo.
    echo = decoder.end_input(Bytes.new(64))
    assert echo.open_ended?, "repeated end_input echoes OpenEnded"
    assert_equal 0, echo.output_produced, "repeated end_input produces nothing"
    decoder.reset
    refute decoder.finished?, "reset clears finished"
    refute decoder.open_ended?, "reset clears open-ended"
    assert_equal 0, decoder.frames_completed, "reset clears frame count"
    # Reused decoder decodes a complete frame strictly.
    data = bytes_of("second life complete frame payload")
    assert_equal data, streaming_via(decoder, Zstd.compress(data)),
      "reused decoder complete frame"
    # And accepts another open stream.
    decoder.reset
    second = ("second open stream after reset " * 40).to_slice.dup
    open2 = sd_encoder_open_frame([second], close: false)
    collected2 = IO::Memory.new
    collected2.write(sd_collect(decoder, open2, 64))
    collected2.write(sd_end_input_collect(decoder, 64))
    assert_equal second, collected2.to_slice,
      "reused decoder open stream"
  end

  it "keeps strict finish rejecting open streams while end_input accepts" do
    payload = ("strict versus open payload " * 60).to_slice.dup
    open_frame = sd_encoder_open_frame([payload], close: false)
    decoder = Zstd::StreamingDecoder.new
    sd_collect(decoder, open_frame, 128)
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(64)) }
    result = decoder.end_input(Bytes.new(64))
    assert result.open_ended?, "end_input after rejected finish"
    assert decoder.finished?, "finished via end_input"
  end

  it "accepts open prefixes with declared FCS above max_size" do
    payload = bytes_of("0123456789")
    # Declared FCS 100 exceeds max_size 16, but only 10 bytes are ever
    # emitted by the flushed non-final block: the open prefix is valid.
    open_frame = sd_hand_open_frame(payload, 0x80_u8,
      content_size: 100_u64)
    bytes, status = sd_decode_open(open_frame, input_chunk: 1, output_size: 3,
      max_size: 16)
    assert_equal payload, bytes, "open prefix bytes with FCS above max_size"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "open prefix status with FCS above max_size"
    # Header-only open frame declaring FCS 100 also ends OpenEnded.
    header_only = open_frame[0, Zstd.frame_info(open_frame).header_size]
    bytes2, status2 = sd_decode_open(header_only, max_size: 16)
    assert_equal Bytes.empty, bytes2, "header-only open prefix output"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status2,
      "header-only open prefix status"
    # Strict finish still rejects the open frame as truncated.
    decoder = Zstd::StreamingDecoder.new(max_size: 16)
    assert_equal payload, sd_collect(decoder, open_frame, 4),
      "fed open prefix output"
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(16)) }
  end

  it "accepts open prefixes with declared FCS below max_size" do
    payload = bytes_of("0123456789")
    # Declared FCS 12 is below max_size 16 and >= emitted 10 bytes.
    open_frame = sd_hand_open_frame(payload, 0x80_u8,
      content_size: 12_u64)
    bytes, status = sd_decode_open(open_frame, input_chunk: 1, output_size: 3,
      max_size: 16)
    assert_equal payload, bytes, "open prefix bytes with FCS below max_size"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "open prefix status with FCS below max_size"
    # Emitting past a declared FCS below the cap is corruption, even open.
    over_fcs = sd_hand_open_frame(payload, 0x80_u8,
      content_size: 8_u64)
    assert_raises(Zstd::CorruptionError) do
      sd_decode_open(over_fcs, max_size: 16)
    end
    # Emitting past the max_size cap raises LimitError incrementally,
    # even when the declared FCS is above the cap.
    too_much = sd_hand_open_frame(bytes_of("0123456789abcdefg"), 0x80_u8,
      content_size: 100_u64)
    assert_raises(Zstd::LimitError) do
      sd_decode_open(too_much, input_chunk: 1, output_size: 3, max_size: 16)
    end
  end

  it "rejects declared FCS above max_size once the final block arrives" do
    payload = bytes_of("0123456789")
    # Complete frames with declared FCS above budget still raise
    # LimitError, as at final block header, before payload mismatch.
    finished_over = sd_hand_frame(payload, 0x80_u8, content_size: 100_u64)
    assert_raises(Zstd::LimitError) do
      streaming_decode(finished_over, max_size: 16)
    end
    decoder = Zstd::StreamingDecoder.new(max_size: 16)
    header_size = Zstd.frame_info(finished_over).header_size
    # Header + final block header (3 bytes) is enough to reject.
    assert_raises(Zstd::LimitError) do
      decoder.feed(finished_over[0, header_size + 3], Bytes.new(16))
    end
    # Declared FCS below the cap on a complete frame succeeds, and an
    # in-budget FCS mismatch is still CorruptionError.
    finished_ok = sd_hand_frame(payload, 0x80_u8,
      content_size: payload.size.to_u64)
    assert_equal payload, streaming_decode(finished_ok, max_size: 16),
      "complete frame declared FCS below max_size"
    finished_mismatch = sd_hand_frame(payload, 0x80_u8,
      content_size: (payload.size + 2).to_u64)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(finished_mismatch, max_size: 16)
    end
  end

  it "carries remaining max_size budget across concatenated frames" do
    first_payload = bytes_of("0123456789")
    first = sd_hand_frame(first_payload, 0x80_u8,
      content_size: first_payload.size.to_u64)
    # After 10 bytes decoded, 6 bytes of a max_size 16 budget remain.
    second_open = sd_hand_open_frame(bytes_of("abcdef"), 0x80_u8,
      content_size: 100_u64)
    bytes, status = sd_decode_open(join_frames([first, second_open]),
      input_chunk: 1, output_size: 4, max_size: 16)
    assert_equal first_payload + bytes_of("abcdef"), bytes,
      "concatenated open frame within remaining budget"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "concatenated open status"
    # The same open second frame with 7 actual bytes exceeds remaining 6
    # budget even though declared FCS is far above it.
    second_too_big = sd_hand_open_frame(bytes_of("abcdefg"), 0x80_u8,
      content_size: 100_u64)
    assert_raises(Zstd::LimitError) do
      sd_decode_open(join_frames([first, second_too_big]),
        input_chunk: 1, output_size: 4, max_size: 16)
    end
    # Concatenated complete frames: second within remaining budget works;
    # second with declared FCS above remaining budget raises LimitError.
    second_ok = sd_hand_frame(bytes_of("abcdef"), 0x80_u8,
      content_size: 6_u64)
    assert_equal first_payload + bytes_of("abcdef"),
      streaming_decode(join_frames([first, second_ok]), input_chunk: 5,
        output_size: 3, max_size: 16),
      "concatenated complete frames within cumulative budget"
    second_over = sd_hand_frame(bytes_of("abc"), 0x80_u8,
      content_size: 7_u64)
    assert_raises(Zstd::LimitError) do
      streaming_decode(join_frames([first, second_over]), input_chunk: 5,
        output_size: 3, max_size: 16)
    end
  end
end

# Issue #13: incremental XXH64 state vs one-shot digest, checksum
# verification/reset, verify_checksum opt-out, FCS checks, open ends.
module StreamingDecoderChecksumHelpers
  # Low 32 bits of the one-shot XXH64 digest, as stored on the wire.
  def sd13_low32(data : Bytes) : UInt32
    (Zstd::XXH64.digest(data) & 0xFFFFFFFF_u64).to_u32
  end

  def sd13_le32(data : Bytes, offset : Int32) : UInt32
    Zstd.read_u32_le(data, offset)
  end

  # Corrupts the last byte of a frame assumed to end with a 4-byte
  # content checksum (flipping 0xFF always changes the stored value).
  def sd13_corrupt_tail(frame : Bytes) : Bytes
    corrupted = frame.dup
    last = corrupted.size - 1
    corrupted[last] = (corrupted[last] ^ 0xFF_u8)
    corrupted
  end

  # Feeds `data` to a fresh StreamingEncoder in `input_chunk` pieces
  # (small output buffers) and finishes the frame, returning the
  # compressed bytes. Used to check the encoder's incremental
  # checksum tail against one-shot XXH64.digest.
  def sd13_streaming_finish_frame(data : Bytes, input_chunk : Int32) : Bytes
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      piece = data[offset, Math.min(input_chunk, data.size - offset)]
      piece_offset = 0
      while piece_offset < piece.size
        buffer = Bytes.new(97)
        result = encoder.feed(piece[piece_offset,
          piece.size - piece_offset], buffer)
        collected.write(buffer[0, result.output_written]) \
          if result.output_written > 0
        piece_offset += result.input_consumed
        if result.input_consumed == 0 && result.output_written == 0
          flunk "encoder made no progress at #{offset}"
        end
      end
      offset += piece.size
    end
    loop do
      buffer = Bytes.new(97)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) \
        if result.output_written > 0
      break unless result.needs_more_output?
      flunk "encoder made no progress finishing" \
             if result.output_written == 0
    end
    collected.to_slice.dup
  end

  # Finishes one frame on an already-used encoder and returns its bytes.
  def sd13_encoder_finish(encoder : Zstd::StreamingEncoder,
                          data : Bytes) : Bytes
    collected = IO::Memory.new
    buffer = Bytes.new(64)
    result = encoder.feed(data, buffer)
    collected.write(buffer[0, result.output_written]) \
      if result.output_written > 0
    flunk "encoder made no progress feeding #{data.size} bytes" \
      if result.input_consumed != data.size
    loop do
      finish_buffer = Bytes.new(64)
      result = encoder.finish(finish_buffer)
      collected.write(finish_buffer[0, result.output_written]) \
        if result.output_written > 0
      break unless result.needs_more_output?
      flunk "encoder made no progress finishing" \
             if result.output_written == 0
    end
    collected.to_slice.dup
  end
end

class Minitest::Spec
  include StreamingDecoderChecksumHelpers
end

describe "zstd streaming decoder incremental checksum and FCS" do
  it "matches one-shot XXH64 digest for incremental state updates" do
    [0, 1, 31, 32, 33, 63, 64, 100, 1000, 131_072].each do |size|
      data = Bytes.new(size) { |i| ((i * 31 + 7) % 251).to_u8 }
      expected = Zstd::XXH64.digest(data)
      [1, 7, 31, 32, 33, 64, 999].each do |chunk|
        state = Zstd::XXH64::State.new
        offset = 0
        while offset < data.size
          take = Math.min(chunk, data.size - offset)
          state.update(data[offset, take])
          offset += take
        end
        assert_equal expected, state.digest,
          "incremental digest size=#{size} chunk=#{chunk}"
        # digest is a pure snapshot: repeated calls agree, and an
        # update after a digest continues the same stream.
        assert_equal expected, state.digest,
          "digest idempotent size=#{size} chunk=#{chunk}"
      end
      state = Zstd::XXH64::State.new
      halfway = data.size // 2
      state.update(data[0, halfway])
      _snapshot = state.digest
      state.update(data[halfway, data.size - halfway])
      assert_equal expected, state.digest,
        "update after digest size=#{size}"
    end
  end

  it "verifies checksums decoded in many input and output chunks" do
    payloads = [
      Bytes.empty,
      bytes_of("x"),
      bytes_of("checksum chunking payload"),
      ("repeated words for matches " * 400).to_slice.dup,
      random_bytes(5000, 13001_u64),
      sd_entropy_payload("small-alphabet", 20_000),
      Bytes.new(200_000) { |i| ((i * 17 + 3) % 256).to_u8 },
    ]
    payloads.each_with_index do |data, index|
      frame = Zstd.compress(data)
      assert Zstd.frame_info(frame).content_checksum?,
        "fixture #{index} must carry a checksum"
      assert_equal sd13_low32(data),
        sd13_le32(frame, frame.size - 4),
        "fixture #{index} tail is the one-shot checksum"
      [1, 17, 4096].each do |input_chunk|
        [1, 13, 4096].each do |output_size|
          actual = streaming_decode(frame, input_chunk: input_chunk,
            output_size: output_size)
          assert_equal data, actual,
            "payload #{index} in=#{input_chunk} out=#{output_size}"
        end
      end
    end
  end

  it "rejects a corrupted checksum at the final checksum byte" do
    data = ("corrupted checksum payload " * 120).to_slice.dup
    frame = Zstd.compress(data)
    corrupted = sd13_corrupt_tail(frame)
    decoder = Zstd::StreamingDecoder.new
    sd_collect(decoder, corrupted[0, corrupted.size - 4], 32)
    (corrupted.size - 4...(corrupted.size - 1)).each do |i|
      decoder.feed(corrupted[i, 1], Bytes.new(16))
      assert decoder.current_frame?, "frame open during checksum at #{i}"
    end
    assert_raises(Zstd::CorruptionError) do
      decoder.feed(corrupted[corrupted.size - 1, 1], Bytes.new(16))
    end
  end

  it "emits identical output with verify_checksum false on bad checksum" do
    data = ("unverified output payload " * 200).to_slice.dup
    frame = Zstd.compress(data)
    corrupted = sd13_corrupt_tail(frame)
    expected = streaming_decode(corrupted, input_chunk: 31,
      output_size: 7, verify_checksum: false)
    assert_equal data, expected, "verify_checksum false output"
    assert_equal streaming_decode(frame), expected,
      "verified and unverified output identical"
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(corrupted, input_chunk: 31, output_size: 7)
    end
  end

  it "decodes no-checksum frames and omitted-checksum open frames" do
    data = ("no checksum stream payload " * 30).to_slice.dup
    plain = Zstd.compress(data, checksum: false)
    refute Zstd.frame_info(plain).content_checksum?,
      "fixture must omit the checksum flag"
    assert_equal data, streaming_decode(plain, input_chunk: 5,
      output_size: 11), "no-checksum frame"
    # verify_checksum true also accepts flag-absent frames.
    assert_equal data, streaming_decode(plain, verify_checksum: true),
      "no-checksum frame with verification on"
    # Open frame whose header sets the checksum flag but which ends
    # at a flushed block with no checksum bytes: end_input accepts.
    open_frame = sd_hand_open_frame(data, 0x04_u8)
    bytes, status = sd_decode_open(open_frame, output_size: 33)
    assert_equal data, bytes, "checksum-omitted open frame"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "checksum-omitted open status"
    # Same for an open frame without the flag.
    open_plain = sd_hand_open_frame(data, 0x00_u8)
    bytes2, status2 = sd_decode_open(open_plain, output_size: 33)
    assert_equal data, bytes2, "flagless open frame"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status2,
      "flagless open status"
  end

  it "resets checksum state across concatenated frames with different flags" do
    first_data = ("first concatenated frame " * 120).to_slice.dup
    second_data = ("second frame without checksum " * 120).to_slice.dup
    third_data = random_bytes(4000, 13002_u64)
    fourth_data = Bytes.empty
    stream = join_frames([
      Zstd.compress(first_data, checksum: true),
      Zstd.compress(second_data, checksum: false),
      Zstd.compress(third_data, checksum: true),
      Zstd.compress(fourth_data, checksum: true),
      Zstd.compress(first_data, checksum: false),
    ])
    expected = first_data + second_data + third_data + fourth_data +
               first_data
    assert_equal expected, streaming_decode(stream, input_chunk: 13,
      output_size: 29), "concatenated frames with mixed checksum flags"
    # Corrupting any checksummed frame in the stream is detected,
    # proving each frame verified against its own fresh state.
    bad_second = sd13_corrupt_tail(Zstd.compress(second_data))
    bad_stream = join_frames([
      Zstd.compress(first_data, checksum: true),
      Zstd.compress(second_data, checksum: false),
      bad_second,
      Zstd.compress(third_data, checksum: false),
    ])
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(bad_stream, input_chunk: 13, output_size: 29)
    end
    # With verification off the same stream yields identical bytes.
    assert_equal first_data + second_data + second_data + third_data,
      streaming_decode(bad_stream, input_chunk: 13, output_size: 29,
        verify_checksum: false),
      "unverified concatenated output"
  end

  it "tracks current_frame_decoded within and between frames" do
    first_data = ("decoded counting first frame " * 100).to_slice.dup
    second_data = bytes_of("second counting frame")
    stream = Zstd.compress(first_data) + Zstd.compress(second_data)
    decoder = Zstd::StreamingDecoder.new
    assert_equal 0_u64, decoder.current_frame_decoded,
      "decoded count before any frame"
    collected = IO::Memory.new
    offset = 0
    saw_first_frame = false
    while offset < stream.size
      buffer = Bytes.new(16)
      result = decoder.feed(stream[offset, 1], buffer)
      offset += result.input_consumed
      flunk "no progress at #{offset}" \
        if result.input_consumed == 0 && result.output_produced == 0
      collected.write(buffer[0, result.output_produced]) \
        if result.output_produced > 0
      if decoder.frames_completed == 0
        if decoder.current_frame?
          saw_first_frame = true
          assert decoder.current_frame_decoded <= first_data.size.to_u64,
            "decoded count within first frame at #{offset}"
        else
          assert_equal 0_u64, decoder.current_frame_decoded,
            "decoded count before first header at #{offset}"
        end
      elsif decoder.frames_completed == 1
        if decoder.current_frame?
          assert decoder.current_frame_decoded <= second_data.size.to_u64,
            "decoded count within second frame at #{offset}"
        else
          assert_equal 0_u64, decoder.current_frame_decoded,
            "decoded count resets between frames at #{offset}"
        end
      end
    end
    assert saw_first_frame, "observed the first frame in progress"
    collected.write(streaming_finish(decoder))
    assert_equal first_data + second_data, collected.to_slice,
      "counted stream bytes"
    assert_equal 2, decoder.frames_completed, "two frames completed"
    assert_equal 0_u64, decoder.current_frame_decoded,
      "decoded count after finish"
  end

  it "matches declared FCS on complete frames and rejects mismatches" do
    payload = ("frame content size payload " * 100).to_slice.dup
    # Matched FCS (encoder-written and hand-built) decodes.
    encoded = Zstd.compress(payload)
    assert_equal payload.size.to_u64,
      Zstd.frame_info(encoded).frame_content_size,
      "fixture declares its content size"
    assert_equal payload, streaming_decode(encoded, input_chunk: 7,
      output_size: 9), "matched FCS frame"
    matched = sd_hand_frame(payload, 0x84_u8, window_size: 4096_u64,
      content_size: payload.size.to_u64)
    assert_equal payload, streaming_decode(matched, input_chunk: 7,
      output_size: 9), "hand-built matched FCS with checksum"
    # Declared larger than decoded: rejected at the complete frame.
    larger = sd_hand_frame(payload, 0x80_u8, window_size: 4096_u64,
      content_size: (payload.size + 5).to_u64)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(larger, input_chunk: 7, output_size: 9)
    end
    larger_checked = sd_hand_frame(payload, 0x84_u8,
      window_size: 4096_u64,
      content_size: (payload.size + 5).to_u64)
    assert_raises(Zstd::CorruptionError) do
      decoder = Zstd::StreamingDecoder.new
      sd_collect(decoder, larger_checked, 64)
      streaming_finish(decoder)
    end
    # Declared smaller than decoded: rejected as soon as exceeded.
    smaller = sd_hand_frame(payload, 0x80_u8, window_size: 4096_u64,
      content_size: (payload.size - 1).to_u64)
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(smaller)
    end
    # FCS mismatch is corruption even with checksum verification off.
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(larger, verify_checksum: false)
    end
  end

  it "validates FCS per frame across concatenated frames" do
    first = bytes_of("fcs concatenated first frame payload")
    second = ("fcs concatenated second frame " * 80).to_slice.dup
    good = join_frames([
      sd_hand_frame(first, 0x80_u8, window_size: 4096_u64,
        content_size: first.size.to_u64),
      sd_hand_frame(second, 0x84_u8, window_size: 4096_u64,
        content_size: second.size.to_u64),
    ])
    assert_equal first + second, streaming_decode(good, input_chunk: 11,
      output_size: 21), "per-frame FCS matched"
    bad = join_frames([
      sd_hand_frame(first, 0x80_u8, window_size: 4096_u64,
        content_size: first.size.to_u64),
      sd_hand_frame(second, 0x80_u8, window_size: 4096_u64,
        content_size: (second.size + 1).to_u64),
    ])
    assert_raises(Zstd::CorruptionError) do
      streaming_decode(bad, input_chunk: 11, output_size: 21)
    end
  end

  it "does not require checksum or FCS equality for open-ended streams" do
    payload = ("open ended verification payload " * 20).to_slice.dup
    # Checksum flag set, declared FCS larger than flushed bytes, and
    # no final block: end_input accepts, finish rejects (existing
    # open-end contract, restated for issue #13).
    open_frame = sd_hand_open_frame(payload, 0x84_u8,
      content_size: (payload.size + 100).to_u64)
    bytes, status = sd_decode_open(open_frame, output_size: 31)
    assert_equal payload, bytes, "open frame bytes"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status,
      "open frame status"
    decoder = Zstd::StreamingDecoder.new
    sd_collect(decoder, open_frame, 64)
    assert_raises(Zstd::CorruptionError) { decoder.finish(Bytes.new(64)) }
    # The same bytes as a complete final frame (with valid checksum,
    # wrong FCS) are rejected by end_input too.
    complete_bad_fcs = sd_hand_frame(payload, 0x84_u8,
      window_size: 4096_u64,
      content_size: (payload.size + 100).to_u64)
    assert_raises(Zstd::CorruptionError) { sd_decode_open(complete_bad_fcs) }
    # StreamingEncoder open frame with checksum enabled ends open.
    encoder_open = sd_encoder_open_frame([payload], checksum: true)
    assert Zstd.frame_info(encoder_open).content_checksum?,
      "encoder open fixture sets the checksum flag"
    bytes2, status2 = sd_decode_open(encoder_open, output_size: 31)
    assert_equal payload, bytes2, "encoder open frame bytes"
    assert_equal Zstd::StreamingDecoder::Status::OpenEnded, status2,
      "encoder open frame status"
  end

  it "emits StreamingEncoder incremental checksum matching one-shot digest" do
    payloads = [
      Bytes.empty,
      bytes_of("a"),
      ("encoder checksum payload " * 300).to_slice.dup,
      random_bytes(10_000, 13003_u64),
      Bytes.new(200_000) { |i| ((i * 13 + 5) % 256).to_u8 },
      Bytes.new(300_000) { 0x5A_u8 },
    ]
    payloads.each_with_index do |data, index|
      [1, 13, 4096, 70_000].each do |input_chunk|
        frame = sd13_streaming_finish_frame(data, input_chunk)
        assert Zstd.frame_info(frame).content_checksum?,
          "encoder payload #{index} chunk #{input_chunk} flags checksum"
        assert_equal sd13_low32(data),
          sd13_le32(frame, frame.size - 4),
          "encoder tail payload #{index} chunk #{input_chunk}"
        assert_equal data, Zstd.decompress(frame),
          "encoder roundtrip payload #{index} chunk #{input_chunk}"
        assert_equal data, streaming_decode(frame, input_chunk: 17,
          output_size: 19),
          "decoder verifies encoder payload #{index} chunk #{input_chunk}"
      end
    end
    no_checksum = Zstd.compress(bytes_of("no tail payload"),
      checksum: false)
    refute Zstd.frame_info(no_checksum).content_checksum?,
      "one-shot no-checksum fixture"
  end

  it "resets StreamingEncoder checksum across reset frames" do
    encoder = Zstd::StreamingEncoder.new(checksum: true)
    first_data = ("encoder first frame data " * 100).to_slice.dup
    second_data = bytes_of("encoder second frame")
    first = sd13_encoder_finish(encoder, first_data)
    assert_equal sd13_low32(first_data), sd13_le32(first, first.size - 4),
      "first encoder frame tail"
    encoder.reset
    second = sd13_encoder_finish(encoder, second_data)
    assert_equal second_data, Zstd.decompress(second),
      "second encoder frame roundtrip"
    assert_equal first_data + second_data,
      streaming_decode(first + second, input_chunk: 3, output_size: 5),
      "both encoder frames stream-decode"
  end
end

describe "zstd streaming decoder frame completion latch" do
  it "reports FrameComplete once drained for a no-checksum frame with one-byte output" do
    data = bytes_of("latch completion payload " * 10)
    compressed = Zstd.compress(data, checksum: false)
    decoder = Zstd::StreamingDecoder.new
    out_data = Bytes.new(1)
    collected = IO::Memory.new
    result = decoder.feed(compressed, out_data)
    collected.write(out_data[0, result.output_produced]) if result.output_produced > 0
    assert(result.output_full?, "final block outlives the completing feed call")
    offset = result.input_consumed
    saw_frame_complete = result.frame_complete?
    steps = 0
    until saw_frame_complete
      steps += 1
      flunk("FrameComplete latch drain did not terminate") if steps > 10_000
      result = if decoder.pending_output_size > 0
                 decoder.next_output(out_data)
               elsif offset < compressed.size
                 decoder.feed(compressed[offset, compressed.size - offset], out_data)
               else
                 decoder.next_output(out_data)
               end
      offset += result.input_consumed
      collected.write(out_data[0, result.output_produced]) if result.output_produced > 0
      saw_frame_complete = result.frame_complete?
    end
    assert(saw_frame_complete, "no-checksum frame reports FrameComplete after draining")
    assert_equal(data, collected.to_slice.dup, "drained output matches input")
    assert_equal(1, decoder.frames_completed, "frame counted once")
    refute(decoder.finished?, "feed FrameComplete does not seal the decoder")
  end

  it "stops at a frame boundary with feed_one_frame and leaves the next frame" do
    first_data = bytes_of("first single frame call " * 8)
    second_data = bytes_of("second single frame call " * 9)
    first = Zstd.compress(first_data, checksum: false)
    second = Zstd.compress(second_data, checksum: false)
    stream = first + second
    decoder = Zstd::StreamingDecoder.new
    out_data = Bytes.new(8192)
    first_result = decoder.feed_one_frame(stream, out_data)
    assert(first_result.frame_complete?, "first frame completes")
    assert_equal(first.size, first_result.input_consumed,
      "feed_one_frame consumes exactly the first frame")
    assert_equal(first_data, out_data[0, first_result.output_produced].dup,
      "first frame output")
    assert_equal(1, decoder.frames_completed, "one frame completed")
    out_data2 = Bytes.new(8192)
    second_result = decoder.feed_one_frame(
      stream[first_result.input_consumed, stream.size - first_result.input_consumed],
      out_data2)
    assert(second_result.frame_complete?, "second frame completes on next call")
    assert_equal(second.size, second_result.input_consumed,
      "second call consumes the second frame")
    assert_equal(second_data, out_data2[0, second_result.output_produced].dup,
      "second frame output")
    assert_equal(2, decoder.frames_completed, "both frames counted")
  end
end

describe "zstd streaming decoder input requirement consistency" do
  it "never returns NeedsInput with offered input unconsumed across states and chunk sizes" do
    raw_payload = bytes_of("raw chunk invariant payload")
    rle_payload = Bytes.new(300, 0x41_u8)
    comp_data = sd_entropy_payload("skewed-words", 3000)
    stream = join_frames([
      skippable_frame(bytes_of("skippable invariant payload"), 0x02_u8),
      sd_hand_frame(raw_payload, 0x04_u8, window_size: 4096_u64),
      sd_hand_frame(rle_payload, 0x04_u8, window_size: 4096_u64, rle: true),
      Zstd.compress(comp_data, level: 9, checksum: true),
      Zstd.compress(bytes_of("tail invariant frame"), checksum: false),
    ])
    expected = Zstd.decompress(stream)
    chunk_sizes = [1, 2, 3, 4, 5, 7, 11, 17, 64, 4096, 1 << 20]
    seen_states = Set(Zstd::StreamingDecoder::ParserState).new
    chunk_sizes.each do |chunk_size|
      decoder = Zstd::StreamingDecoder.new
      collected = IO::Memory.new
      offset = 0
      while offset < stream.size
        take = Math.min(chunk_size, stream.size - offset)
        chunk = stream[offset, take]
        consumed = 0
        steps = 0
        while consumed < chunk.size
          steps += 1
          flunk("chunk invariant loop stalled at #{offset}/#{chunk_size}") if steps > 1_000_000
          buffer = Bytes.new(23)
          result = decoder.feed(chunk[consumed, chunk.size - consumed], buffer)
          collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
          if result.needs_input?
            assert_equal(chunk.size - consumed, result.input_consumed,
              "NeedsInput must consume all offered input (state #{decoder.parser_state}, chunk #{chunk_size})")
          end
          required = decoder.required_input_size
          buffered = decoder.buffered_input_size
          if required == 0
            assert_equal(0, buffered,
              "zero-requirement state buffered input (state #{decoder.parser_state})")
          else
            assert(buffered < required,
              "buffered #{buffered} >= requirement #{required} after feed (state #{decoder.parser_state}, chunk #{chunk_size})")
          end
          seen_states << decoder.parser_state
          consumed += result.input_consumed
          if result.input_consumed == 0 && result.output_produced == 0 &&
             decoder.pending_output_size == 0
            flunk("chunk invariant feed stalled (state #{decoder.parser_state})")
          end
        end
        offset += take
      end
      collected.write(streaming_finish(decoder))
      assert_equal(expected, collected.to_slice.dup,
        "chunked decode output mismatch at chunk #{chunk_size}")
    end
    [
      Zstd::StreamingDecoder::ParserState::FrameMagic,
      Zstd::StreamingDecoder::ParserState::FrameHeader,
      Zstd::StreamingDecoder::ParserState::SkippableSize,
      Zstd::StreamingDecoder::ParserState::SkippablePayload,
      Zstd::StreamingDecoder::ParserState::BlockHeader,
      Zstd::StreamingDecoder::ParserState::BlockPayload,
      Zstd::StreamingDecoder::ParserState::Checksum,
    ].each do |state|
      assert(seen_states.includes?(state), "parser state #{state} was not exercised")
    end
  end

  it "matches required_input_size to each parser field width" do
    raw_payload = bytes_of("raw requirement payload")
    raw_frame = sd_hand_frame(raw_payload, 0x04_u8, window_size: 4096_u64)
    raw_header = Zstd.frame_info(raw_frame).header_size

    rle_payload = Bytes.new(64, 0x41_u8)
    rle_frame = sd_hand_frame(rle_payload, 0x04_u8, window_size: 4096_u64, rle: true)
    rle_header = Zstd.frame_info(rle_frame).header_size

    comp_frame = Zstd.compress(sd_entropy_payload("skewed-words", 4000),
      level: 9, checksum: true)
    comp_header = Zstd.frame_info(comp_frame).header_size
    comp_block_value = Zstd.read_u24_le(comp_frame, comp_header)
    assert_equal(Zstd::BlockType::COMPRESSED,
      ((comp_block_value >> 1) & 3_u32).to_u8, "compressed fixture block type")
    comp_block_size = (comp_block_value >> 3).to_i32

    skip_frame = skippable_frame(bytes_of("skip requirement payload"), 0x03_u8)

    sd_assert_requirement("fresh frame magic", raw_frame, 0,
      Zstd::StreamingDecoder::ParserState::FrameMagic, 4)
    sd_assert_requirement("frame header needs descriptor", raw_frame, 4,
      Zstd::StreamingDecoder::ParserState::FrameHeader, 1)
    sd_assert_requirement("frame header tail", raw_frame, 5,
      Zstd::StreamingDecoder::ParserState::FrameHeader, raw_header - 4)
    sd_assert_requirement("skippable size", skip_frame, 4,
      Zstd::StreamingDecoder::ParserState::SkippableSize, 4)
    sd_assert_requirement("skippable payload", skip_frame, 8,
      Zstd::StreamingDecoder::ParserState::SkippablePayload, 0)
    sd_assert_requirement("block header", raw_frame, raw_header,
      Zstd::StreamingDecoder::ParserState::BlockHeader, 3)
    sd_assert_requirement("raw payload", raw_frame, raw_header + 3,
      Zstd::StreamingDecoder::ParserState::BlockPayload, raw_payload.size)
    sd_assert_requirement("rle payload", rle_frame, rle_header + 3,
      Zstd::StreamingDecoder::ParserState::BlockPayload, 1)
    sd_assert_requirement("compressed payload", comp_frame, comp_header + 3,
      Zstd::StreamingDecoder::ParserState::BlockPayload, comp_block_size)
    sd_assert_requirement("checksum", comp_frame, comp_frame.size - 4,
      Zstd::StreamingDecoder::ParserState::Checksum, 4)
  end

  it "raises loudly when the parser needs more than its reported requirement" do
    frame = Zstd.compress(bytes_of("requirement mismatch loud failure " * 10))
    decoder = SdUndersizedRequirementDecoder.new
    error = assert_raises(Zstd::Error) do
      decoder.feed(frame, Bytes.new(4096))
    end
    assert(error.message.to_s.includes?("internal error"),
      "expected internal parser consistency error, got #{error.message}")
  end

  it "decompress_chunk raises instead of dropping unconsumed input on NeedsInput" do
    decoder = SdStallingFeedDecoder.new
    error = assert_raises(Zstd::Error) do
      decoder.decompress_chunk(bytes_of("nonempty input must not be dropped"),
        max_output: 16)
    end
    assert(error.message.to_s.includes?("unconsumed"),
      "expected unconsumed-input error, got #{error.message}")
  end

  it "decompress_chunk consumes every input chunk and reassembles a multi-block frame" do
    data = random_bytes(300_000, 8501_u64)
    compressed = Zstd.compress(data, checksum: false)
    decoder = Zstd::StreamingDecoder.new
    collected = IO::Memory.new
    offset = 0
    while offset < compressed.size
      take = Math.min(4097, compressed.size - offset)
      collected.write(decoder.decompress_chunk(compressed[offset, take],
        max_output: 257))
      offset += take
    end
    collected.write(streaming_finish(decoder))
    assert_equal(data, collected.to_slice.dup, "decompress_chunk multi-block output")
  end
end

describe "zstd streaming decoder raw block copy and scratch reuse" do
  it "decodes raw payloads directly from the caller slice without growing input scratch" do
    payload = random_bytes(300_000, 9701_u64)
    frame = sd_windowed_raw_frame(payload, 1024_u64 * 1024_u64)
    decoder = Zstd::StreamingDecoder.new
    output = Bytes.new(payload.size + 16)
    collected = IO::Memory.new
    offset = 0
    while offset < frame.size
      result = decoder.feed(frame[offset, frame.size - offset], output)
      collected.write(output[0, result.output_produced]) if result.output_produced > 0
      offset += result.input_consumed
      if result.input_consumed == 0 && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "raw direct-slice decode stalled at #{offset}"
      end
    end
    while decoder.pending_output_size > 0
      result = decoder.next_output(output)
      collected.write(output[0, result.output_produced]) if result.output_produced > 0
      flunk "raw direct-slice drain stalled" if result.output_produced == 0
    end
    assert_equal(payload, collected.to_slice.dup, "raw direct-slice output")
    assert_equal(0, decoder.buffered_input_size, "input buffer empty after raw blocks")
    assert(decoder.buffered_input_capacity <= 4096,
      "direct raw decode grew input scratch to #{decoder.buffered_input_capacity}")
  end

  it "keeps raw-block output entire and identical at caps 1, 16383, and unlimited" do
    payload = random_bytes(20_000, 9702_u64)
    frame = sd_windowed_raw_frame(payload, 4096_u64)
    cap_outputs = [1, 16_383, 1_000_000].map do |cap|
      decoder = Zstd::StreamingDecoder.new
      got = sd_collect(decoder, frame, cap)
      assert_equal(payload, got, "raw output at cap #{cap} decodes to input")
      finished = decoder.finish(Bytes.new(16))
      assert(finished.frame_complete?, "raw cap #{cap} finishes complete")
      got
    end
    assert_equal(cap_outputs[0], cap_outputs[1], "cap 1 and 16383 raw output identical")
    assert_equal(cap_outputs[0], cap_outputs[2], "cap 1 and unlimited raw output identical")
  end

  it "retains one bounded input scratch and stays allocation-stable across 16 MiB of raw blocks" do
    payload = random_bytes(16 * 1024 * 1024, 9703_u64)
    frame = sd_windowed_raw_frame(payload, 1024_u64 * 1024_u64)
    decoder = Zstd::StreamingDecoder.new
    decoded = Bytes.new(payload.size)
    decoded_pos = 0
    offset = 0
    chunk_size = 131_072
    warmup_bytes = 16 * 131_072
    measuring = false
    gc_before : UInt64? = nil
    capacity_at_warmup = 0
    max_capacity = 0
    steps = 0
    while offset < frame.size || decoder.pending_output_size > 0
      if !measuring && decoded_pos >= warmup_bytes &&
         decoder.pending_output_size == 0
        gc_before = sd_gc_total_bytes
        capacity_at_warmup = decoder.buffered_input_capacity
        max_capacity = capacity_at_warmup
        measuring = true
      end
      out_slice = if decoded_pos < decoded.size
                    available = decoded.size - decoded_pos
                    decoded[decoded_pos, Math.min(chunk_size, available)]
                  else
                    Bytes.empty
                  end
      result = if decoder.pending_output_size > 0
                 decoder.next_output(out_slice)
               else
                 remaining = frame.size - offset
                 in_slice = remaining > 0 ? frame[offset, Math.min(chunk_size, remaining)] : Bytes.empty
                 decoder.feed(in_slice, out_slice)
               end
      offset += result.input_consumed
      decoded_pos += result.output_produced
      if measuring
        cap = decoder.buffered_input_capacity
        max_capacity = cap if cap > max_capacity
      end
      steps += 1
      flunk("16 MiB raw scratch loop stalled at #{offset}") if steps > 1_000_000
      if result.input_consumed == 0 && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk("16 MiB raw scratch loop made no progress at #{offset}")
      end
    end
    assert_equal(payload.size, decoded_pos, "all raw bytes produced")
    assert_equal(payload, decoded, "16 MiB raw decode matches input")
    assert_equal(payload.size.to_u64, decoder.total_produced, "total_produced count")
    assert(measuring, "warm-up measurement point reached")
    assert(max_capacity <= Zstd::MAX_BLOCK_SIZE + 4096,
      "input scratch #{max_capacity} exceeded one block plus slack")
    assert_equal(capacity_at_warmup, max_capacity,
      "input scratch re-grew after warm-up (#{capacity_at_warmup} -> #{max_capacity})")
    if before = gc_before
      if after = sd_gc_total_bytes
        delta = after - before
        assert(delta <= 256 * 1024,
          "measured allocations #{delta} bytes across ~112 raw blocks exceeded bound")
      end
    end
  end
end

describe "zstd streaming decoder constructor validation" do
  it "rejects negative max_size eagerly so empty or skippable input cannot defer it" do
    # Validation happens before any input is parsed, so an empty or
    # skippable-only stream can never avoid the error.
    assert_raises(Zstd::LimitError) do
      Zstd::StreamingDecoder.new(max_size: -1)
    end
    assert_raises(Zstd::LimitError) do
      Zstd::StreamingDecoder.new(max_size: -100)
    end
    assert_raises(Zstd::LimitError) do
      Zstd::Decoder.new(max_size: -1)
    end
    # Zero and positive limits remain valid at construction and handle
    # empty output plus empty skippable input normally.
    zero = Zstd::StreamingDecoder.new(max_size: 0)
    refute zero.finished?, "valid zero max_size constructs open"
    positive = Zstd::StreamingDecoder.new(max_size: 1)
    refute positive.finished?, "valid positive max_size constructs open"
    empty_skip = skippable_frame(Bytes.empty)
    result = positive.feed(empty_skip, Bytes.new(8))
    assert(result.needs_input?, "empty skippable feed awaits input")
    finished = positive.finish(Bytes.new(8))
    assert(finished.frame_complete?, "empty skippable stream finishes complete")
  end
end
