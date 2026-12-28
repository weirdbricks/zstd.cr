require "./spec_helper"

module ZstdEncoderSpecHelpers
  def zstd_encoder_payloads : Array(NamedTuple(name: String, data: Bytes))
    sentence = "The quick brown fox jumps over the lazy dog. "
    payloads = [] of NamedTuple(name: String, data: Bytes)
    payloads << {name: "empty", data: Bytes.empty}
    payloads << {name: "one", data: "a".to_slice.dup}
    payloads << {name: "hello", data: "hello zstd".to_slice.dup}
    payloads << {name: "repetitive", data: ("abc" * 10_000).to_slice.dup}
    payloads << {name: "rle", data: ("q" * 50_000).to_slice.dup}
    payloads << {name: "text", data: (sentence * 2_000).to_slice.dup}
    rng = Random.new(42_u64)
    payloads << {name: "random_50k", data: Bytes.new(50_000) { rng.rand(256).to_u8 }}
    payloads << {name: "binary", data: Bytes.new(256, &.to_u8)}
    payloads << {name: "block_131071", data: Bytes.new(131_071) { |i| ((i // 13) % 256).to_u8 }}
    payloads << {name: "block_131072", data: Bytes.new(131_072) { |i| ((i // 11) % 256).to_u8 }}
    payloads << {name: "block_131073", data: Bytes.new(131_073) { |i| ((i // 17) % 256).to_u8 }}
    payloads << {name: "cross_200k", data: Bytes.new(200_000) { |i| ((i % 200) + (i // 900) % 50).to_u8 }}
    payloads << {name: "cross_300k", data: Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 }}
    rng2 = Random.new(7_u64)
    payloads << {name: "low_entropy", data: Bytes.new(100_000) { rng2.rand(16).to_u8 }}
    payloads
  end

  def zstd_encoder_first_block_header(frame : Bytes) : UInt32
    info = Zstd.frame_info(frame)
    Zstd.read_u24_le(frame, info.header_size)
  end

  def zstd_de_bruijn_sequence(k : Int32, n : Int32) : Array(Int32)
    a = Array(Int32).new(k * n, 0)
    seq = [] of Int32
    zstd_de_bruijn_step(1, 1, k, n, a, seq)
    seq
  end

  def zstd_de_bruijn_step(t : Int32, p : Int32, k : Int32, n : Int32,
                          a : Array(Int32), seq : Array(Int32)) : Nil
    if t > n
      if n % p == 0
        (1..p).each { |i| seq << a[i] }
      end
    else
      a[t] = a[t - p]
      zstd_de_bruijn_step(t + 1, p, k, n, a, seq)
      j = a[t - p] + 1
      while j < k
        a[t] = j
        zstd_de_bruijn_step(t + 1, t, k, n, a, seq)
        j += 1
      end
    end
  end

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

  # Collects the named {ll, of, ml} mode triples of every compressed
  # block in *frame* (for mode-coverage assertions). Each field is the
  # raw 2-bit sequences-section mode for that table type: 0 predefined,
  # 1 RLE, 2 FSE description, 3 repeat of the previous block's table.
  def zstd_sequence_modes(frame : Bytes) : Array(NamedTuple(ll: UInt8, of: UInt8, ml: UInt8))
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

  # Payload whose fused-fast-path literal-length distribution follows the
  # predefined literals-length table closely enough that the cheapest
  # table choice is the predefined one (rather than a custom table).
  def zstd_fused_predefined_payload : Bytes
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
    io.to_slice.dup
  end
end

class Minitest::Spec
  include ZstdEncoderSpecHelpers
end

describe Zstd::Encoder do
  it "roundtrips payloads in process with and without checksum" do
    zstd_encoder_payloads.each do |payload|
      [true, false].each do |checksum|
        encoder = Zstd::Encoder.new(3, checksum)
        compressed = encoder.compress(payload[:data])
        decoder = Zstd::Decoder.new(verify_checksum: checksum)
        decoded = decoder.decompress(compressed)
        assert_equal payload[:data], decoded, "payload=#{payload[:name]} checksum=#{checksum}"
      end
    end
  end

  it "roundtrips every tiny size from 0 to 48 bytes" do
    (0..48).each do |size|
      rng = Random.new(2000_u64 + size.to_u64)
      data = Bytes.new(size) { rng.rand(256).to_u8 }
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert_equal data, Zstd.decompress(compressed), "size=#{size}"
    end
  end

  it "roundtrips across compression levels" do
    data = ("level tuning sample " * 2000).to_slice.dup
    [-5, -1, 1, 3, 9, 19, 22].each do |level|
      compressed = Zstd::Encoder.new(level, true).compress(data)
      assert_equal data, Zstd.decompress(compressed), "level=#{level}"
    end
  end

  it "rejects compression levels outside the allowed range" do
    assert_raises(ArgumentError) { Zstd::Encoder.new(Zstd::MAX_LEVEL + 1) }
    assert_raises(ArgumentError) { Zstd::Encoder.new(Zstd::MIN_LEVEL - 1) }
  end

  it "compresses repetitive and text data to much smaller frames" do
    repetitive = ("abc" * 10_000).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(repetitive)
    assert compressed.size < repetitive.size // 100
    assert_equal repetitive, Zstd.decompress(compressed)

    text = ("The quick brown fox jumps over the lazy dog. " * 2000).to_slice.dup
    text_frame = Zstd::Encoder.new(3, true).compress(text)
    assert text_frame.size < text.size // 10
    assert_equal text, Zstd.decompress(text_frame)
  end

  it "roundtrips large periodic payloads through the fast path" do
    cases = [
      {bytes_of("abcde"), 1_048_576 + 3},
      {bytes_of("0123456789abcdef"), 1_200_000},
      {Bytes.new(256, &.to_u8), 1_048_576 + 7},
    ]
    cases.each do |pattern, size|
      data = Bytes.new(size) { |i| pattern[i % pattern.size] }
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert compressed.size < 512, "pattern=#{pattern.size} size=#{compressed.size}"
      assert_equal data, Zstd.decompress(compressed), "pattern=#{pattern.size}"
      assert_equal data, zstd_cli_decompress(compressed), "pattern=#{pattern.size} CLI" if zstd_cli
    end
  end

  it "compresses 64 KiB periodic payloads to compact frames at all levels" do
    pattern = bytes_of("0123456789abcdef")
    data = Bytes.new(65_536) { |i| pattern[i % pattern.size] }
    [1, 3, 9].each do |level|
      compressed = Zstd::Encoder.new(level, true).compress(data)
      assert compressed.size <= 38, "level=#{level} size=#{compressed.size}"
      assert_equal data, Zstd.decompress(compressed), "level=#{level} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "level=#{level} CLI" if zstd_cli
    end
  end

  it "emits raw-sized frames for 64 KiB high-entropy payloads at all levels" do
    data = random_bytes(65_536, 2027_u64)
    [1, 3, 9].each do |level|
      compressed = Zstd::Encoder.new(level, true).compress(data)
      assert_equal data.size + 14, compressed.size, "level=#{level} size=#{compressed.size}"
      assert_equal data, Zstd.decompress(compressed), "level=#{level} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "level=#{level} CLI" if zstd_cli
    end
  end

  it "roundtrips large non-periodic text payloads through the fused path" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1234_u64)
    io = IO::Memory.new
    while io.pos < 1_048_576
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 1_048_576].dup
    [1, 3].each do |level|
      compressed = Zstd::Encoder.new(level, true).compress(data)
      assert compressed.size < data.size // 3, "level=#{level} size=#{compressed.size}"
      assert_equal data, Zstd.decompress(compressed), "level=#{level} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "level=#{level} CLI" if zstd_cli
    end
  end

  it "does not enter the periodic fast path for near-periodic payloads" do
    rng = Random.new(2026_u64)
    data = Bytes.new(1_048_576) do |i|
      if i < 1024
        i.even? ? 0x61_u8 : 0x62_u8
      else
        rng.rand(256).to_u8
      end
    end
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed)
  end

  it "encodes a repeated single byte as an RLE block" do
    data = ("z" * 50_000).to_slice.dup
    compressed = Zstd::Encoder.new(3, false).compress(data)
    assert_equal data, Zstd.decompress(compressed)
    header = zstd_encoder_first_block_header(compressed)
    assert_equal Zstd::BlockType::RLE, ((header >> 1) & 3_u32).to_u8
    assert_equal 1_u32, header & 1_u32
    assert_equal 50_000, (header >> 3).to_i32
    assert compressed.size < 32
  end

  it "emits a minimal RLE frame for 64 KiB zeros at level 1" do
    data = Bytes.new(65_536, 0_u8)
    compressed = Zstd::Encoder.new(1, true).compress(data)
    assert_equal 15, compressed.size
    header = zstd_encoder_first_block_header(compressed)
    assert_equal Zstd::BlockType::RLE, ((header >> 1) & 3_u32).to_u8
    assert_equal 1_u32, header & 1_u32
    assert_equal 65_536, (header >> 3).to_i32
    assert_equal data, Zstd.decompress(compressed)
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "writes minimal frame headers with matching content sizes" do
    [0, 1, 255, 256, 1000, 65_791, 65_792, 131_072].each do |size|
      data = Bytes.new(size, 0_u8)
      frame = Zstd::Encoder.new(3, true).compress(data)
      assert_equal Zstd::MAGIC, Zstd.read_u32_le(frame, 0), "size=#{size}"
      info = Zstd.frame_info(frame)
      assert_equal size.to_u64, info.frame_content_size, "size=#{size}"
      assert info.content_checksum?, "size=#{size}"
      assert info.single_segment?, "size=#{size}"
      assert_equal size.to_u64, info.window_size, "size=#{size}"
      expected_flag = size <= 255 ? 0_u8 : (size <= 65_791 ? 1_u8 : 2_u8)
      assert_equal expected_flag, info.frame_content_size_flag, "size=#{size}"
      assert_equal data, Zstd.decompress(frame), "size=#{size}"

      no_check = Zstd::Encoder.new(3, false).compress(data)
      refute Zstd.frame_info(no_check).content_checksum?, "size=#{size}"
      assert_equal data, Zstd.decompress(no_check), "size=#{size}"
    end
  end

  it "appends the optional content checksum" do
    data = "checksum check payload".to_slice.dup
    with_sum = Zstd::Encoder.new(3, true).compress(data)
    without_sum = Zstd::Encoder.new(3, false).compress(data)
    assert_equal without_sum.size + 4, with_sum.size
    assert Zstd.frame_info(with_sum).content_checksum?
    refute Zstd.frame_info(without_sum).content_checksum?
    assert_equal data, Zstd.decompress(with_sum)
    assert_equal data, Zstd.decompress(without_sum)
  end

  it "accepts String input directly" do
    text = "string encoder input " * 50
    compressed = Zstd::Encoder.new(3, true).compress(text)
    assert_equal text.to_slice.dup, Zstd.decompress(compressed)
  end

  it "is deterministic for identical inputs and settings" do
    data = ("deterministic sample " * 1500).to_slice.dup
    first = Zstd::Encoder.new(3, true).compress(data)
    second = Zstd::Encoder.new(3, true).compress(data)
    assert_equal first, second
  end

  it "produces frames the zstd CLI decodes" do
    skip "zstd CLI not installed" unless zstd_cli
    zstd_encoder_payloads.each do |payload|
      [true, false].each do |checksum|
        compressed = Zstd.compress(payload[:data], 3, checksum)
        assert_equal payload[:data], zstd_cli_decompress(compressed),
          "payload=#{payload[:name]} checksum=#{checksum}"
      end
    end
  end

  it "produces CLI-decodable frames at several levels" do
    skip "zstd CLI not installed" unless zstd_cli
    data = ("cli level sample " * 3000).to_slice.dup
    [-5, -1, 1, 3, 9, 19, 22].each do |level|
      compressed = Zstd.compress(data, level, true)
      assert_equal data, zstd_cli_decompress(compressed), "level=#{level}"
    end
  end

  it "uses Huffman literals for low-repetition ASCII data" do
    rng = Random.new(123_u64)
    alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,\n"
    data = Bytes.new(60_000) { alphabet.byte_at(rng.rand(alphabet.bytesize)).to_u8 }
    phrase = "repeated marker phrase!!"
    pos = 1000
    while pos + phrase.bytesize < data.size
      data[pos, phrase.bytesize].copy_from(phrase.to_slice)
      pos += 2048
    end
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size < data.size
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = compressed[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "emits single-stream Huffman literals for small skewed literal blocks" do
    sequence = zstd_de_bruijn_sequence(8, 3)
    prefix = Bytes.new(400) { |i| (97 + sequence[i]).to_u8 }
    io = IO::Memory.new
    6.times { io.write(prefix) }
    data = io.to_slice.dup
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size < prefix.size
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = compressed[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8
    assert_equal 0_u8, (first_literal_byte >> 2) & 3_u8
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "emits a non-single-segment frame above eight MiB" do
    data = Bytes.new(8 * 1024 * 1024 + 17) { |i| (i % 256).to_u8 }
    compressed = Zstd.compress(data)
    info = Zstd.frame_info(compressed)
    refute info.single_segment?
    assert_equal 8_u64 * 1024_u64 * 1024_u64, info.window_size
    assert_equal data.size.to_u64, info.frame_content_size
    assert_equal data, Zstd.decompress(compressed)
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "emits repeat offset code 3 for a match at the initial r3" do
    # Period 8 with literals first: the first match has offset 8,
    # which is the initial r3, so it must be emitted as code 3
    # (ll > 0). Repeating the same period later reuses r1 via code 1.
    data = ("abcdefgh" * 50 + "abcdefgh").to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "initial r3 roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    assert_equal [{8, 3, 8}], sequences, "initial r3 emitted as repeat code 3"
  end

  it "emits repeat offset code 2 for a match at the initial r2" do
    # Period 4: the first match has offset 4, the initial r2, so it
    # must be emitted as code 2 with nonzero literals length.
    data = ("abcd" * 20_000).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "initial r2 roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    assert_equal [{4, 2, 4}], sequences, "initial r2 emitted as repeat code 2"
  end

  it "emits repeat offset code 1 for a match at offset one" do
    # A byte repeated after a single different byte produces offset-1
    # matches; the first one is the initial r1 (code 1, ll > 0) and
    # later ll == 0 offset-1 matches resolve through r1 as well.
    io = IO::Memory.new
    io.write(("x" * 300).to_slice)
    io.write_byte('y'.ord.to_u8)
    io.write(("x" * 300).to_slice)
    data = io.to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "offset one roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    assert_equal([{1, 1, 1}, {1, 24, 21}, {0, 1, 1}], sequences,
      "offset one emitted as repeat code 1")
  end

  it "emits repeat codes for repeated offsets with zero literals" do
    # Alternating periods: after both offsets enter the repeat
    # history, consecutive matches have literals_length == 0 and
    # must reuse the repeat slots (code 1 under the ll == 0 rules
    # selects r2, which is exactly how the alternation resolves).
    data = (("abcdefgh" * 500) + ("xyz12345" * 500) +
            ("abcdefgh" * 500) + ("xyz12345" * 500)).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "ll0 repeated offsets roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    assert_equal [{8, 3, 8}, {8, 1, 8}, {0, 4067, 4064}, {0, 1, 8}, {0, 8003, 8000}],
      sequences, "ll0 matches reuse repeat offsets"
    ll_zero = sequences.select { |seq| seq[0] == 0 }
    assert_equal [4067, 1, 8003], ll_zero.map { |seq| seq[1] }, "ll0 offset values"
    assert_equal [4064, 8, 8000], ll_zero.map { |seq| seq[2] }, "ll0 resolved offsets"
  end

  it "handles zero literals with the r1 minus one rule" do
    # After an explicit offset of 8 enters r1, a ll == 0 match at
    # offset 7 (r1 - 1) is only expressible as repeat code 3 under
    # the ll == 0 rules; the encoder must either emit code 3 (which
    # the decoder resolves to r1 - 1) or an explicit offset, and
    # either way the frame must decode. This corpus drives the
    # match finder through consecutive ll == 0 sequences.
    data = (("abcdefgh" * 100) + "ZZ" + ("abcdefgh" * 100) +
            "ZZ" + ("abcdefgh" * 100)).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "r1 minus one roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    ll_zero = sequences.select { |seq| seq[0] == 0 }
    assert ll_zero.size >= 1, "ll0 sequences present: #{sequences.inspect}"
    ll_zero.each do |seq|
      assert seq[2] > 0, "ll0 resolved offset positive: #{seq.inspect}"
      refute(seq[1] == 3 && seq[2] == 0, "code 3 under ll0 never resolves to 0: #{seq.inspect}")
    end
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "resolves every emitted offset under independent decoder simulation" do
    payloads = [
      ("abc" * 10_000).to_slice.dup,
      ("abcd" * 20_000).to_slice.dup,
      (("abcdefgh" * 500) + ("xyz12345" * 500) + ("abcdefgh" * 500)).to_slice.dup,
      ("The quick brown fox jumps over the lazy dog. " * 5000).to_slice.dup,
      Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 },
      ("hello world, hello zstd, hello world! " * 3000).to_slice.dup,
    ]
    all_codes = [] of Int32
    payloads.each_with_index do |data, payload_index|
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert_equal data, Zstd.decompress(compressed), "payload #{payload_index} roundtrip"
      sequences = zstd_repeat_offset_sequences(compressed)
      refute sequences.empty?, "payload #{payload_index} has sequences"
      sequences.each do |ll_len, offset_value, resolved|
        assert resolved > 0, "payload #{payload_index} resolved offset positive"
        assert resolved <= data.size, "payload #{payload_index} resolved offset in range"
        assert offset_value >= 1, "payload #{payload_index} offset value positive"
        _ = ll_len
      end
      codes = sequences.map { |seq| seq[1] }
      all_codes.concat(codes)
    end
    assert(all_codes.any? { |code| code >= 1 && code <= 3 },
      "corpus emits repeat codes: #{all_codes.inspect}")
  end

  it "persists repeat state across blocks within one frame" do
    # 300 KiB at period 8 spans three blocks; the first match of
    # blocks 2 and 3 has ll > 0 and offset 8 == r1, so it must be
    # emitted as repeat code 1 only if state persisted across
    # the block boundary (a fresh {1, 4, 8} would need code 3).
    data = Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 }
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "cross-block roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    assert_equal [{8, 3, 8}, {0, 11, 8}, {0, 1, 8}], sequences,
      "repeat state persists across blocks"
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "improves compression ratio on periodic data via repeat offsets" do
    # Alternating two periods reuses the same two offsets with
    # ll == 0; repeat codes cost 0 extra bits, while explicit
    # offsets cost ~14 bits each. Compare against the pre-repeat
    # baseline size for this corpus (explicit offsets only).
    data = (("abcdefgh" * 2000) + ("ABCDEFGH" * 2000) +
            ("abcdefgh" * 2000) + ("ABCDEFGH" * 2000)).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "ratio corpus roundtrip"
    sequences = zstd_repeat_offset_sequences(compressed)
    assert_equal 5, sequences.size, "ratio corpus sequence count #{sequences.inspect}"
    assert_equal [3, 1, 16067, 1, 32003], sequences.map { |seq| seq[1] },
      "ratio corpus offset values"
    # Explicit-only emission of these sequences was 58 bytes;
    # repeat codes bring the frame to 55 bytes.
    assert compressed.size <= 55,
      "repeat offsets shrink periodic frame (size=#{compressed.size})"
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "produces CLI decodable frames using repeat offsets" do
    skip "zstd CLI not installed" unless zstd_cli
    payloads = [
      ("abcd" * 20_000).to_slice.dup,
      (("abcdefgh" * 500) + ("xyz12345" * 500) + ("abcdefgh" * 500) +
       ("xyz12345" * 500)).to_slice.dup,
      Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 },
    ]
    payloads.each_with_index do |data, index|
      compressed = Zstd::Encoder.new(3, true).compress(data)
      sequences = zstd_repeat_offset_sequences(compressed)
      assert(sequences.any? { |seq| seq[1] >= 1 && seq[1] <= 3 },
        "payload #{index} uses repeat codes")
      assert_equal data, zstd_cli_decompress(compressed),
        "CLI decodes repeat-offset frame #{index}"
      assert_equal data, Zstd.decompress(compressed), "decoder roundtrip #{index}"
    end
  end
end

describe "Zstd::Encoder custom FSE sequence tables" do
  it "roundtrips skewed distributions through custom FSE tables" do
    rng = Random.new(777_u64)
    payloads = [
      Bytes.new(120_000) { (97 + ((rng.rand(4) * rng.rand(4)) % 8)).to_u8 },
      Bytes.new(90_000) { |i| ((i * 31 + rng.rand(3)) % 173).to_u8 },
      ("alpha beta gamma delta " * 4000).to_slice.dup,
    ]
    payloads.each_with_index do |data, index|
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert_equal data, Zstd.decompress(compressed), "payload #{index} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "payload #{index} CLI" if zstd_cli
    end
  end

  it "roundtrips single-symbol sequence distributions" do
    data = ("abcdefgh" * 20_000).to_slice.dup
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "single-symbol roundtrip"
    assert_equal data, zstd_cli_decompress(compressed), "single-symbol CLI" if zstd_cli
  end

  it "selects predefined LL tables through the fused fast path" do
    data = zstd_fused_predefined_payload
    [1, 3].each do |level|
      compressed = Zstd::Encoder.new(level, true).compress(data)
      modes = zstd_sequence_modes(compressed)
      refute modes.empty?, "level=#{level} modes present"
      assert_equal 0_u8, modes.first[:ll],
        "level=#{level} fused path selects predefined LL table: #{modes.inspect}"
      assert_equal data, Zstd.decompress(compressed), "level=#{level} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "level=#{level} CLI" if zstd_cli
    end
  end

  it "emits repeat sequence table mode for later blocks" do
    data = Bytes.new(300_000) { |i| (97 + (i % 8)).to_u8 }
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed), "repeat-table roundtrip"
    modes = zstd_sequence_modes(compressed)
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
    assert_equal data, zstd_cli_decompress(compressed), "repeat-table CLI" if zstd_cli
  end

  it "decodes emitted custom and RLE table frames with the CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    payloads = [
      ("The quick brown fox jumps over the lazy dog. " * 3000).to_slice.dup,
      Bytes.new(200_000) { |i| (65 + (i % 26)).to_u8 },
      Bytes.new(150_000) { |i| ((i % 220) + 20).to_u8 },
    ]
    payloads.each_with_index do |data, index|
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert_equal data, zstd_cli_decompress(compressed), "CLI payload #{index}"
      assert_equal data, Zstd.decompress(compressed), "decoder payload #{index}"
    end
  end
end

describe "Zstd::Encoder full-range Huffman literals" do
  it "uses Huffman literals for skewed bytes above 128" do
    rng = Random.new(2024_u64)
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
    compressed = Zstd::Encoder.new(3, true).compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size < data.size, "expected Huffman compression for skewed >128 data"
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = compressed[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8, "expected Huffman literals"
    tree_header = compressed[info.header_size + 4]
    assert tree_header < 128_u8, "expected FSE-compressed Huffman tree, got header #{tree_header}"
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "roundtrips alphabets of 2 to 256 symbols through the frame encoder" do
    [2, 3, 17, 129, 256].each do |count|
      rng = Random.new(3000_u64 + count.to_u64)
      start = count >= 200 ? 0 : 256 - count
      data = Bytes.new(48_000) { (start + rng.rand(count)).to_u8 }
      compressed = Zstd.compress(data)
      assert_equal data, Zstd.decompress(compressed), "alphabet #{count} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "alphabet #{count} CLI" if zstd_cli
    end
  end

  it "selects raw literals when Huffman coding would not shrink" do
    rng = Random.new(2025_u64)
    data = Bytes.new(60_000) { rng.rand(256).to_u8 }
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size >= data.size - 64, "expected near-raw size-selection output"
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    refute_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "decodes structured full-range payloads with the CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    payloads = [
      Bytes.new(90_000) { |i| (128 + (i % 128)).to_u8 },
      Bytes.new(40_000) { |i| (200 + (i % 56)).to_u8 },
      Bytes.new(70_000) { |i| (i % 2 == 0 ? 0xAA_u8 : 0x55_u8) },
    ]
    payloads.each_with_index do |data, index|
      compressed = Zstd::Encoder.new(3, true).compress(data)
      assert_equal data, zstd_cli_decompress(compressed), "CLI payload #{index}"
      assert_equal data, Zstd.decompress(compressed), "decoder payload #{index}"
    end
  end
end

describe "Zstd::Encoder small fast path and incompressible gate" do
  it "compresses 64 KiB text-like input at levels 1 and 3" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1234_u64)
    io = IO::Memory.new
    while io.pos < 65_536
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 65_536].dup
    [1, 3].each do |level|
      compressed = Zstd::Encoder.new(level: level, checksum: true).compress(data)
      assert compressed.size < 11_500, "level #{level} small fast path ratio"
      assert_equal data, Zstd.decompress(compressed), "level #{level} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "level #{level} CLI" if zstd_cli
    end
  end

  it "emits raw blocks for large incompressible input at all levels" do
    rng = Random.new(0xBEEF_u64)
    data = Bytes.new(1_048_576) { rng.rand(256).to_u8 }
    [1, 3, 9].each do |level|
      compressed = Zstd::Encoder.new(level: level, checksum: true).compress(data)
      info = Zstd.frame_info(compressed)
      pos = info.header_size
      blocks = 0
      loop do
        header = Zstd.read_u24_le(compressed, pos)
        pos += 3
        block_type = ((header >> 1) & 3_u32).to_u8
        assert_equal Zstd::BlockType::RAW, block_type, "level #{level} block #{blocks}"
        pos += (header >> 3).to_i32
        blocks += 1
        break if (header & 1_u32) != 0
      end
      assert blocks >= 8, "expected multiple raw blocks at level #{level}"
      assert compressed.size <= data.size + 64, "level #{level} raw frame overhead"
      assert_equal data, Zstd.decompress(compressed), "level #{level} roundtrip"
      assert_equal data, zstd_cli_decompress(compressed), "level #{level} CLI" if zstd_cli
    end
  end

  it "keeps repeated high-entropy blocks compressible" do
    rng = Random.new(42_u64)
    block = Bytes.new(262_144) { rng.rand(256).to_u8 }
    data = block + block + block + block
    compressed = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
    assert compressed.size < data.size // 2, "repeated block should compress"
    assert_equal data, Zstd.decompress(compressed)
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "reuses cached FSE plans across varying payloads safely" do
    encoder = Zstd::Encoder.new(level: 3, checksum: true)
    rng = Random.new(99_u64)
    payloads = [
      ("alpha beta gamma " * 4_000).to_slice.dup,
      Bytes.new(40_000) { |i| (97 + (i % 7)).to_u8 },
      Bytes.new(40_000) { rng.rand(128).to_u8 },
    ]
    payloads.each_with_index do |data, index|
      compressed = encoder.compress(data)
      assert_equal data, Zstd.decompress(compressed), "payload #{index} roundtrip"
    end
  end
end

describe "Zstd::Encoder fast-path reuse state isolation" do
  it "clears fast-path hash state between frames on a reused encoder" do
    # The first 65,536-byte high-entropy frame enters the level-1 fast
    # path and records the hash at P1 (visited by its scan). The second
    # frame has an early T-byte match at T that jumps the scan over
    # [T, 2T), so P1 is never visited or hashed in that frame; its key
    # reappears at P2 (visited) and at P1 - T inside the copied source.
    # A stale head entry from the first frame would select P1 as the
    # candidate for P2; a fresh encoder finds no match there.
    t = 8234
    p1 = 8363
    p2 = 16_570
    seg_len = 64

    rng = Random.new(12_345_u64)
    first = Bytes.new(65_536) { rng.rand(256).to_u8 }
    seg = first[p1, seg_len].dup

    rng2 = Random.new(999_u64)
    second = Bytes.new(65_536) { rng2.rand(256).to_u8 }
    second[p1 - t, seg_len].copy_from(seg)
    second[t, t].copy_from(second[0, t].dup)
    second[p2, seg_len].copy_from(seg)

    encoder = Zstd::Encoder.new(level: 1, checksum: true)
    first_reused = encoder.compress(first)
    second_reused = encoder.compress(second)
    second_again = encoder.compress(second)
    fresh = Zstd::Encoder.new(level: 1, checksum: true)
    second_fresh = fresh.compress(second)

    assert_equal second_fresh, second_reused,
      "reused fast-path second frame matches fresh encoder"
    assert_equal second_fresh, second_again,
      "repeated reuse stays deterministic"
    assert_equal first, Zstd.decompress(first_reused), "first reused roundtrip"
    assert_equal second, Zstd.decompress(second_reused), "second reused roundtrip"
  end

  it "matches fresh output for a different pair of fast-path inputs" do
    rng = Random.new(77_u64)
    text = IO::Memory.new
    while text.pos < 65_536
      rng.rand(200).times { |i| text.write_byte((97 + (i % 26)).to_u8) }
      text.write_byte(32_u8)
    end
    first = text.to_slice[0, 65_536].dup
    second = Bytes.new(65_536) { rng.rand(256).to_u8 }
    second[0, 8192].copy_from(second[32_768, 8192])
    second[16_384, 4096].copy_from(first[0, 4096])

    encoder = Zstd::Encoder.new(level: 1, checksum: true)
    encoder.compress(first)
    reused = encoder.compress(second)
    fresh = Zstd::Encoder.new(level: 1, checksum: true).compress(second)

    assert_equal fresh, reused, "second frame matches fresh encoder"
    assert_equal second, Zstd.decompress(reused), "second frame roundtrip"
  end
end

describe "Zstd::Encoder match-chain ring and incompressibility probe bounds" do
  it "finds long matches at offsets beyond the old hash-chain ring size" do
    block_size = 200_000
    rng = Random.new(0x72_u64)
    # A 32-symbol alphabet stays below the high-entropy flat-scan gate so
    # the hash-chain matcher runs, while 8-byte keys stay unique enough
    # that the only long match for the second copy is across 200,000 bytes.
    block = Bytes.new(block_size) { rng.rand(32).to_u8 }
    data = Bytes.new(block_size * 2)
    data[0, block_size].copy_from(block)
    data[block_size, block_size].copy_from(block)

    # Level 9 takes the hash-chain matcher; the second copy repeats at
    # offset 200,000, larger than the old 131,072-entry `prev` ring.
    compressed = Zstd::Encoder.new(level: 9, checksum: true).compress(data)
    assert compressed.size < data.size * 5 // 8,
      "second copy should compress via a match beyond the old ring size"
    assert_equal data, Zstd.decompress(compressed), "roundtrip"
    assert_equal data, zstd_cli_decompress(compressed), "CLI roundtrip" if zstd_cli
  end

  it "caps collision probes in the incompressibility gate and falls back safely" do
    size = 524_288
    samples = 8192
    step = size // samples
    data = Bytes.new(size, 0_u8)

    # Construct 8,192 distinct 64-bit keys that all map to hash slot 0
    # under the encoder's multiplicative hash, with uniform low bytes
    # so the byte-entropy test passes. The zero gap after each key makes
    # the input compressible via ordinary length-56 zero matches.
    mult = 0x9E37_79B1_85EB_CA87_u64
    inv = 1_u64
    6.times { inv &*= 2_u64 &- mult &* inv }
    samples.times do |i|
      low_byte = (i % 256).to_u64
      k_low = (low_byte * (mult & 0xFF_u64)) & 0xFF_u64
      k = k_low &+ (256_u64 * ((i // 256) + 1).to_u64)
      key = k &* inv
      IO::ByteFormat::LittleEndian.encode(key, data[i * step, 8])
    end

    # A probe bound abandons fast-raw classification, so the normal
    # matcher sees the zero runs and compresses well. Unbounded probing
    # would accept this input as incompressible and emit raw blocks.
    compressed = Zstd::Encoder.new(level: 9, checksum: true).compress(data)
    assert compressed.size < size // 2,
      "excess probe displacement should fall back to normal compression"
    assert_equal data, Zstd.decompress(compressed), "roundtrip"
    assert_equal data, zstd_cli_decompress(compressed), "CLI roundtrip" if zstd_cli
  end
end

describe "Zstd::Encoder periodic short tails (issue 88)" do
  it "roundtrips periodic inputs whose final block is 1 or 2 bytes" do
    pattern = bytes_of("abcdefgh")
    [131_073, 262_146].each do |size|
      data = Bytes.new(size) { |i| pattern[i % pattern.size] }
      frame = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
      assert_equal data, Zstd.decompress(frame), "size=#{size} roundtrip"
      assert_equal data, zstd_cli_decompress(frame), "size=#{size} CLI" if zstd_cli

      # The short tail must be emitted as a raw block rather than
      # compacted into an invalid match_length < 3 sequence.
      info = Zstd.frame_info(frame)
      pos = info.header_size
      blocks = [] of {Bool, UInt8, Int32}
      loop do
        header = Zstd.read_u24_le(frame, pos)
        pos += 3
        last = (header & 1_u32) != 0
        btype = ((header >> 1) & 3_u32).to_u8
        bsize = (header >> 3).to_i32
        blocks << {last, btype, bsize}
        pos += btype == 1_u8 ? 1 : bsize
        break if last
      end
      tail = size % Zstd::MAX_BLOCK_SIZE
      assert blocks.size >= 2, "size=#{size} spans multiple blocks"
      last_block = blocks.last
      assert last_block[0], "size=#{size} last block flagged last"
      assert_equal Zstd::BlockType::RAW, last_block[1], "size=#{size} short tail is raw"
      assert_equal tail, last_block[2], "size=#{size} raw tail size"
    end
  end
end

describe "Zstd::Encoder fast tier levels and repeat offsets (issue 89)" do
  it "differentiates levels 1 2 and 3 and shrinks level 3 versus level 1" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(6201_u64)
    io = IO::Memory.new
    while io.pos < 512 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 512 * 1024].dup

    level1 = Zstd::Encoder.new(level: 1, checksum: true).compress(data)
    level2 = Zstd::Encoder.new(level: 2, checksum: true).compress(data)
    level3 = Zstd::Encoder.new(level: 3, checksum: true).compress(data)

    [level1, level2, level3].each_with_index do |frame, index|
      assert_equal data, Zstd.decompress(frame), "level #{index + 1} roundtrip"
      assert_equal data, zstd_cli_decompress(frame), "level #{index + 1} CLI" if zstd_cli
    end
    refute_equal level1, level2, "levels 1 and 2 are distinct"
    refute_equal level2, level3, "levels 2 and 3 are distinct"
    refute_equal level1, level3, "levels 1 and 3 are distinct (no inert level knob)"
    assert level3.size <= level2.size, "level 3 is not larger than level 2: #{level3.size} vs #{level2.size}"
    assert level2.size <= level1.size, "level 2 improves on level 1: #{level2.size} vs #{level1.size}"
    assert level3.size < level1.size * 95 // 100,
      "level 3 should shrink versus level 1: #{level3.size} vs #{level1.size}"
  end

  it "emits repeat-offset codes from the fast scanner at level 1" do
    rng = Random.new(4242_u64)
    pattern = Bytes.new(4096) { rng.rand(64).to_u8 }
    io = IO::Memory.new
    16.times do
      io.write(pattern)
      io.write(Bytes.new(64) { rng.rand(64).to_u8 })
    end
    data = io.to_slice.dup
    frame = Zstd::Encoder.new(level: 1, checksum: true).compress(data)
    assert_equal data, Zstd.decompress(frame), "fast scanner repeat roundtrip"
    assert_equal data, zstd_cli_decompress(frame), "fast scanner repeat CLI" if zstd_cli
    sequences = zstd_repeat_offset_sequences(frame)
    assert(sequences.any? { |seq| seq[1] >= 1 && seq[1] <= 3 },
      "fast scanner emits repeat-offset codes: #{sequences.inspect}")
    assert(sequences.all? { |seq| seq[2] <= data.size },
      "fast scanner offsets in range")
  end

  it "stays within a bounded factor of zstd -3 on a text-like corpus" do
    skip "zstd CLI not installed" unless zstd_cli
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(6201_u64)
    io = IO::Memory.new
    while io.pos < 256 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 256 * 1024].dup
    ours = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
    cli = zstd_cli_compress(data, ["-3"])
    assert ours.size <= cli.size * 11 // 10,
      "level 3 ratio gap versus zstd -3: ours=#{ours.size} cli=#{cli.size}"
  end
end

class EncoderRingProbe < Zstd::Encoder
  def chain_ring_capacity : Int32
    super
  end
end

describe "Zstd::Encoder fused literal selection and chain allocation (issue 96)" do
  it "uses Huffman literals for <=16_384 skewed literals in the fused path" do
    prefix_len = 12_000
    token = Bytes.new(16) { |i| (i % 4).to_u8 }
    rng = Random.new(0x5EED_u64)
    data = Bytes.new(65_536) do |i|
      i < prefix_len ? rng.rand(16).to_u8 : token[(i - prefix_len) % 16]
    end
    frame = Zstd::Encoder.new(level: 1, checksum: true).compress(data)
    assert_equal data, Zstd.decompress(frame), "skewed literal roundtrip"
    assert_equal data, zstd_cli_decompress(frame), "skewed literal CLI" if zstd_cli

    info = Zstd.frame_info(frame)
    pos = info.header_size
    header = Zstd.read_u24_le(frame, pos)
    assert_equal Zstd::BlockType::COMPRESSED, ((header >> 1) & 3_u32).to_u8,
      "single compressed block"
    payload = frame[pos + 3, (header >> 3).to_i32]
    lit_type = payload[0] & 3_u8
    assert_equal 2_u8, lit_type,
      "skewed small literal block should pick Huffman, not raw"
    assert frame.size < data.size // 8, "skewed literals compress well"
  end

  it "reuses the chain ring across encodes and matches a fresh encoder" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1717_u64)
    io = IO::Memory.new
    while io.pos < 256 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 256 * 1024].dup
    encoder = Zstd::Encoder.new(level: 4, checksum: true)
    first = encoder.compress(data)
    second = encoder.compress(data)
    fresh = Zstd::Encoder.new(level: 4, checksum: true).compress(data)
    assert_equal fresh, first, "first frame matches fresh encoder"
    assert_equal fresh, second, "reused frame matches fresh encoder"
    assert_equal data, Zstd.decompress(second), "reused roundtrip"
  end

  it "sizes the chain ring to the effective window for 256 KiB input" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1818_u64)
    io = IO::Memory.new
    while io.pos < 256 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 256 * 1024].dup
    encoder = EncoderRingProbe.new(level: 4, checksum: true)
    frame = encoder.compress(data)
    assert_equal data, Zstd.decompress(frame), "allocation fixture roundtrip"
    ring_entries = encoder.chain_ring_capacity
    assert ring_entries > 0, "chain ring was allocated"
    assert ring_entries <= data.size,
      "chain ring (#{ring_entries}) grows only to the effective window, not 8M entries"
    assert ring_entries < (1 << 20), "ring far smaller than the 8 MiB window-sized ring"
  end
end

describe "Zstd::Encoder chain ring allocation guard (issue 96)" do
  # GC.stats.total_bytes is process-wide; quiesce other tests while measuring.
  exclusive!

  it "allocates far less than the window-sized chain ring for 256 KiB input" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1818_u64)
    io = IO::Memory.new
    while io.pos < 256 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 256 * 1024].dup
    encoder = Zstd::Encoder.new(level: 4, checksum: true)
    GC.collect
    before = GC.stats.total_bytes
    frame = encoder.compress(data)
    after = GC.stats.total_bytes
    assert after >= before, "GC total_bytes moved backwards"
    allocated = after - before
    limit = 8_u64 * 1024_u64 * 1024_u64
    assert allocated <= limit,
      "256 KiB level 4 compress allocated #{allocated} bytes (limit #{limit}; catches 8M-entry ring)"
    assert_equal data, Zstd.decompress(frame), "allocation fixture roundtrip"
  end
end
