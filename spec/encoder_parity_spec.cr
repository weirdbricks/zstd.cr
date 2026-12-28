require "./spec_helper"

# Shared probes expose protected encoder internals so the two encoders'
# effort tables, incompressibility classifiers and offset bounds can be
# compared directly.
class EncoderParityEffortProbe < Zstd::Encoder
  def effort_values : {Int32, Int32, Int32, Int32}
    {chain_depth, match_accept_length, incompressibility_samples, incompressibility_step(131_072)}
  end

  def classify_incompressible?(data : Bytes) : Bool
    incompressible_large?(data)
  end

  def offset_allowed?(offset : Int32, max_offset : Int32) : Bool
    offset_within_window?(offset, max_offset)
  end
end

class StreamingEncoderParityEffortProbe < Zstd::StreamingEncoder
  def effort_values : {Int32, Int32, Int32, Int32}
    {chain_depth, match_accept_length, incompressibility_samples, incompressibility_step(131_072)}
  end

  def classify_incompressible?(data : Bytes) : Bool
    incompressible_block?(data)
  end

  def offset_allowed?(offset : Int32, max_offset : Int32) : Bool
    offset_within_window?(offset, max_offset)
  end
end

module EncoderParitySpecHelpers
  def parity_stream_compress(data : Bytes, level : Int32 = 3,
                             chunk : Int32 = 4096, output_size : Int32 = 4096,
                             window_size : UInt64? = nil,
                             checksum : Bool = true) : Bytes
    encoder = if ws = window_size
                Zstd::StreamingEncoder.new(level: level, checksum: checksum, window_size: ws)
              else
                Zstd::StreamingEncoder.new(level: level, checksum: checksum)
              end
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      take = Math.min(chunk, data.size - offset)
      piece = data[offset, take]
      while piece.size > 0
        buffer = Bytes.new(output_size)
        result = encoder.feed(piece, buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        if result.input_consumed > 0
          piece = piece[result.input_consumed, piece.size - result.input_consumed]
        end
        flunk "streaming encoder made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset += take
    end
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "streaming finish made no progress" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  def parity_stream_capped(data : Bytes, cap : Int32, level : Int32 = 3,
                           checksum : Bool = true) : Bytes
    encoder = Zstd::StreamingEncoder.new(level: level, checksum: checksum)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      buffer = Bytes.new(cap)
      result = encoder.feed(data[offset, data.size - offset], buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      offset += result.input_consumed
      flunk "capped stream made no progress at cap #{cap}" if result.input_consumed == 0 && result.output_written == 0
    end
    loop do
      buffer = Bytes.new(cap)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "capped finish made no progress at cap #{cap}" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  # Streams *data* through a fresh encoder, forcing a non-final flush at
  # *split* so two encoders with different effective block sizes still
  # produce the same block boundaries.
  def parity_stream_with_flush_split(data : Bytes, window_size : UInt64, # ameba:disable Metrics/CyclomaticComplexity
                                     split : Int32, level : Int32 = 3) : Bytes
    encoder = Zstd::StreamingEncoder.new(level: level, checksum: true, window_size: window_size)
    buffer = Bytes.new(1 << 20)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      limit = offset < split ? split : data.size
      piece = data[offset, limit - offset]
      while piece.size > 0
        result = encoder.feed(piece, buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        if result.input_consumed > 0
          piece = piece[result.input_consumed, piece.size - result.input_consumed]
        end
        flunk "split stream made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset = limit
      if offset == split
        loop do
          result = encoder.flush(buffer)
          collected.write(buffer[0, result.output_written]) if result.output_written > 0
          break unless result.needs_more_output?
          flunk "split flush made no progress" if result.output_written == 0
        end
      end
    end
    loop do
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "split finish made no progress" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  def parity_block_types(frame : Bytes) : Array(UInt8)
    info = Zstd.frame_info(frame)
    pos = info.header_size
    types = [] of UInt8
    loop do
      header = Zstd.read_u24_le(frame, pos)
      pos += 3
      last = (header & 1_u32) != 0
      btype = ((header >> 1) & 3_u32).to_u8
      size = (header >> 3).to_i32
      types << btype
      pos += btype == Zstd::BlockType::RLE ? 1 : size
      break if last
    end
    types
  end

  def parity_cli_decode_with_dictionary(frame : Bytes, dictionary : Bytes) : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    dict_file = File.tempfile("zstd_parity_dict", ".bin")
    frame_file = File.tempfile("zstd_parity_frame", ".zst")
    begin
      dict_file.write(dictionary)
      dict_file.close
      frame_file.write(frame)
      frame_file.close
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(exe, ["-q", "-d", "-c", "-D", dict_file.path, frame_file.path],
        output: output, error: error)
      unless status.success?
        raise "zstd -d -D failed (#{status.exit_code}): #{error}"
      end
      output.to_slice.dup
    ensure
      dict_file.delete
      frame_file.delete
    end
  end

  # --- Prefix so these parsers do not collide with helpers in other spec files ---
  def ep_repeat_offset_sequences(frame : Bytes) : Array({Int32, Int32, Int32})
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
        block_results, repeats, tables = ep_block_sequences(payload, repeats, prev_tables)
        prev_tables = {tables[0], tables[1], tables[2]}
        results.concat(block_results)
      end
      pos += btype == Zstd::BlockType::RLE ? 1 : size
      break if last
    end
    results
  end

  def ep_sequence_table(payload : Bytes, cursor : Int32, mode : UInt8,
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

  def ep_block_sequences(payload : Bytes, repeats : {Int32, Int32, Int32},
                         prev_tables : {Zstd::FSE::DecodeTable?, Zstd::FSE::DecodeTable?, Zstd::FSE::DecodeTable?}) : {Array({Int32, Int32, Int32}), {Int32, Int32, Int32}, {Zstd::FSE::DecodeTable, Zstd::FSE::DecodeTable, Zstd::FSE::DecodeTable}}
    seq_start = ep_literals_section_size(payload)
    n, seq_hdr = ep_sequence_count(payload, seq_start)
    flags = payload[seq_start + seq_hdr]
    raise "reserved sequence mode bits set, flags=#{flags}" unless (flags & 3_u8) == 0
    ll_mode = (flags >> 6) & 3_u8
    of_mode = (flags >> 4) & 3_u8
    ml_mode = (flags >> 2) & 3_u8
    cursor = seq_start + seq_hdr + 1
    ll_table, used = ep_sequence_table(payload, cursor, ll_mode,
      Zstd::FSE::DecodeTable.predefined_literals_length, prev_tables[0], 35, 9)
    cursor += used
    of_table, used = ep_sequence_table(payload, cursor, of_mode,
      Zstd::FSE::DecodeTable.predefined_offset, prev_tables[1], 31, 8)
    cursor += used
    ml_table, used = ep_sequence_table(payload, cursor, ml_mode,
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
        ep_read_one_sequence(reader, ll_table, of_table, ml_table, ll_state, of_state, ml_state, index == n - 1)
      offset, r1, r2, r3 = ep_resolve_offset(offset_value, ll_len == 0, r1, r2, r3)
      results << {ll_len, offset_value, offset}
    end
    if reader.bits_remaining != 0 || reader.overread?
      raise "sequence bitstream not fully consumed"
    end
    {results, {r1, r2, r3}, {ll_table, of_table, ml_table}}
  end

  def ep_read_one_sequence(reader : Zstd::BitReader,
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
    if ep_ml_bits(ml_entry.symbol) > 0
      reader.read_bits(ep_ml_bits(ml_entry.symbol))
    end
    ll_extra = ep_ll_bits(ll_entry.symbol) > 0 ? reader.read_bits(ep_ll_bits(ll_entry.symbol)).to_i32 : 0
    ll_len = ep_ll_base(ll_entry.symbol) + ll_extra
    return {ll_len, offset_value, ll_state, of_state, ml_state} if last
    ll_state = ll_entry.baseline + (ll_entry.nb_bits > 0 ? reader.read_bits(ll_entry.nb_bits).to_i32 : 0)
    ml_state = ml_entry.baseline + (ml_entry.nb_bits > 0 ? reader.read_bits(ml_entry.nb_bits).to_i32 : 0)
    of_state = of_entry.baseline + (of_entry.nb_bits > 0 ? reader.read_bits(of_entry.nb_bits).to_i32 : 0)
    {ll_len, offset_value, ll_state, of_state, ml_state}
  end

  def ep_literals_section_size(payload : Bytes) : Int32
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

  def ep_sequence_count(payload : Bytes, start : Int32) : {Int32, Int32}
    first = payload[start].to_i32
    if first < 128
      {first, 1}
    elsif first < 255
      {((first - 128) << 8) + payload[start + 1].to_i32, 2}
    else
      {payload[start + 1].to_i32 + (payload[start + 2].to_i32 << 8) + 0x7F00, 3}
    end
  end

  def ep_resolve_offset(offset_value : Int32, ll_zero : Bool,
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

  def ep_ll_base(symbol : Int32) : Int32
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22,
     24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
     32768, 65536][symbol]
  end

  def ep_ll_bits(symbol : Int32) : Int32
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
     3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16][symbol]
  end

  def ep_ml_bits(symbol : Int32) : Int32
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
     0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7,
     8, 9, 10, 11, 12, 13, 14, 15, 16][symbol]
  end
end

class Minitest::Spec
  include EncoderParitySpecHelpers
end

describe "zstd encoder parity effort table and classification (issue 86)" do
  it "agrees on chain depth accept length and incompressibility sampling for levels 1..MAX_LEVEL" do
    (1..Zstd::MAX_LEVEL).each do |level|
      encoder = EncoderParityEffortProbe.new(level: level)
      streaming = StreamingEncoderParityEffortProbe.new(level: level)
      assert_equal encoder.effort_values, streaming.effort_values, "level #{level} effort table"
    end

    expected = {
       1 => {4, 8, 8192, 16},
       2 => {8, 64, 8192, 16},
       3 => {16, 64, 8192, 16},
       4 => {32, 64, 8192, 16},
       8 => {32, 64, 8192, 16},
       9 => {32, Zstd::Encoder::MAX_MATCH_LENGTH, 8192, 16},
      10 => {64, Zstd::Encoder::MAX_MATCH_LENGTH, 8192, 16},
      22 => {64, Zstd::Encoder::MAX_MATCH_LENGTH, 8192, 16},
    }
    expected.each do |level, values|
      assert_equal values, EncoderParityEffortProbe.new(level: level).effort_values,
        "canonical effort for level #{level}"
      assert_equal values, StreamingEncoderParityEffortProbe.new(level: level).effort_values,
        "streaming canonical effort for level #{level}"
    end
  end

  it "classifies near-threshold blocks identically in both encoders" do
    rng = Random.new(9_001_u64)
    uniform = Bytes.new(128 * 1024) { rng.rand(256).to_u8 }
    near_high = Bytes.new(128 * 1024) { rng.rand(246).to_u8 }
    near_low = Bytes.new(128 * 1024) { rng.rand(232).to_u8 }
    repeated_block = Bytes.new(512) { rng.rand(256).to_u8 }
    repeated = Bytes.new(128 * 1024) { |i| repeated_block[i % repeated_block.size] }
    skewed = Bytes.new(128 * 1024) { |i| (i % 16).to_u8 }

    cases = [
      {"uniform random", uniform, true},
      {"near-high entropy", near_high, true},
      {"near-low entropy", near_low, false},
      {"repeated high-entropy block", repeated, false},
      {"skewed low entropy", skewed, false},
    ]
    encoder = EncoderParityEffortProbe.new(level: 3)
    streaming = StreamingEncoderParityEffortProbe.new(level: 3)
    cases.each do |name, data, expected|
      encoder_flag = encoder.classify_incompressible?(data)
      streaming_flag = streaming.classify_incompressible?(data)
      assert_equal encoder_flag, streaming_flag,
        "#{name}: classifiers disagree (#{encoder_flag} vs #{streaming_flag})"
      assert_equal expected, encoder_flag, "#{name}: one-shot classification"
      assert_equal expected, streaming_flag, "#{name}: streaming classification"
    end
  end

  it "agrees on the exact-window offset boundary predicate" do
    [EncoderParityEffortProbe.new(level: 3), StreamingEncoderParityEffortProbe.new(level: 3)].each do |probe|
      window = 65_536
      assert probe.offset_allowed?(window, window), "offset == window allowed"
      assert probe.offset_allowed?(1, window), "small offset allowed"
      refute probe.offset_allowed?(window + 1, window), "offset > window rejected"
    end
  end
end

describe "zstd encoder single-block differential parity (issue 86)" do
  it "roundtrips and classifies fixtures identically at levels 1..12 with documented differences" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1234_u64)
    io = IO::Memory.new
    while io.pos < 64 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    text = io.to_slice[0, 64 * 1024].dup
    pattern = "0123456789abcdef".to_slice
    periodic = Bytes.new(70_000) { |i| pattern[i % pattern.size] }
    rng2 = Random.new(0xBEEF_u64)
    random = Bytes.new(128 * 1024 - 1) { rng2.rand(256).to_u8 }
    skew = Bytes.new(64 * 1024) { |i| ((i // 37 + i % 5) % 16).to_u8 }
    fixtures = [
      {"text", text, true},
      {"periodic", periodic, true},
      {"random", random, false},
      {"skewed", skew, true},
    ]

    # Documented allowed difference: the one-shot frame is single-segment
    # with known FCS, the streaming frame is unknown-FCS/non-single-segment,
    # and the two match finders (fast/chain with variable-length keys and
    # backward extension vs persistent 3-byte hash chains) may choose
    # different sequences. Equivalence is pinned by roundtrip, decode of
    # each encoder's output by Zstd.decompress, raw/compressed block
    # classification, and CLI decode.
    (1..12).each do |level|
      fixtures.each do |name, data, compressible|
        one = Zstd::Encoder.new(level: level, checksum: true).compress(data)
        stream = parity_stream_compress(data, level: level, chunk: 4096, output_size: 4096)

        assert_equal data, Zstd.decompress(one), "#{name} level #{level} one-shot roundtrip"
        assert_equal data, Zstd.decompress(stream), "#{name} level #{level} streaming roundtrip"
        if zstd_cli && (level == 1 || level == 3 || level == 9)
          assert_equal data, zstd_cli_decompress(one), "#{name} level #{level} CLI one-shot"
          assert_equal data, zstd_cli_decompress(stream), "#{name} level #{level} CLI streaming"
        end

        one_info = Zstd.frame_info(one)
        stream_info = Zstd.frame_info(stream)
        assert_equal data.size.to_u64, one_info.frame_content_size,
          "#{name} level #{level} one-shot FCS"
        assert one_info.single_segment?, "#{name} level #{level} one-shot single segment"
        assert_nil stream_info.frame_content_size, "#{name} level #{level} streaming unknown FCS"
        refute stream_info.single_segment?, "#{name} level #{level} streaming non-single"

        one_types = parity_block_types(one)
        stream_types = parity_block_types(stream)
        assert_equal 1, one_types.size, "#{name} level #{level} one-shot single block"
        assert_equal 1, stream_types.size, "#{name} level #{level} streaming single block"
        if compressible
          assert_equal Zstd::BlockType::COMPRESSED, one_types[0],
            "#{name} level #{level} one-shot compressed"
          assert_equal Zstd::BlockType::COMPRESSED, stream_types[0],
            "#{name} level #{level} streaming compressed"
        else
          assert_equal Zstd::BlockType::RAW, one_types[0],
            "#{name} level #{level} one-shot raw"
          assert_equal Zstd::BlockType::RAW, stream_types[0],
            "#{name} level #{level} streaming raw"
        end
      end
    end
  end

  it "differentiates levels consistently in both encoders" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1234_u64)
    io = IO::Memory.new
    while io.pos < 64 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 64 * 1024].dup
    one1 = Zstd::Encoder.new(level: 1, checksum: true).compress(data)
    one3 = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
    stream1 = parity_stream_compress(data, level: 1)
    stream3 = parity_stream_compress(data, level: 3)
    assert one3.size < one1.size, "one-shot level 3 smaller than level 1"
    assert stream3.size < stream1.size, "streaming level 3 smaller than level 1"
    refute_equal one1, one3, "one-shot levels 1 and 3 differ"
    refute_equal stream1, stream3, "streaming levels 1 and 3 differ"
  end

  it "produces byte-identical streaming output across chunkings and caps" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x4321_u64)
    io = IO::Memory.new
    while io.pos < 8192
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 8192].dup
    [1, 3, 9].each do |level|
      bulk = parity_stream_compress(data, level: level, chunk: data.size, output_size: 1 << 20)
      chunk1 = parity_stream_compress(data, level: level, chunk: 1, output_size: 1 << 20)
      chunk7 = parity_stream_compress(data, level: level, chunk: 7, output_size: 13)
      capped1 = parity_stream_capped(data, 1, level: level)
      capped = parity_stream_capped(data, 16_383, level: level)
      assert_equal bulk, chunk1, "level #{level} 1-byte chunking identical"
      assert_equal bulk, chunk7, "level #{level} odd chunking and small cap identical"
      assert_equal bulk, capped1, "level #{level} cap 1 identical"
      assert_equal bulk, capped, "level #{level} cap 16,383 identical"
      assert_equal data, Zstd.decompress(bulk), "level #{level} chunking roundtrip"
    end
  end
end

describe "zstd encoder parity exact-window repeats (issue 95)" do
  it "searches offset == window for power-of-two and non-power-of-two streaming windows" do
    [65_536_u64, 73_728_u64].each do |window|
      w = window.to_i32
      rng = Random.new(0x9501_u64 + window)
      base = Bytes.new(w) { rng.rand(64).to_u8 }
      data = Bytes.new(w + 256)
      data[0, w].copy_from(base)
      data[w, 256].copy_from(base[0, 256])
      chunk = window == 65_536_u64 ? 997 : 333
      cap = window == 65_536_u64 ? 257 : 131
      frame = parity_stream_compress(data, level: 3, chunk: chunk, output_size: cap,
        window_size: window, checksum: true)
      assert_equal data, Zstd.decompress(frame), "streaming window #{window} roundtrip"
      assert_equal data, zstd_cli_decompress(frame), "streaming window #{window} CLI" if zstd_cli
      info = Zstd.frame_info(frame)
      assert_equal window, info.window_size, "streaming window #{window} header"
      sequences = ep_repeat_offset_sequences(frame)
      assert(sequences.any? { |seq| seq[2] == w },
        "streaming window #{window} emits offset == window: #{sequences.map { |seq| seq[2] }.uniq!}")
      assert(sequences.all? { |seq| seq[2] <= w },
        "streaming window #{window} offsets <= window")
    end
  end

  it "searches offset == window in the one-shot dictionary chain path" do
    [65_536_u64, 73_728_u64].each do |window|
      w = window.to_i32
      rng = Random.new(0x9511_u64 + window)
      dictionary = Bytes.new(w) { rng.rand(64).to_u8 }
      input = dictionary.dup
      frame = Zstd::Encoder.new(level: 4, checksum: true, dictionary: dictionary).compress(input)
      assert_equal input, Zstd.decompress(frame, dictionary: dictionary),
        "one-shot window #{window} dictionary roundtrip"
      if zstd_cli
        assert_equal input, parity_cli_decode_with_dictionary(frame, dictionary),
          "one-shot window #{window} CLI dictionary decode"
      end
      info = Zstd.frame_info(frame)
      assert_equal window, info.window_size, "one-shot window #{window} header"
      sequences = ep_repeat_offset_sequences(frame)
      assert(sequences.any? { |seq| seq[2] == w },
        "one-shot window #{window} emits offset == window: #{sequences.map { |seq| seq[2] }.uniq!}")
      assert(sequences.all? { |seq| seq[2] <= w },
        "one-shot window #{window} offsets <= window")
      assert frame.size < input.size // 4,
        "one-shot window #{window} exact-window repeat compresses strongly: #{frame.size}"
    end
  end

  it "traverses the ring boundary without self-link or depth drift" do
    w = 65_536
    rng = Random.new(909_u64)
    data = Bytes.new(w + 4096, 0_u8)
    256.times { |i| data[i] = (rng.rand(64) + 128).to_u8 }
    (256...4096).each { |i| data[i] = (rng.rand(64) + 192).to_u8 }
    (4096...w).each { |i| data[i] = rng.rand(64).to_u8 }
    256.times { |i| data[w + i] = data[i] }
    (w + 256...(w + 4096)).each { |i| data[i] = rng.rand(64).to_u8 }

    boundary = parity_stream_with_flush_split(data, 65_536_u64, w)
    unconflicted = parity_stream_with_flush_split(data, 73_728_u64, w)
    assert_equal data, Zstd.decompress(boundary), "boundary fixture roundtrip"
    info_b = Zstd.frame_info(boundary)
    info_u = Zstd.frame_info(unconflicted)
    assert_equal info_b.header_size, info_u.header_size
    assert_equal boundary.size, unconflicted.size,
      "exact-window boundary encoding size matches unconflicted ring"
    assert_equal boundary[info_b.header_size, boundary.size - info_b.header_size],
      unconflicted[info_u.header_size, unconflicted.size - info_u.header_size],
      "exact-window boundary body matches unconflicted ring (no self-link/depth drift)"
    sequences = ep_repeat_offset_sequences(boundary)
    assert(sequences.any? { |seq| seq[2] == w }, "fixture emits offset == window")
  end
end
