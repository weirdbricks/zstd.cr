# ameba:disable Lint/SpecFilename
# Shared helpers for decoder regression specs (issues #81, #82, #86,
# #87, #91, #95, #100, #103). Kept self-contained so each focused spec
# run only needs this file plus spec_helper.
module DecoderRegressionSupport
  LL_BASE_CODES = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
                   16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512,
                   1024, 2048, 4096, 8192, 16384, 32768, 65536]
  LL_BITS_CODES = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                   1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
                   13, 14, 15, 16]
  ML_BASE_CODES = [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17,
                   18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31,
                   32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67, 83,
                   99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387,
                   32771, 65539]
  ML_BITS_CODES = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                   0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                   1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
                   12, 13, 14, 15, 16]

  def drs_join(parts : Array(Bytes)) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end

  def drs_ll_code(len : Int32) : Int32
    code = 0
    LL_BASE_CODES.each_with_index { |base, i| code = i if len >= base }
    code
  end

  def drs_ml_code(len : Int32) : Int32
    code = 0
    ML_BASE_CODES.each_with_index { |base, i| code = i if len >= base }
    code
  end

  def drs_of_code(offset_value : Int32) : Int32
    offset_value.bit_length - 1
  end

  def drs_extra_ops(ops : Array({UInt64, Int32}), kind : Symbol,
                    value : Int32) : Nil
    case kind
    when :of
      code = drs_of_code(value)
      ops << {(value - (1 << code)).to_u64, code} if code > 0
    when :ll
      code = drs_ll_code(value)
      bits = LL_BITS_CODES[code]
      ops << {(value - LL_BASE_CODES[code]).to_u64, bits} if bits > 0
    else
      code = drs_ml_code(value)
      bits = ML_BITS_CODES[code]
      ops << {(value - ML_BASE_CODES[code]).to_u64, bits} if bits > 0
    end
    nil
  end

  def drs_table_init_updates(table : Zstd::FSE::DecodeTable,
                             codes : Array(Int32))
    if table.accuracy_log == 0
      expected = table.entries[0].symbol
      codes.each do |code|
        raise "RLE code mismatch: #{code} != #{expected}" unless code == expected
      end
      updates = Array({Int32, Int32}).new(Math.max(codes.size - 1, 0), {0, 0})
      return {0, updates}
    end
    codec = Zstd::FSE::EncodeCodec.new(table)
    codec.encode(codes)
  end

  def drs_encode_ops(ops : Array({UInt64, Int32})) : Bytes
    writer = Zstd::BitWriter.new
    j = ops.size - 1
    while j >= 0
      value, bits = ops[j]
      writer.write_bits(value, bits) if bits > 0
      j -= 1
    end
    writer.finish
  end

  def drs_encode_bitstream(sequences : Array({Int32, Int32, Int32}),
                           ll_table : Zstd::FSE::DecodeTable,
                           of_table : Zstd::FSE::DecodeTable,
                           ml_table : Zstd::FSE::DecodeTable) : Bytes
    ll_codes = sequences.map { |seq| drs_ll_code(seq[0]) }
    ml_codes = sequences.map { |seq| drs_ml_code(seq[1]) }
    of_codes = sequences.map { |seq| drs_of_code(seq[2]) }
    ll_init, ll_updates = drs_table_init_updates(ll_table, ll_codes)
    of_init, of_updates = drs_table_init_updates(of_table, of_codes)
    ml_init, ml_updates = drs_table_init_updates(ml_table, ml_codes)
    ops = [] of {UInt64, Int32}
    ops << {ll_init.to_u64, ll_table.accuracy_log} if ll_table.accuracy_log > 0
    ops << {of_init.to_u64, of_table.accuracy_log} if of_table.accuracy_log > 0
    ops << {ml_init.to_u64, ml_table.accuracy_log} if ml_table.accuracy_log > 0
    n = sequences.size
    sequences.each_with_index do |seq, i|
      ll_len, ml_len, offset_value = seq
      drs_extra_ops(ops, :of, offset_value)
      drs_extra_ops(ops, :ml, ml_len)
      drs_extra_ops(ops, :ll, ll_len)
      if i < n - 1
        if ll_updates[i][1] > 0
          ops << {ll_updates[i][0].to_u64, ll_updates[i][1]}
        end
        if ml_updates[i][1] > 0
          ops << {ml_updates[i][0].to_u64, ml_updates[i][1]}
        end
        if of_updates[i][1] > 0
          ops << {of_updates[i][0].to_u64, of_updates[i][1]}
        end
      end
    end
    drs_encode_ops(ops)
  end

  def drs_raw_literals(literals : Bytes) : Bytes
    io = IO::Memory.new
    regen = literals.size
    if regen <= 31
      io.write_byte((regen.to_u32 << 3).to_u8)
    elsif regen <= 4095
      value = (regen.to_u32 << 4) | (1_u32 << 2)
      io.write_byte((value & 0xFF).to_u8)
      io.write_byte(((value >> 8) & 0xFF).to_u8)
    else
      value = (regen.to_u32 << 4) | (3_u32 << 2)
      3.times { |i| io.write_byte(((value >> (8 * i)) & 0xFF).to_u8) }
    end
    io.write(literals)
    io.to_slice.dup
  end

  def drs_predefined_table(kind : Symbol) : Zstd::FSE::DecodeTable
    case kind
    when :ll then Zstd::FSE::DecodeTable.predefined_literals_length
    when :of then Zstd::FSE::DecodeTable.predefined_offset
    else          Zstd::FSE::DecodeTable.predefined_match_length
    end
  end

  def drs_predefined_descriptions : Bytes
    io = IO::Memory.new
    ll = drs_predefined_table(:ll)
    of = drs_predefined_table(:of)
    ml = drs_predefined_table(:ml)
    ll_counts = ll.normalized_counts || raise "no predefined LL counts"
    of_counts = of.normalized_counts || raise "no predefined OF counts"
    ml_counts = ml.normalized_counts || raise "no predefined ML counts"
    io.write(Zstd::FSE.write_table_description(ll_counts, ll.accuracy_log))
    io.write(Zstd::FSE.write_table_description(of_counts, of.accuracy_log))
    io.write(Zstd::FSE.write_table_description(ml_counts, ml.accuracy_log))
    io.to_slice.dup
  end

  def drs_block_payload(literals : Bytes,
                        sequences : Array({Int32, Int32, Int32}),
                        ll_mode : UInt8 = 0_u8,
                        of_mode : UInt8 = 0_u8,
                        ml_mode : UInt8 = 0_u8,
                        table_bytes : Bytes = Bytes.empty,
                        ll_table : Zstd::FSE::DecodeTable = drs_predefined_table(:ll),
                        of_table : Zstd::FSE::DecodeTable = drs_predefined_table(:of),
                        ml_table : Zstd::FSE::DecodeTable = drs_predefined_table(:ml)) : Bytes
    raise "too many hand sequences" if sequences.size >= 128
    io = IO::Memory.new
    io.write(drs_raw_literals(literals))
    io.write_byte(sequences.size.to_u8)
    modes = (ll_mode << 6) | (of_mode << 4) | (ml_mode << 2)
    io.write_byte(modes.to_u8)
    io.write(table_bytes) unless table_bytes.empty?
    unless sequences.empty?
      bitstream = drs_encode_bitstream(sequences, ll_table, of_table, ml_table)
      io.write(bitstream)
    end
    io.to_slice.dup
  end

  def drs_block_header(last : Bool, block_type : UInt8, size : Int32) : Bytes
    value = (last ? 1_u32 : 0_u32) | (block_type.to_u32 << 1) |
            (size.to_u32 << 3)
    Bytes[(value & 0xFF).to_u8, ((value >> 8) & 0xFF).to_u8,
      ((value >> 16) & 0xFF).to_u8]
  end

  def drs_frame(blocks : Array({UInt8, Int32, Bytes, Bool}),
                window_descriptor : UInt8 = 0x00_u8,
                descriptor : UInt8 = 0x00_u8) : Bytes
    io = IO::Memory.new
    Zstd.write_u32_le(io, Zstd::MAGIC)
    io.write_byte(descriptor)
    io.write_byte(window_descriptor)
    blocks.each do |block_type, size, payload, last|
      io.write(drs_block_header(last, block_type, size))
      io.write(payload)
    end
    io.to_slice.dup
  end

  def drs_resolve_repeat(offset_value : Int32, ll_zero : Bool,
                         repeats : {Int64, Int64, Int64})
    r1, r2, r3 = repeats
    if offset_value > 3
      offset = (offset_value - 3).to_i64
      return {offset, offset, r1, r2}
    end
    case offset_value
    when 1
      ll_zero ? {r2, r2, r1, r3} : {r1, r1, r2, r3}
    when 2
      ll_zero ? {r3, r3, r1, r2} : {r2, r2, r1, r3}
    else
      if ll_zero
        offset = r1 - 1
        {offset, offset, r1, r2}
      else
        {r3, r3, r1, r2}
      end
    end
  end

  def drs_expected_output(history_seed : Bytes,
                          blocks : Array({Bytes, Array({Int32, Int32, Int32})}),
                          repeats : {UInt32, UInt32, UInt32} = {1_u32, 4_u32, 8_u32}) : Bytes
    history = history_seed.dup.to_a
    output = [] of UInt8
    r1 = repeats[0].to_i64
    r2 = repeats[1].to_i64
    r3 = repeats[2].to_i64
    blocks.each do |literals, sequences|
      lit_cursor = 0
      sequences.each do |ll_len, ml_len, offset_value|
        ll_len.times do
          byte = literals[lit_cursor]
          lit_cursor += 1
          output << byte
          history << byte
        end
        nr = drs_resolve_repeat(offset_value, ll_len == 0, {r1, r2, r3})
        offset = nr[0]
        r1, r2, r3 = nr[1], nr[2], nr[3]
        raise "invalid expected offset #{offset}" if offset <= 0 || offset > history.size
        ml_len.times do
          byte = history[history.size - offset.to_i32]
          output << byte
          history << byte
        end
      end
      while lit_cursor < literals.size
        byte = literals[lit_cursor]
        lit_cursor += 1
        output << byte
        history << byte
      end
    end
    output.to_unsafe.to_slice(output.size).dup
  end

  def drs_streaming_decode(frame : Bytes, dictionary : Bytes? = nil,
                           input_chunk : Int32 = 7,
                           output_size : Int32 = 5) : Bytes
    decoder = Zstd::StreamingDecoder.new(dictionary: dictionary)
    collected = IO::Memory.new
    offset = 0
    while offset < frame.size
      end_pos = Math.min(offset + input_chunk, frame.size)
      chunk = frame[offset, end_pos - offset]
      consumed = 0
      while consumed < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(chunk[consumed, chunk.size - consumed], buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        consumed += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder made no progress"
        end
      end
      offset = end_pos
    end
    loop do
      buffer = Bytes.new(output_size)
      result = if decoder.pending_output_size > 0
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
  include DecoderRegressionSupport
end
