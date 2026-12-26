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
