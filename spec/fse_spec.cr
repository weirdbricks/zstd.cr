require "./spec_helper"

module FseSpecHelpers
  def assert_fse_entry(table : Zstd::FSE::DecodeTable, state : Int32,
                       symbol : Int32, nb_bits : Int32, baseline : Int32) : Nil
    entry = table[state]
    assert_equal symbol, entry.symbol, "symbol at state #{state}"
    assert_equal nb_bits, entry.nb_bits, "nb_bits at state #{state}"
    assert_equal baseline, entry.baseline, "baseline at state #{state}"
  end

  def assert_same_entries(left : Zstd::FSE::DecodeTable,
                          right : Zstd::FSE::DecodeTable) : Nil
    assert_equal right.entries.size, left.entries.size
    left.entries.each_with_index do |entry, i|
      other = right.entries[i]
      assert_equal other.symbol, entry.symbol, "symbol at #{i}"
      assert_equal other.nb_bits, entry.nb_bits, "nb_bits at #{i}"
      assert_equal other.baseline, entry.baseline, "baseline at #{i}"
    end
  end

  def assert_entries_from(slice : Slice(Zstd::FSE::Entry), start : Int32,
                          symbol : Int32, nb_bits : Int32, baseline : Int32) : Nil
    i = start
    while i < slice.size
      entry = slice[i]
      assert_equal symbol, entry.symbol, "sentinel symbol at #{i}"
      assert_equal nb_bits, entry.nb_bits, "sentinel nb_bits at #{i}"
      assert_equal baseline, entry.baseline, "sentinel baseline at #{i}"
      i += 1
    end
  end

  def assert_int_values_from(slice : Slice(Int32), start : Int32, value : Int32) : Nil
    i = start
    while i < slice.size
      assert_equal value, slice[i], "sentinel int at #{i}"
      i += 1
    end
  end

  def assert_u32_values_from(slice : Slice(UInt32), start : Int32, value : UInt32) : Nil
    i = start
    while i < slice.size
      assert_equal value, slice[i], "sentinel u32 at #{i}"
      i += 1
    end
  end

  def entry_buffer(size : Int32, symbol : Int32 = 0, nb_bits : Int32 = 0,
                   baseline : Int32 = 0) : Slice(Zstd::FSE::Entry)
    Slice(Zstd::FSE::Entry).new(size) { Zstd::FSE::Entry.new(symbol, nb_bits, baseline) }
  end
end

class Minitest::Spec
  include FseSpecHelpers
end

describe "Zstd::FSE DecodeTable" do
  it "builds a decoding table from a normalized distribution" do
    table = Zstd::FSE::DecodeTable.from_normalized([2, 1, 1], 2)
    assert_equal 2, table.accuracy_log
    assert_equal 2, table.max_symbol
    assert_equal 4, table.entries.size
    assert_fse_entry(table, 0, 0, 1, 0)
    assert_fse_entry(table, 1, 0, 1, 2)
    assert_fse_entry(table, 2, 1, 2, 0)
    assert_fse_entry(table, 3, 2, 2, 0)
  end

  it "places -1 probabilities at high states with full state resets" do
    table = Zstd::FSE::DecodeTable.from_normalized([-1, 2, 1], 2)
    assert_equal 2, table.accuracy_log
    assert_equal 2, table.max_symbol
    assert_equal 4, table.entries.size
    assert_fse_entry(table, 0, 1, 1, 0)
    assert_fse_entry(table, 1, 1, 1, 2)
    assert_fse_entry(table, 2, 2, 2, 0)
    assert_fse_entry(table, 3, 0, 2, 0)
  end

  it "rejects invalid accuracy logs and distributions" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE::DecodeTable.from_normalized([1, 1], 0)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE::DecodeTable.from_normalized([1], 16)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE::DecodeTable.from_normalized([] of Int32, 2)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE::DecodeTable.from_normalized([1, 1], 2)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE::DecodeTable.from_normalized([-2, 4], 2)
    end
  end

  it "builds RLE tables with a fixed state" do
    table = Zstd::FSE::DecodeTable.rle(42)
    assert_equal 0, table.accuracy_log
    assert_equal 42, table.max_symbol
    assert_equal 1, table.entries.size
    assert_fse_entry(table, 0, 42, 0, 0)
    state = 0
    3.times do
      entry = table[state]
      assert_equal 42, entry.symbol
      state = entry.baseline + 0
      assert_equal 0, state
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE::DecodeTable.rle(-1)
    end
  end
end

describe "Zstd::FSE predefined tables" do
  it "builds the literals length table matching RFC Appendix A" do
    table = Zstd::FSE::DecodeTable.predefined_literals_length
    assert_equal 6, table.accuracy_log
    assert_equal 35, table.max_symbol
    assert_equal 64, table.entries.size
    assert_fse_entry(table, 0, 0, 4, 0)
    assert_fse_entry(table, 1, 0, 4, 16)
    assert_fse_entry(table, 2, 1, 5, 32)
    assert_fse_entry(table, 22, 0, 4, 32)
    assert_fse_entry(table, 26, 5, 5, 0)
    assert_fse_entry(table, 27, 7, 5, 32)
    assert_fse_entry(table, 38, 25, 4, 0)
    assert_fse_entry(table, 39, 25, 4, 16)
    assert_fse_entry(table, 43, 0, 4, 48)
    assert_fse_entry(table, 52, 12, 5, 32)
    assert_fse_entry(table, 60, 35, 6, 0)
    assert_fse_entry(table, 63, 32, 6, 0)
  end

  it "builds the match length table matching RFC Appendix A" do
    table = Zstd::FSE::DecodeTable.predefined_match_length
    assert_equal 6, table.accuracy_log
    assert_equal 52, table.max_symbol
    assert_equal 64, table.entries.size
    assert_fse_entry(table, 0, 0, 6, 0)
    assert_fse_entry(table, 1, 1, 4, 0)
    assert_fse_entry(table, 2, 2, 5, 32)
    assert_fse_entry(table, 22, 1, 4, 16)
    assert_fse_entry(table, 29, 12, 6, 0)
    assert_fse_entry(table, 43, 1, 4, 32)
    assert_fse_entry(table, 44, 1, 4, 48)
    assert_fse_entry(table, 57, 52, 6, 0)
    assert_fse_entry(table, 63, 46, 6, 0)
  end

  it "builds the offset table matching RFC Appendix A" do
    table = Zstd::FSE::DecodeTable.predefined_offset
    assert_equal 5, table.accuracy_log
    assert_equal 28, table.max_symbol
    assert_equal 32, table.entries.size
    assert_fse_entry(table, 0, 0, 5, 0)
    assert_fse_entry(table, 1, 6, 4, 0)
    assert_fse_entry(table, 5, 3, 5, 0)
    assert_fse_entry(table, 6, 7, 4, 0)
    assert_fse_entry(table, 15, 7, 4, 16)
    assert_fse_entry(table, 20, 8, 4, 16)
    assert_fse_entry(table, 24, 6, 4, 16)
    assert_fse_entry(table, 31, 24, 5, 0)
  end
end

describe "Zstd::FSE table description" do
  it "parses a real distribution header and reports exact consumed bytes" do
    data = Bytes[0x90_u8, 0xEC_u8, 0x19_u8, 0xD6_u8]
    table, consumed = Zstd::FSE.read_table_description(data, 255, 6)
    assert_equal 4, consumed
    assert_equal 5, table.accuracy_log
    assert_equal 8, table.max_symbol
    assert_equal 32, table.entries.size
    extended = Bytes[0x90_u8, 0xEC_u8, 0x19_u8, 0xD6_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8]
    table2, consumed2 = Zstd::FSE.read_table_description(extended, 255, 6)
    assert_equal 4, consumed2
    assert_same_entries(table, table2)
  end

  it "parses zero runs and variable width counts" do
    data = Bytes[0x60_u8, 0x62_u8, 0x24_u8, 0x6A_u8, 0x12_u8, 0x3C_u8]
    table, consumed = Zstd::FSE.read_table_description(data, 255, 6)
    expected = Zstd::FSE::DecodeTable.from_normalized(
      [5, 0, 0, 0, 0, 1, 0, 0, 12, 1, 0, 13], 5)
    assert_equal 6, consumed
    assert_equal 5, table.accuracy_log
    assert_equal 11, table.max_symbol
    assert_same_entries(table, expected)
    extended = Bytes[0x60_u8, 0x62_u8, 0x24_u8, 0x6A_u8, 0x12_u8, 0x3C_u8, 0xAA_u8]
    table2, consumed2 = Zstd::FSE.read_table_description(extended, 255, 6)
    assert_equal 6, consumed2
    assert_same_entries(table, table2)
  end

  it "parses negative probability entries" do
    data = Bytes[0x00_u8, 0x82_u8, 0x2B_u8, 0x46_u8, 0x3E_u8]
    table, consumed = Zstd::FSE.read_table_description(data, 255, 6)
    expected = Zstd::FSE::DecodeTable.from_normalized(
      [-1, 0, 0, 0, 10, 0, 0, 0, 0, 1, 20], 5)
    assert_equal 5, consumed
    assert_equal 5, table.accuracy_log
    assert_equal 10, table.max_symbol
    assert_same_entries(table, expected)
  end

  it "rejects truncated or out of range descriptions" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE.read_table_description(Bytes.empty, 255, 6)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE.read_table_description(Bytes[0x90_u8, 0xEC_u8, 0x19_u8], 255, 6)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE.read_table_description(Bytes[0x60_u8, 0x62_u8, 0x24_u8, 0x6A_u8], 255, 6)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE.read_table_description(
        Bytes[0x90_u8, 0xEC_u8, 0x19_u8, 0xD6_u8], 4, 6)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE.read_table_description(
        Bytes[0x90_u8, 0xEC_u8, 0x19_u8, 0xD6_u8], 255, 4)
    end
  end
end

describe "Zstd::FSE encoder-side normalization" do
  it "builds normalized counts that sum to the accuracy log size" do
    freqs = [
      [100, 1, 1, 1],
      [900, 50, 25, 25],
      [1, 1, 1, 1],
      [5, 0, 0, 0, 0, 1, 0, 0, 12, 1, 0, 13],
      [1, 0, 0, 0, 10, 0, 0, 0, 0, 1, 20],
    ]
    freqs.each do |freq|
      [5, 6, 9].each do |log|
        normalized = Zstd::FSE.build_normalized(freq, log, 9)
        next unless normalized
        total = normalized.sum { |count| count == -1 ? 1 : count }
        assert_equal 1 << log, total, "freq=#{freq.inspect} log=#{log}"
        table = Zstd::FSE::DecodeTable.from_normalized(normalized, log)
        assert_equal log, table.accuracy_log, "freq=#{freq.inspect} log=#{log}"
      end
    end
  end

  it "roundtrips randomized distributions through table descriptions" do
    rng = Random.new(42_u64)
    120.times do |trial|
      size = rng.rand(2..40)
      freq = Array(Int32).new(size) { rng.rand(1000) }
      freq[rng.rand(size)] = 0 if rng.rand(2) == 0
      repeats = rng.rand(200) + 5
      log = 5 + rng.rand(5)
      max_log = log < 9 ? 9 : 9
      normalized = Zstd::FSE.build_normalized(freq, log, max_log)
      next unless normalized
      description = Zstd::FSE.write_table_description(normalized, log)
      table, consumed = Zstd::FSE.read_table_description(description, 255, max_log)
      expected = Zstd::FSE::DecodeTable.from_normalized(normalized, log)
      assert_equal description.size, consumed, "trial=#{trial} consumed"
      assert_same_entries(table, expected)
      _ = repeats
    end
  end

  it "assigns minus one counts to low probability symbols" do
    normalized = Zstd::FSE.build_normalized([1000, 1, 1, 1, 1], 5, 9)
    refute normalized.nil?, "skewed build succeeds"
    counts = normalized || [] of Int32
    assert_equal 32, counts.sum { |count| count == -1 ? 1 : count }, "sum with minus one slots"
    assert(counts[1] == -1 || counts[1] >= 1, "rare symbol keeps a slot")
    assert counts[0] > 20, "dominant symbol gets most states: #{counts.inspect}"
  end

  it "rejects invalid normalization inputs" do
    assert_nil Zstd::FSE.build_normalized([] of Int32, 6, 9)
    assert_nil Zstd::FSE.build_normalized([0, 0, 0], 6, 9)
    assert_nil Zstd::FSE.build_normalized([10, 0, 0], 6, 9)
    assert_nil Zstd::FSE.build_normalized([1, -1, 2], 6, 9)
    assert_nil Zstd::FSE.build_normalized([3, 3], 4, 9)
    assert_nil Zstd::FSE.build_normalized([3, 3], 10, 9)
    assert_nil Zstd::FSE.build_normalized([3, 3], 6, 5)
    many = Array(Int32).new(33, 1)
    assert_nil Zstd::FSE.build_normalized(many, 5, 9)
  end

  it "rejects invalid table descriptions on write" do
    assert_raises(ArgumentError) do
      Zstd::FSE.write_table_description([1, 1], 4)
    end
    assert_raises(ArgumentError) do
      Zstd::FSE.write_table_description([1, 1], 6)
    end
    assert_raises(ArgumentError) do
      Zstd::FSE.write_table_description([-2, 66], 6)
    end
    assert_raises(ArgumentError) do
      Zstd::FSE.write_table_description([] of Int32, 6)
    end
  end

  it "supports the maximum accuracy logs for ll ml and of limits" do
    rng = Random.new(99_u64)
    ll_freq = Array(Int32).new(36) { rng.rand(500) + 1 }
    ll_norm = Zstd::FSE.build_normalized(ll_freq, 9, 9)
    refute ll_norm.nil?, "ll max log builds"
    desc = Zstd::FSE.write_table_description(ll_norm || [] of Int32, 9)
    table, consumed = Zstd::FSE.read_table_description(desc, 35, 9)
    assert_equal 9, table.accuracy_log, "ll max log"
    assert_equal desc.size, consumed, "ll max log consumed"

    ml_freq = Array(Int32).new(53) { rng.rand(500) + 1 }
    ml_norm = Zstd::FSE.build_normalized(ml_freq, 9, 9)
    refute ml_norm.nil?, "ml max log builds"
    desc2 = Zstd::FSE.write_table_description(ml_norm || [] of Int32, 9)
    table2, consumed2 = Zstd::FSE.read_table_description(desc2, 52, 9)
    assert_equal 9, table2.accuracy_log, "ml max log"
    assert_equal desc2.size, consumed2, "ml max log consumed"

    of_freq = Array(Int32).new(32) { rng.rand(500) + 1 }
    of_norm = Zstd::FSE.build_normalized(of_freq, 8, 8)
    refute of_norm.nil?, "of max log builds"
    desc3 = Zstd::FSE.write_table_description(of_norm || [] of Int32, 8)
    table3, consumed3 = Zstd::FSE.read_table_description(desc3, 31, 8)
    assert_equal 8, table3.accuracy_log, "of max log"
    assert_equal desc3.size, consumed3, "of max log consumed"
    assert_nil Zstd::FSE.build_normalized(of_freq, 9, 8)
  end
end

describe "Zstd::FSE encode planning" do
  it "plans RLE encoding for single-symbol streams" do
    codes = Array(Int32).new(500, 7)
    plan = Zstd::FSE.plan_encoding(codes, 35, 9,
      Zstd::FSE::DecodeTable.predefined_literals_length, nil)
    assert_equal Zstd::FSE::MODE_RLE, plan.mode, "single symbol uses RLE"
    assert_equal 7, plan.rle_symbol, "RLE symbol"
  end

  it "plans custom FSE encoding for skewed streams" do
    rng = Random.new(7_u64)
    codes = Array(Int32).new(4000) { (rng.rand(4) * rng.rand(4)) }
    plan = Zstd::FSE.plan_encoding(codes, 35, 9,
      Zstd::FSE::DecodeTable.predefined_literals_length, nil)
    assert_equal Zstd::FSE::MODE_FSE, plan.mode, "skewed stream uses custom table"
    refute plan.description.nil?, "custom plan carries a description"
    description = plan.description || Bytes.empty
    parsed, consumed = Zstd::FSE.read_table_description(description, 35, 9)
    assert_equal description.size, consumed, "description fully consumed"
    assert_same_entries(parsed, plan.table)
  end

  it "plans repeat encoding when the previous table encodes cheapest" do
    rng = Random.new(11_u64)
    codes = Array(Int32).new(4000) { (rng.rand(4) * rng.rand(4)) }
    first = Zstd::FSE.plan_encoding(codes, 35, 9,
      Zstd::FSE::DecodeTable.predefined_literals_length, nil)
    second = Zstd::FSE.plan_encoding(codes, 35, 9,
      Zstd::FSE::DecodeTable.predefined_literals_length, first.table)
    assert_equal Zstd::FSE::MODE_REPEAT, second.mode, "identical stream repeats table"
  end

  it "falls back to predefined encoding for uniform streams" do
    rng = Random.new(21_u64)
    codes = Array(Int32).new(2000) { rng.rand(53) }
    plan = Zstd::FSE.plan_encoding(codes, 52, 9,
      Zstd::FSE::DecodeTable.predefined_match_length, nil)
    assert_equal Zstd::FSE::MODE_PREDEFINED, plan.mode, "uniform stream uses predefined"
  end

  it "selects predefined at and around the large-stream threshold" do
    predefined = Zstd::FSE::DecodeTable.predefined_literals_length
    counts = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
              2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
              -1, -1, -1, -1]
    cycle = [] of Int32
    counts.each_with_index do |count, symbol|
      (count == -1 ? 1 : count).times { cycle << symbol }
    end
    threshold = Zstd::FSE::LARGE_STREAM_THRESHOLD
    [threshold - 1, threshold, 5000].each do |size|
      codes = Array(Int32).new(size) { |i| cycle[i % cycle.size] }
      codes_slice = Slice.new(codes.to_unsafe, codes.size)
      updates = Slice(UInt32).new(size + 1, 0xCAFEBABE_u32)
      plan = Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates)
      assert_equal Zstd::FSE::MODE_PREDEFINED, plan.mode, "size=#{size}"
      assert_nil plan.description, "size=#{size} predefined has no description"
      codec = Zstd::FSE::EncodeCodec.for(predefined)
      expected_state, expected_bits = codec.encode_into(codes_slice, Slice(UInt32).new(size))
      assert_equal expected_state, plan.initial_state, "size=#{size} initial state"
      assert_equal predefined.accuracy_log + expected_bits, plan.cost_bits, "size=#{size} cost"
      assert_equal size - 1, plan.packed_updates.size, "size=#{size} update count"
      assert_equal updates[0, size - 1], plan.packed_updates, "size=#{size} updates"
      assert_equal 0xCAFEBABE_u32, updates[size], "size=#{size} backing untouched"
    end
  end

  it "keeps predefined validity checks on large streams with custom fallback" do
    predefined = Zstd::FSE::DecodeTable.predefined_offset
    threshold = Zstd::FSE::LARGE_STREAM_THRESHOLD
    codes = Array(Int32).new(threshold) { |i| 29 + (i % 3) }
    plan = Zstd::FSE.plan_encoding(codes, 31, 8, predefined, nil)
    assert_equal Zstd::FSE::MODE_FSE, plan.mode,
      "predefined offset table cannot encode codes above 28"
    refute plan.description.nil?, "custom fallback carries a description"
  end

  it "plans fused encoder candidates with predefined and custom tables" do
    predefined = Zstd::FSE::DecodeTable.predefined_literals_length
    counts = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
              2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
              -1, -1, -1, -1]
    cycle = [] of Int32
    counts.each_with_index do |count, symbol|
      (count == -1 ? 1 : count).times { cycle << symbol }
    end
    size = 5000
    frequencies = Array(Int32).new(36, 0)
    size.times { |i| frequencies[cycle[i % cycle.size]] += 1 }
    frequencies_slice = Slice.new(frequencies.to_unsafe, frequencies.size)
    [Zstd::FSE.plan_for_encoder(size, 35, 9, nil, frequencies_slice),
     Zstd::FSE.plan_for_encoder(size, 35, 9, nil, frequencies_slice, predefined),
     Zstd::FSE.plan_for_encoder(size, 35, 9, predefined, nil, frequencies_slice)].each do |plan|
      refute_nil plan, "fused plan exists"
      chosen = plan.as(Zstd::FSE::EncodePlan)
      assert_equal Zstd::FSE::MODE_PREDEFINED, chosen.mode, "predefined wins for matching frequencies"
      assert chosen.table.same_as?(predefined), "chosen table is predefined"
      assert_nil chosen.description, "predefined carries no description"
    end
    repeat_plan = Zstd::FSE.plan_for_encoder(size, 35, 9, predefined, frequencies_slice, predefined)
    refute_nil repeat_plan, "repeat fused plan exists"
    assert_equal Zstd::FSE::MODE_REPEAT, repeat_plan.as(Zstd::FSE::EncodePlan).mode,
      "ties prefer repeat over predefined"

    of_frequencies = Array(Int32).new(32, 0)
    of_frequencies[29] = 100
    of_frequencies[30] = 50
    of_slice = Slice.new(of_frequencies.to_unsafe, of_frequencies.size)
    of_plan = Zstd::FSE.plan_for_encoder(150, 31, 8, nil, of_slice,
      Zstd::FSE::DecodeTable.predefined_offset)
    refute_nil of_plan, "custom fused plan exists"
    assert_equal Zstd::FSE::MODE_FSE, of_plan.as(Zstd::FSE::EncodePlan).mode,
      "invalid predefined offset table falls back to custom"
  end

  it "rejects empty and out of range planning inputs" do
    assert_raises(ArgumentError) do
      Zstd::FSE.plan_encoding([] of Int32, 35, 9,
        Zstd::FSE::DecodeTable.predefined_literals_length, nil)
    end
    assert_raises(ArgumentError) do
      Zstd::FSE::EncodeCodec.new(
        Zstd::FSE::DecodeTable.predefined_literals_length).encode([99])
    end
  end

  it "encodes and decodes symbol streams through generated tables" do
    rng = Random.new(1234_u64)
    codes = Array(Int32).new(2000) { (rng.rand(6) * rng.rand(6)) % 9 }
    freq = Array(Int32).new(36, 0)
    codes.each { |code| freq[code] += 1 }
    normalized = Zstd::FSE.build_normalized(freq, 9, 9)
    refute normalized.nil?, "stream table builds"
    table = Zstd::FSE::DecodeTable.from_normalized(normalized || [] of Int32, 9)
    codec = Zstd::FSE::EncodeCodec.new(table)
    initial, updates = codec.encode(codes)
    state = initial
    decoded = [] of Int32
    codes.each_with_index do |_, index|
      entry = table[state]
      decoded << entry.symbol
      break if index == codes.size - 1
      value, bits = updates[index]
      read_value = bits > 0 ? value : 0
      state = entry.baseline + read_value
    end
    assert_equal codes, decoded, "backward encode inverts forward decode"
  end
end

describe "Zstd::FSE buffer capacity validation" do
  it "accepts exact table-sized buffers for from_normalized_into" do
    counts = [
      4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
      -1, -1, -1, -1,
    ] of Int32
    expected = Zstd::FSE::DecodeTable.predefined_literals_length
    entries_buf = entry_buffer(64)
    symbol_buf = Slice(Int32).new(64)
    next_buf = Slice(Int32).new(36)
    table = Zstd::FSE::DecodeTable.from_normalized_into(
      counts.to_unsafe, counts.size, 6, entries_buf, symbol_buf, next_buf)
    assert_equal 6, table.accuracy_log
    assert_equal 64, table.entries.size
    assert_same_entries(table, expected)
  end

  it "rejects short buffers for from_normalized_into without clobbering backing stores" do
    counts = [
      4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
      -1, -1, -1, -1,
    ] of Int32
    entries_backing = entry_buffer(70, 7, 3, 99)
    symbol_backing = Slice(Int32).new(70, 0x12345678)
    next_backing = Slice(Int32).new(40, 0x0ABCDEF)
    # charnum is 36 but the table size is 64: a charnum-sized symbol
    # view must not be accepted.
    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        entries_backing[0, 64], symbol_backing[0, 36], next_backing[0, 36])
    end
    assert_entries_from(entries_backing, 0, 7, 3, 99)
    assert_int_values_from(symbol_backing, 0, 0x12345678)
    assert_int_values_from(next_backing, 0, 0x0ABCDEF)

    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        entries_backing[0, 63], symbol_backing[0, 64], next_backing[0, 36])
    end
    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        entries_backing[0, 64], symbol_backing[0, 63], next_backing[0, 36])
    end
    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        entries_backing[0, 64], symbol_backing[0, 64], next_backing[0, 35])
    end
    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        Slice(Zstd::FSE::Entry).new(0) { Zstd::FSE::Entry.new(0, 0, 0) }, symbol_backing[0, 64], next_backing[0, 36])
    end
    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        entries_backing[0, 64], Slice(Int32).empty, next_backing[0, 36])
    end
    assert_raises(ArgumentError) do
      Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
        entries_backing[0, 64], symbol_backing[0, 64], Slice(Int32).empty)
    end
    assert_entries_from(entries_backing, 0, 7, 3, 99)
    assert_int_values_from(symbol_backing, 0, 0x12345678)
    assert_int_values_from(next_backing, 0, 0x0ABCDEF)
  end

  it "accepts oversized buffers for from_normalized_into without writing past the table" do
    counts = [
      4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
      -1, -1, -1, -1,
    ] of Int32
    expected = Zstd::FSE::DecodeTable.predefined_literals_length
    entries_backing = entry_buffer(72, 7, 3, 99)
    symbol_backing = Slice(Int32).new(72, 0x12345678)
    next_backing = Slice(Int32).new(44, 0x0ABCDEF)
    table = Zstd::FSE::DecodeTable.from_normalized_into(counts.to_unsafe, counts.size, 6,
      entries_backing, symbol_backing, next_backing)
    assert_same_entries(table, expected)
    assert_entries_from(entries_backing, 64, 7, 3, 99)
    assert_int_values_from(symbol_backing, 64, 0x12345678)
    assert_int_values_from(next_backing, 36, 0x0ABCDEF)
  end

  it "validates buffers on read_table_description_into" do
    counts = [
      4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
      2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
      -1, -1, -1, -1,
    ] of Int32
    description = Zstd::FSE.write_table_description(counts, 6)
    expected = Zstd::FSE::DecodeTable.predefined_literals_length
    entries_buf = entry_buffer(64)
    symbol_buf = Slice(Int32).new(64)
    next_buf = Slice(Int32).new(36)
    table, consumed = Zstd::FSE.read_table_description_into(description, 35, 6,
      entries_buf, symbol_buf, next_buf)
    assert_equal description.size, consumed
    assert_same_entries(table, expected)

    symbol_backing = Slice(Int32).new(70, 0x12345678)
    assert_raises(ArgumentError) do
      Zstd::FSE.read_table_description_into(description, 35, 6,
        entry_buffer(64), symbol_backing[0, 36], Slice(Int32).new(36))
    end
    assert_raises(ArgumentError) do
      Zstd::FSE.read_table_description_into(description, 35, 6,
        Slice(Zstd::FSE::Entry).new(0) { Zstd::FSE::Entry.new(0, 0, 0) }, symbol_backing[0, 64], Slice(Int32).new(36))
    end
    assert_raises(ArgumentError) do
      Zstd::FSE.read_table_description_into(description, 35, 6,
        entry_buffer(64), Slice(Int32).empty, Slice(Int32).new(36))
    end
    assert_raises(ArgumentError) do
      Zstd::FSE.read_table_description_into(description, 35, 6,
        entry_buffer(64), symbol_backing[0, 64], Slice(Int32).empty)
    end
    assert_int_values_from(symbol_backing, 0, 0x12345678)
  end

  it "rejects short updates and preserves backing stores on direct encode_into" do
    codec = Zstd::FSE::EncodeCodec.new(Zstd::FSE::DecodeTable.predefined_literals_length)
    assert codec.direct?, "predefined LL table uses direct rows"
    codes = [1, 2, 3, 1, 0] of Int32
    codes_slice = Slice.new(codes.to_unsafe, codes.size)
    updates_backing = Slice(UInt32).new(8, 0xDEADBEEF_u32)
    assert_raises(ArgumentError) { codec.encode_into(codes_slice, updates_backing[0, 0]) }
    assert_u32_values_from(updates_backing, 0, 0xDEADBEEF_u32)
    assert_raises(ArgumentError) { codec.encode_into(codes_slice, updates_backing[0, 3]) }
    assert_u32_values_from(updates_backing, 0, 0xDEADBEEF_u32)

    state, bits = codec.encode_into(codes_slice, updates_backing[0, 4])
    assert bits >= 0
    assert_u32_values_from(updates_backing, 4, 0xDEADBEEF_u32)
    updates_backing.fill(0xCAFEBABE_u32)
    state2, bits2 = codec.encode_into(codes_slice, updates_backing)
    assert_equal state, state2
    assert_equal bits, bits2
    assert_u32_values_from(updates_backing, 4, 0xCAFEBABE_u32)
  end

  it "validates updates on fallback encode_into without clobbering backing stores" do
    table = Zstd::FSE::DecodeTable.from_normalized([1024, 1024], 11)
    codec = Zstd::FSE::EncodeCodec.new(table)
    refute codec.direct?, "accuracy log 11 uses predecessor search"
    codes = [0, 1, 0, 1] of Int32
    codes_slice = Slice.new(codes.to_unsafe, codes.size)
    updates_backing = Slice(UInt32).new(6, 0xFFFFFFFF_u32)
    assert_raises(ArgumentError) { codec.encode_into(codes_slice, updates_backing[0, 0]) }
    assert_u32_values_from(updates_backing, 0, 0xFFFFFFFF_u32)
    assert_raises(ArgumentError) { codec.encode_into(codes_slice, updates_backing[0, 2]) }
    assert_u32_values_from(updates_backing, 0, 0xFFFFFFFF_u32)

    state, bits = codec.encode_into(codes_slice, updates_backing[0, 3])
    assert bits >= 0
    assert_u32_values_from(updates_backing, 3, 0xFFFFFFFF_u32)
    updates_backing.fill(0x7F7F7F7F_u32)
    state2, bits2 = codec.encode_into(codes_slice, updates_backing)
    assert_equal state, state2
    assert_equal bits, bits2
    assert_u32_values_from(updates_backing, 3, 0x7F7F7F7F_u32)
  end

  it "accepts minimum zero-length updates for a one-symbol stream" do
    predefined = Zstd::FSE::DecodeTable.predefined_literals_length
    codes = Slice[5]
    updates = Slice(UInt32).empty
    codec = Zstd::FSE::EncodeCodec.new(predefined)
    state, bits = codec.encode_into(codes, updates)
    assert bits >= 0
    plan = Zstd::FSE.plan_encoding(codes, 35, 9, predefined, nil, updates)
    assert_equal state, plan.initial_state
    assert_equal 0, plan.packed_updates.size
  end

  it "validates updates on ordinary plan_encoding before candidate fallbacks" do
    predefined = Zstd::FSE::DecodeTable.predefined_literals_length
    codes = [0, 1, 0, 1] of Int32
    codes_slice = Slice.new(codes.to_unsafe, codes.size)
    updates_backing = Slice(UInt32).new(6, 0x5A5A5A5A_u32)
    assert_raises(ArgumentError) do
      Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing[0, 0])
    end
    assert_u32_values_from(updates_backing, 0, 0x5A5A5A5A_u32)
    assert_raises(ArgumentError) do
      Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing[0, 2])
    end
    assert_u32_values_from(updates_backing, 0, 0x5A5A5A5A_u32)

    plan = Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing[0, 3])
    assert_equal 3, plan.packed_updates.size
    assert_u32_values_from(updates_backing, 3, 0x5A5A5A5A_u32)
    updates_backing.fill(0x6B6B6B6B_u32)
    plan2 = Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing)
    assert_equal 3, plan2.packed_updates.size
    assert_equal plan.initial_state, plan2.initial_state
    assert_u32_values_from(updates_backing, 3, 0x6B6B6B6B_u32)
  end

  it "validates updates on large all-equal RLE planning without writes" do
    predefined = Zstd::FSE::DecodeTable.predefined_literals_length
    threshold = Zstd::FSE::LARGE_STREAM_THRESHOLD
    codes = Array(Int32).new(threshold, 7)
    codes_slice = Slice.new(codes.to_unsafe, codes.size)
    need = codes.size - 1
    updates_backing = Slice(UInt32).new(threshold + 2, 0xA5A5A5A5_u32)
    assert_raises(ArgumentError) do
      Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing[0, 0])
    end
    assert_u32_values_from(updates_backing, 0, 0xA5A5A5A5_u32)
    assert_raises(ArgumentError) do
      Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing[0, need - 1])
    end
    assert_u32_values_from(updates_backing, 0, 0xA5A5A5A5_u32)

    plan = Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing[0, need])
    assert_equal Zstd::FSE::MODE_RLE, plan.mode
    assert_equal 7, plan.rle_symbol
    assert_equal need, plan.packed_updates.size
    assert_equal 0_u32, plan.packed_updates[0]
    assert_equal 0_u32, plan.packed_updates[need - 1]
    assert_equal 0xA5A5A5A5_u32, updates_backing[need]
    updates_backing.fill(0xA5A5A5A5_u32)
    plan2 = Zstd::FSE.plan_encoding(codes_slice, 35, 9, predefined, nil, updates_backing)
    assert_equal need, plan2.packed_updates.size
    assert_equal 0xA5A5A5A5_u32, updates_backing[need]
  end
end
