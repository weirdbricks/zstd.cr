require "./spec_helper"

describe "Zstd::BitReader" do
  it "reads known bits from e8 8a 16" do
    reader = Zstd::BitReader.new(Bytes[0xE8_u8, 0x8A_u8, 0x16_u8])
    assert_equal 20, reader.bits_remaining
    refute reader.overread?
    refute reader.exhausted?
    assert_equal 3_u32, reader.read_bits(3)
    assert_equal 8_u32, reader.read_bits(5)
    assert_equal 10_u32, reader.read_bits(4)
    assert_equal 0xE8_u32, reader.read_bits(8)
    assert_equal 0, reader.bits_remaining
    refute reader.overread?
    assert reader.exhausted?
    assert_equal 0_u32, reader.read_bits(0)
    assert reader.exhausted?
  end

  it "peeks without consuming or setting overread" do
    reader = Zstd::BitReader.new(Bytes[0xE8_u8, 0x8A_u8, 0x16_u8])
    assert_equal 3_u32, reader.peek_bits(3)
    assert_equal 20, reader.bits_remaining
    assert_equal 0x68AE80_u32, reader.peek_bits(24)
    assert_equal 20, reader.bits_remaining
    refute reader.overread?
    assert_equal 3_u32, reader.read_bits(3)
  end

  it "pads missing low bits with zeros when overreading" do
    reader = Zstd::BitReader.new(Bytes[0x05_u8])
    assert_equal 2, reader.bits_remaining
    assert_equal 4_u32, reader.peek_bits(4)
    assert_equal 2, reader.bits_remaining
    refute reader.overread?
    assert_equal 4_u32, reader.read_bits(4)
    assert_equal 0, reader.bits_remaining
    assert reader.overread?
    assert reader.overflowed?
    refute reader.exhausted?
  end

  it "consumes the exact remaining bits without overread" do
    reader = Zstd::BitReader.new(Bytes[0x05_u8])
    assert_equal 1_u32, reader.read_bits(2)
    assert_equal 0, reader.bits_remaining
    refute reader.overread?
    assert reader.exhausted?
  end

  it "skips bits and detects skipped overread" do
    reader = Zstd::BitReader.new(Bytes[0xE8_u8, 0x8A_u8, 0x16_u8])
    reader.skip_bits(3)
    assert_equal 17, reader.bits_remaining
    assert_equal 8_u32, reader.read_bits(5)
    exact = Zstd::BitReader.new(Bytes[0x05_u8])
    exact.skip_bits(2)
    assert_equal 0, exact.bits_remaining
    refute exact.overread?
    assert exact.exhausted?
    over = Zstd::BitReader.new(Bytes[0x05_u8])
    over.skip_bits(3)
    assert_equal 0, over.bits_remaining
    assert over.overread?
    refute over.exhausted?
  end

  it "accepts a marker-only byte" do
    reader = Zstd::BitReader.new(Bytes[0x01_u8])
    assert_equal 0, reader.bits_remaining
    assert reader.exhausted?
    refute reader.overread?
  end

  it "rejects empty and marker-less streams" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::BitReader.new(Bytes.empty)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::BitReader.new(Bytes[0x00_u8])
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::BitReader.new(Bytes[0x01_u8, 0x00_u8])
    end
  end
end

describe "Zstd::BitWriter" do
  it "finishes an empty writer with the marker byte" do
    writer = Zstd::BitWriter.new
    assert_equal Bytes[0x01_u8], writer.finish
  end

  it "round-trips a single value of various widths" do
    [1, 2, 3, 5, 8, 13, 16, 24, 31, 32].each do |count|
      value = count == 32 ? 0xDEADBEEF_u64 : (0x9E3779B1_u64 & ((1_u64 << count) - 1_u64))
      writer = Zstd::BitWriter.new
      writer.write_bits(value, count)
      data = writer.finish
      refute_equal 0_u8, data[data.size - 1]
      reader = Zstd::BitReader.new(data)
      assert_equal count, reader.bits_remaining, "count=#{count}"
      assert_equal value.to_u32, reader.read_bits(count), "count=#{count}"
      assert reader.exhausted?, "count=#{count}"
    end
  end

  it "reads values in reverse write order" do
    writer = Zstd::BitWriter.new
    writer.write_bits(0x1F_u64, 5)
    writer.write_bits(0x5_u64, 3)
    data = writer.finish
    assert_equal Bytes[0xBF_u8, 0x01_u8], data
    reader = Zstd::BitReader.new(data)
    assert_equal 5_u32, reader.read_bits(3)
    assert_equal 0x1F_u32, reader.read_bits(5)
    assert reader.exhausted?
  end

  it "handles unaligned values across byte boundaries" do
    writer = Zstd::BitWriter.new
    writer.write_bits(0xABC_u64, 12)
    data = writer.finish
    assert_equal Bytes[0xBC_u8, 0x1A_u8], data
    reader = Zstd::BitReader.new(data)
    assert_equal 0xABC_u32, reader.read_bits(12)
    assert reader.exhausted?
  end

  it "supports individual bits and integer overloads" do
    writer = Zstd::BitWriter.new
    writer.write_bit(true)
    writer.write_bits(-1_i32, 4)
    writer.write_bit(false)
    writer.write_bits(0xA_u32, 4)
    data = writer.finish
    reader = Zstd::BitReader.new(data)
    assert_equal 0xA_u32, reader.read_bits(4)
    assert_equal 0_u32, reader.read_bits(1)
    assert_equal 0xF_u32, reader.read_bits(4)
    assert_equal 1_u32, reader.read_bits(1)
    assert reader.exhausted?
  end

  it "ignores zero-bit writes" do
    writer = Zstd::BitWriter.new
    writer.write_bits(0xFF_u64, 0)
    assert_equal Bytes[0x01_u8], writer.finish
  end

  it "is final once finished" do
    writer = Zstd::BitWriter.new
    writer.write_bits(0x7_u64, 3)
    first = writer.finish
    second = writer.finish
    assert_equal first, second
    assert_raises(Zstd::Error) do
      writer.write_bits(0x1_u64, 1)
    end
    assert_raises(Zstd::Error) do
      writer.finish_slice
    end
  end

  it "keeps finish_slice idempotent and final" do
    writer = Zstd::BitWriter.new
    writer.write_bits(0x2A_u64, 7)
    first = writer.finish_slice
    expected = first.dup
    assert_equal 1, first.size
    4.times do
      again = writer.finish_slice
      assert_equal expected, again
      assert_equal first.to_unsafe, again.to_unsafe
      assert_equal first.size, again.size
    end
    assert_raises(Zstd::Error) { writer.write_bits(0x1_u64, 1) }
    assert_raises(Zstd::Error) { writer.write_bits(0x1_u32, 1) }
    assert_raises(Zstd::Error) { writer.write_bit(true) }
    assert_raises(Zstd::Error) { writer.finish }
    assert_equal expected, first
    assert_equal expected, writer.finish_slice
  end

  it "resets finalization state after finish_slice" do
    writer = Zstd::BitWriter.new
    writer.write_bits(0x2A_u64, 7)
    first = writer.finish_slice
    assert_equal Bytes[0xAA_u8], first
    writer.reset
    writer.write_bits(0x15_u64, 5)
    second = writer.finish_slice
    assert_equal Bytes[0x35_u8], second
    assert_raises(Zstd::Error) { writer.write_bits(0x1_u64, 1) }
  end
end
