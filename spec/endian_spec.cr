require "./spec_helper"

describe "Zstd little-endian word helpers" do
  it "loads arbitrary byte arrays in little-endian order" do
    ascending = Bytes[1_u8, 2_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8, 8_u8]
    assert_equal 0x0807060504030201_u64, Zstd.load_u64_le(ascending.to_unsafe)
    assert_equal 0x0807060504030201_u64, Zstd.load_u64_le_bytes(ascending.to_unsafe)
    assert_equal 0x0807060504030201_u64, Zstd.read_u64_le(ascending, 0)

    descending = Bytes[8_u8, 7_u8, 6_u8, 5_u8, 4_u8, 3_u8, 2_u8, 1_u8]
    assert_equal 0x0102030405060708_u64, Zstd.load_u64_le(descending.to_unsafe)
    assert_equal 0x0102030405060708_u64, Zstd.load_u64_le_bytes(descending.to_unsafe)
    assert_equal 0x0102030405060708_u64, Zstd.read_u64_le(descending, 0)

    seed = 0x1234_5678_9ABC_DEF0_u64
    100.times do
      bytes = Bytes.new(8)
      8.times do |j|
        seed = seed &* 6364136223846793005_u64 &+ 1442695040888963407_u64
        bytes[j] = (seed >> 56).to_u8
      end
      expected = 0_u64
      8.times { |j| expected |= bytes[j].to_u64 << (8 * j) }
      assert_equal expected, Zstd.load_u64_le(bytes.to_unsafe)
      assert_equal expected, Zstd.load_u64_le_bytes(bytes.to_unsafe)

      reversed = Bytes.new(8) { |j| bytes[7 - j] }
      reversed_expected = 0_u64
      8.times { |j| reversed_expected |= reversed[j].to_u64 << (8 * j) }
      assert_equal reversed_expected, Zstd.load_u64_le(reversed.to_unsafe)
      refute_equal expected, reversed_expected
    end
  end

  it "loads from every unaligned offset within a buffer" do
    seed = 0x0F1E_2D3C_4B5A_6978_u64
    buffer = Bytes.new(64)
    buffer.each_index do |i|
      seed = seed &* 6364136223846793005_u64 &+ 1442695040888963407_u64
      buffer[i] = ((seed >> 40) & 0xFF).to_u8
    end
    (0..7).each do |offset|
      expected = 0_u64
      8.times { |j| expected |= buffer[offset + j].to_u64 << (8 * j) }
      assert_equal expected, Zstd.load_u64_le(buffer.to_unsafe + offset), "offset=#{offset}"
      assert_equal expected, Zstd.load_u64_le_bytes(buffer.to_unsafe + offset), "offset=#{offset}"
    end
  end

  it "selects leading bytes with the encoder key masks" do
    word = Zstd.load_u64_le(Bytes[0xAA_u8, 0xBB_u8, 0xCC_u8, 0xDD_u8,
      0xEE_u8, 0xFF_u8, 0x11_u8, 0x22_u8].to_unsafe)
    assert_equal 0x0000_00EE_DDCC_BBAA_u64, word & 0x0000_00FF_FFFF_FFFF_u64
    assert_equal 0x0011_FFEE_DDCC_BBAA_u64, word & 0x00FF_FFFF_FFFF_FFFF_u64
  end
end

describe "Zstd little-endian bit extraction" do
  it "extracts every alignment and width from arbitrary byte arrays" do
    buffer = Bytes.new(64) { |i| ((i * 73 + 19) & 0xFF).to_u8 }
    (0..40).each do |start|
      [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 24, 31, 32].each do |count|
        expected = 0_u32
        count.times do |bit|
          position = start + bit
          if (buffer[position >> 3] & (1_u8 << (position & 7))) != 0
            expected |= 1_u32 << bit
          end
        end
        actual = Zstd.extract_bits32_le(buffer.to_unsafe, start, count)
        assert_equal expected, actual, "start=#{start} count=#{count}"
      end
    end
  end

  it "extracts the same bits from byte-reversed arrays" do
    source = Bytes.new(32) { |i| ((i * 41 + 3) & 0xFF).to_u8 }
    reversed = Bytes.new(32) { |i| source[31 - i] }
    (0..16).each do |start|
      [1, 3, 7, 8, 13, 16, 24, 32].each do |count|
        expected = 0_u32
        count.times do |bit|
          position = start + bit
          if (reversed[position >> 3] & (1_u8 << (position & 7))) != 0
            expected |= 1_u32 << bit
          end
        end
        assert_equal expected,
          Zstd.extract_bits32_le(reversed.to_unsafe, start, count),
          "start=#{start} count=#{count}"
      end
    end
  end

  it "agrees with sequential BitReader reads on arbitrary streams" do
    widths = [1, 2, 3, 5, 7, 8, 13, 16, 24, 31, 32]
    rng = Random.new(0x5EED_u64)
    20.times do
      bytes = Bytes.new(24) { rng.rand(1..255).to_u8 }
      reader = Zstd::BitReader.new(bytes)
      cursor = (bytes.size - 1) * 8 + (bytes[bytes.size - 1].bit_length - 1)
      index = 0
      while reader.bits_remaining > 0
        count = Math.min(reader.bits_remaining, widths[index % widths.size])
        start = cursor - count
        expected = 0_u32
        count.times do |bit|
          position = start + bit
          if (bytes[position >> 3] & (1_u8 << (position & 7))) != 0
            expected |= 1_u32 << bit
          end
        end
        assert_equal expected, reader.read_bits(count), "cursor=#{cursor} count=#{count}"
        cursor = start
        index += 1
      end
      assert_equal cursor, 0
    end
  end
end

describe "Zstd endian-independent encoder match finding" do
  it "roundtrips matches with mismatches in every byte lane" do
    block = Bytes.new(512) { |i| ((i * 29 + 7) & 0xFF).to_u8 }
    [false, true].each do |reverse_words|
      io = IO::Memory.new
      0.upto(15) do |lane|
        piece = block.dup
        piece[lane] = piece[lane] ^ 0xFF_u8
        if reverse_words
          j = 0
          while j + 8 <= piece.size
            4.times do |k|
              tmp = piece[j + k]
              piece[j + k] = piece[j + 7 - k]
              piece[j + 7 - k] = tmp
            end
            j += 8
          end
        end
        io.write(piece)
        io.write(block)
      end
      data = io.to_slice.dup
      compressed = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
      assert compressed.size < data.size // 2,
        "reverse_words=#{reverse_words} size=#{compressed.size}"
      assert_equal data, Zstd.decompress(compressed), "reverse_words=#{reverse_words}"
    end
  end

  it "roundtrips short and long key-mask input sizes" do
    [40_000, 70_000].each do |size|
      pattern = random_bytes(128, 900_u64 + size.to_u64)
      data = Bytes.new(size) { |i| pattern[i % pattern.size] }
      compressed = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
      assert compressed.size < data.size // 10, "size=#{size} compressed=#{compressed.size}"
      assert_equal data, Zstd.decompress(compressed), "size=#{size}"
    end
  end
end

describe "Zstd big-endian bit-store path" do
  it "writes the low word bytes in the same order as the little-endian path" do
    buf = Slice(UInt8).new(8, 0xEE_u8)
    Zstd.store_flushed_word(buf.to_unsafe, 0xDEAD_BEEF_0123_4567_u64, true)
    assert_equal Bytes[0x67_u8, 0x45_u8, 0x23_u8, 0x01_u8], buf[0, 4],
      "little-endian arm"
    Zstd.store_flushed_word(buf.to_unsafe, 0xDEAD_BEEF_0123_4567_u64, false)
    assert_equal Bytes[0x67_u8, 0x45_u8, 0x23_u8, 0x01_u8], buf[0, 4],
      "big-endian arm (byte store) matches little-endian bytes"
    assert_equal 0xEE_u8, buf[4], "store writes exactly four bytes"
  end
end
