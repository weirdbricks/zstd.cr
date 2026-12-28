require "./spec_helper"

module HuffmanSpecHelpers
  def assert_huf_decode(table : Zstd::Huffman::DecodeTable,
                        data : Bytes, expected : Array(Int32)) : Nil
    decoded = table.decode_stream(data, expected.size)
    assert_equal expected.size, decoded.size
    expected.each_with_index do |symbol, i|
      assert_equal symbol.to_u8, decoded[i], "symbol at #{i}"
    end
  end
end

class Minitest::Spec
  include HuffmanSpecHelpers
end

describe "Zstd::Huffman tree building" do
  it "builds the canonical table for weights 4 3 2 0 1 1" do
    table = Zstd::Huffman.build_table([4, 3, 2, 0, 1, 1])
    assert_equal 4, table.max_bits
    assert_equal 16, table.entries.size
    symbols = [4, 5, 2, 2, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0]
    bits = [4, 4, 3, 3, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1]
    16.times do |i|
      assert_equal symbols[i].to_u8, table.entries[i].symbol, "symbol at #{i}"
      assert_equal bits[i], table.entries[i].nb_bits, "nb_bits at #{i}"
    end
  end

  it "completes listed weights when the last weight is implied" do
    full = Zstd::Huffman.build_table([4, 3, 2, 0, 1, 1])
    listed = Zstd::Huffman.build_table([4, 3, 2, 0, 1])
    assert_equal full.max_bits, listed.max_bits
    16.times do |i|
      assert_equal full.entries[i].symbol, listed.entries[i].symbol
      assert_equal full.entries[i].nb_bits, listed.entries[i].nb_bits
    end
  end

  it "builds two-symbol and three-symbol trees" do
    two = Zstd::Huffman.build_table([1, 1])
    assert_equal 1, two.max_bits
    assert_equal 2, two.entries.size
    assert_equal 0_u8, two.entries[0].symbol
    assert_equal 1_u8, two.entries[1].symbol
    assert_equal 1, two.entries[0].nb_bits
    assert_equal 1, two.entries[1].nb_bits
    three = Zstd::Huffman.build_table([2, 2, 2, 1])
    assert_equal 3, three.max_bits
    assert_equal 8, three.entries.size
  end

  it "rejects invalid weights and trees" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.build_table([] of Int32)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.build_table([0, 0, 0])
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.build_table([12, 1])
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.build_table([4, 3, 2, 0, 1, 2])
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.build_table([2, 2])
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.build_table([1])
    end
  end
end

describe "Zstd::Huffman stream decoding" do
  it "decodes the RFC example bitstream bytes" do
    table = Zstd::Huffman.build_table([4, 3, 2, 0, 1, 1])
    assert_huf_decode(table, Bytes[0x10_u8, 0x0D_u8], [0, 1, 5, 4])
    assert_huf_decode(table, Bytes[0x01_u8, 0x0D_u8], [0, 1, 4, 5])
  end

  it "handles expected size zero on a marker-only stream" do
    table = Zstd::Huffman.build_table([4, 3, 2, 0, 1, 1])
    decoded = table.decode_stream(Bytes[0x01_u8], 0)
    assert_equal 0, decoded.size
  end

  it "rejects corrupt, truncated, and trailing-bit streams" do
    table = Zstd::Huffman.build_table([4, 3, 2, 0, 1, 1])
    assert_raises(Zstd::CorruptionError) do
      table.decode_stream(Bytes.empty, 1)
    end
    assert_raises(Zstd::CorruptionError) do
      table.decode_stream(Bytes[0x00_u8], 1)
    end
    assert_raises(Zstd::CorruptionError) do
      table.decode_stream(Bytes[0x10_u8, 0x0D_u8], 5)
    end
    assert_raises(Zstd::CorruptionError) do
      table.decode_stream(Bytes[0x10_u8, 0x0D_u8], 3)
    end
    assert_raises(Zstd::CorruptionError) do
      table.decode_stream(Bytes[0x01_u8, 0x01_u8], 0)
    end
    assert_raises(Zstd::CorruptionError) do
      table.decode_stream(Bytes[0x01_u8], 1)
    end
  end
end

describe "Zstd::Huffman table descriptions" do
  it "parses a direct tree description" do
    data = Bytes[0x84_u8, 0x43_u8, 0x20_u8, 0x10_u8]
    table, consumed = Zstd::Huffman.read_table(data, 0)
    expected = Zstd::Huffman.build_table([4, 3, 2, 0, 1, 1])
    assert_equal 4, consumed
    assert_equal expected.max_bits, table.max_bits
    assert_equal expected.entries.size, table.entries.size
    expected.entries.each_with_index do |entry, i|
      assert_equal entry.symbol, table.entries[i].symbol, "symbol at #{i}"
      assert_equal entry.nb_bits, table.entries[i].nb_bits, "nb_bits at #{i}"
    end
    assert_huf_decode(table, Bytes[0x10_u8, 0x0D_u8], [0, 1, 5, 4])
  end

  it "respects the offset and ignores the missing odd low nibble" do
    direct = Bytes[0xAA_u8, 0xBB_u8, 0x84_u8, 0x43_u8, 0x20_u8, 0x10_u8]
    table, consumed = Zstd::Huffman.read_table(direct, 2)
    assert_equal 4, consumed
    assert_equal 4, table.max_bits
    odd = Bytes[0x80_u8, 0x10_u8]
    odd_table, odd_consumed = Zstd::Huffman.read_table(odd, 0)
    assert_equal 2, odd_consumed
    assert_equal 1, odd_table.max_bits
    assert_equal 2, odd_table.entries.size
  end

  it "parses an FSE-compressed tree description" do
    hex = "3a90ec19d6126af7bfad79090246f616b4735baf3e2f6dc68d5c09e8617c27d89ede811c08e7f8d339ba1e79208f06815fc99142512f818d26530a"
    data = Bytes.new(hex.size // 2) { |i| hex[i * 2, 2].to_u8(16) }
    table, consumed = Zstd::Huffman.read_table(data, 0)
    assert_equal 59, consumed
    assert_equal 9, table.max_bits
    assert_equal 512, table.entries.size
  end

  it "rejects truncated and invalid headers" do
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(Bytes.empty, 0)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(Bytes[0x84_u8, 0x43_u8], 0)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(Bytes[0x80_u8, 0xC0_u8], 0)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(Bytes[0x05_u8, 0x01_u8], 0)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(Bytes[0x00_u8, 0x01_u8], 0)
    end
    assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(Bytes[0x84_u8, 0x43_u8, 0x20_u8, 0x10_u8], 10)
    end
  end
end

describe "Zstd::Huffman zstd frame" do
  it "parses and decodes a compressed literals block from zstd CLI output" do
    skip "zstd CLI not installed" unless zstd_cli
    rng = Random.new(3_u64)
    data = Bytes.empty
    loop do
      buf = Array(UInt8).new(800)
      seen = Set(Int32).new
      ok = true
      while buf.size < 800
        chosen_byte = 0_u8
        chosen_key = -1
        found = false
        200.times do
          r = rng.rand(100)
          b = if r < 50
                0_u8
              elsif r < 75
                1_u8
              elsif r < 87
                2_u8
              else
                rng.rand(3..255).to_u8
              end
          if buf.size >= 2
            key = (buf[buf.size - 2].to_i32 << 16) | (buf[buf.size - 1].to_i32 << 8) | b.to_i32
            next if seen.includes?(key)
            chosen_byte = b
            chosen_key = key
            found = true
            break
          else
            chosen_byte = b
            chosen_key = -1
            found = true
            break
          end
        end
        unless found
          ok = false
          break
        end
        buf << chosen_byte
        seen.add(chosen_key) if chosen_key >= 0
      end
      if ok
        data = Bytes.new(buf.size) { |i| buf[i] }
        break
      end
    end

    frame = zstd_cli_compress(data)
    header = Zstd::FrameHeader.parse(frame)
    pos = header.header_size
    block_header = Zstd.read_u24_le(frame, pos)
    pos += 3
    assert_equal true, (block_header & 1_u32) != 0
    assert_equal 2, ((block_header >> 1) & 3_u32).to_i32
    block_size = (block_header >> 3).to_i32
    block = frame[pos, block_size]
    assert_equal 2, (block[0] & 3_u8).to_i32
    size_format = ((block[0] >> 2) & 3_u8).to_i32
    bits = 0_u32
    5.times do |i|
      bits |= block[i].to_u32 << (8 * i) if i < block.size
    end
    if size_format <= 1
      regen = ((bits >> 4) & 0x3FF_u32).to_i32
      comp = ((bits >> 14) & 0x3FF_u32).to_i32
      hdr_size = 3
    elsif size_format == 2
      regen = ((bits >> 4) & 0x3FFF_u32).to_i32
      comp = ((bits >> 18) & 0x3FFF_u32).to_i32
      hdr_size = 4
    else
      regen = ((bits >> 4) & 0x3FFFF_u32).to_i32
      comp = ((bits >> 22) & 0x3FFFF_u32).to_i32
      hdr_size = 5
    end
    assert_equal data.size, regen
    tree, tree_consumed = Zstd::Huffman.read_table(block, hdr_size)
    if size_format == 0
      decoded = tree.decode_stream(block[hdr_size + tree_consumed, comp - tree_consumed], regen)
      assert_equal data, decoded
    else
      jump = hdr_size + tree_consumed
      total_streams = comp - tree_consumed
      s1 = Zstd.read_u16_le(block, jump).to_i32
      s2 = Zstd.read_u16_le(block, jump + 2).to_i32
      s3 = Zstd.read_u16_le(block, jump + 4).to_i32
      s4 = total_streams - 6 - s1 - s2 - s3
      assert s4 > 0
      each = (regen + 3) // 4
      offset = jump + 6
      output = IO::Memory.new
      [s1, s2, s3, s4].each_with_index do |size, i|
        expected = i == 3 ? regen - each * 3 : each
        decoded = tree.decode_stream(block[offset, size], expected)
        output.write(decoded)
        offset += size
      end
      assert_equal data, output.to_slice
    end
    assert_equal hdr_size + comp + 1, block_size
    assert_equal 0_u8, block[hdr_size + comp]
  end
end

describe "Zstd::Huffman encoding" do
  it "builds a direct tree description and round-trips a stream" do
    data = Bytes.new(225) do |i|
      if i < 129
        i.to_u8
      elsif i < 193
        (i % 7).to_u8
      else
        128_u8
      end
    end
    table = Zstd::Huffman::EncodeTable.build(data) || flunk("expected a Huffman table")
    assert table.max_bits <= 11
    assert_equal 128, table.last_symbol
    tree = table.tree_description
    assert_equal 255_u8, tree[0]
    decode_table, consumed = Zstd::Huffman.read_table(tree)
    assert_equal tree.size, consumed
    stream = table.encode_stream(data)
    assert_equal data, decode_table.decode_stream(stream, data.size)
  end

  it "builds a complete length-limited tree for skewed frequencies" do
    data = Bytes.new(2000, 97_u8)
    data[1] = 98_u8
    data[2] = 99_u8
    data[3] = 100_u8
    data[4] = 100_u8
    table = Zstd::Huffman::EncodeTable.build(data) || flunk("expected a Huffman table")
    assert table.max_bits <= 11
    tree = table.tree_description
    decode_table, _ = Zstd::Huffman.read_table(tree)
    assert_equal data, decode_table.decode_stream(table.encode_stream(data), data.size)
  end

  it "declines empty and single-symbol alphabets" do
    assert_nil Zstd::Huffman::EncodeTable.build(Bytes.empty)
    assert_nil Zstd::Huffman::EncodeTable.build(Bytes.new(32, 65_u8))
    assert_nil Zstd::Huffman::EncodeTable.build(Bytes.new(32, 200_u8))
  end

  it "builds an FSE tree description for symbols above 128" do
    data = Bytes[0_u8, 200_u8, 1_u8, 2_u8]
    table = Zstd::Huffman::EncodeTable.build(data) || flunk("expected a Huffman table")
    assert table.fse_tree?, "expected an FSE-compressed tree description"
    assert_equal 200, table.last_symbol
    tree = table.tree_description
    assert tree[0] < 128_u8, "FSE header byte must be < 128, got #{tree[0]}"
    decode_table, consumed = Zstd::Huffman.read_table(tree)
    assert_equal tree.size, consumed
    assert_equal data, decode_table.decode_stream(table.encode_stream(data), data.size)
  end

  it "round-trips alphabets of every size from 2 to 256 symbols" do
    [2, 3, 4, 5, 8, 16, 17, 64, 100, 128, 129, 130, 200, 255, 256].each do |count|
      rng = Random.new(1000_u64 + count.to_u64)
      start = count >= 200 ? 0 : 256 - count
      data = Bytes.new(count * 40) { (start + rng.rand(count)).to_u8 }
      table = Zstd::Huffman::EncodeTable.build(data) ||
              flunk("expected a Huffman table for alphabet size #{count}")
      assert table.max_bits <= 11, "alphabet #{count}: max_bits #{table.max_bits} over 11"
      assert_equal count, table.lengths.count { |len| len > 0 }, "alphabet #{count} lengths"
      kraft = 0
      table.lengths.each { |len| kraft += (1 << (11 - len)) if len > 0 }
      assert_equal 2048, kraft, "alphabet #{count} Kraft sum"
      tree = table.tree_description
      expected_fse = table.last_symbol > 128
      assert_equal expected_fse, table.fse_tree?, "alphabet #{count} tree form"
      decode_table, consumed = Zstd::Huffman.read_table(tree)
      assert_equal tree.size, consumed, "alphabet #{count} consumed"
      assert_equal data, decode_table.decode_stream(table.encode_stream(data), data.size),
        "alphabet #{count} roundtrip"
    end
  end

  it "round-trips a uniform 256-symbol alphabet through an FSE tree" do
    data = Bytes.new(2560) { |i| (i % 256).to_u8 }
    table = Zstd::Huffman::EncodeTable.build(data) || flunk("expected a Huffman table")
    assert table.fse_tree?, "expected an FSE-compressed tree description"
    assert table.max_bits <= 11
    tree = table.tree_description
    decode_table, consumed = Zstd::Huffman.read_table(tree)
    assert_equal tree.size, consumed
    assert_equal data, decode_table.decode_stream(table.encode_stream(data), data.size)
  end

  it "keeps direct tree descriptions for last symbols at most 128" do
    data = Bytes.new(5000) { |i| (i % 65).to_u8 }
    table = Zstd::Huffman::EncodeTable.build(data) || flunk("expected a Huffman table")
    refute table.fse_tree?, "expected a direct tree description"
    assert_equal 64, table.last_symbol
    tree = table.tree_description
    assert_equal (127 + 64).to_u8, tree[0]
    decode_table, consumed = Zstd::Huffman.read_table(tree)
    assert_equal tree.size, consumed
    assert_equal data, decode_table.decode_stream(table.encode_stream(data), data.size)
  end

  it "limits code lengths to 11 bits for Fibonacci frequencies above 128" do
    fib = [1, 1]
    17.times { fib << fib[-1] + fib[-2] }
    io = IO::Memory.new
    fib.each_with_index { |freq, i| freq.times { io.write_byte((200 + i).to_u8) } }
    data = io.to_slice.dup
    table = Zstd::Huffman::EncodeTable.build(data) || flunk("expected a Huffman table")
    assert table.max_bits <= 11, "max_bits #{table.max_bits} over 11"
    assert((table.max_bits == 11) || (table.max_bits > 8), "expected a deep tree")
    tree = table.tree_description
    decode_table, _ = Zstd::Huffman.read_table(tree)
    assert_equal data, decode_table.decode_stream(table.encode_stream(data), data.size)
  end
end

describe "Zstd::Huffman full-range frame literals" do
  it "compresses frames whose literals use bytes above 128" do
    rng = Random.new(42_u64)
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
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size < data.size
    info = Zstd.frame_info(compressed)
    block_header = Zstd.read_u24_le(compressed, info.header_size)
    assert_equal Zstd::BlockType::COMPRESSED, ((block_header >> 1) & 3_u32).to_u8
    first_literal_byte = compressed[info.header_size + 3]
    assert_equal 2_u8, first_literal_byte & 3_u8, "expected Huffman literals"
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end

  it "keeps uniform random full-range data at raw size" do
    rng = Random.new(43_u64)
    data = Bytes.new(60_000) { rng.rand(256).to_u8 }
    compressed = Zstd.compress(data)
    assert_equal data, Zstd.decompress(compressed)
    assert compressed.size >= data.size - 64, "expected near-raw size-selection output"
    assert_equal data, zstd_cli_decompress(compressed) if zstd_cli
  end
end

describe "Zstd::Huffman dictionary and weight bounds" do
  it "accepts 12-bit trees only when max_bits allows dictionary trees" do
    # Direct tree weights 12,11,10,9,8,7,6,5,4,3,2,1 (last implied 1).
    tree = Bytes[0x8B_u8, 0xCB_u8, 0xA9_u8, 0x87_u8, 0x65_u8, 0x43_u8, 0x21_u8]
    ex = assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(tree, 0)
    end
    assert_includes ex.message.to_s, "invalid Huffman weight"
    table, consumed = Zstd::Huffman.read_table(tree, 0, Zstd::Huffman::MAX_DICTIONARY_BITS)
    assert_equal tree.size, consumed, "12-bit direct tree fully consumed"
    assert_equal 12, table.max_bits, "dictionary table log 12"
    assert_equal 4096, table.entries.size, "4096 decode entries"
    assert_equal 12, Zstd::Huffman.build_table([12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1],
      Zstd::Huffman::MAX_DICTIONARY_BITS).max_bits, "build_table max_bits 12"
  end

  it "bounds weight-FSE symbols to max_bits instead of 255" do
    # FSE weight distribution naming symbol 12 (a dictionary-only weight).
    counts = Array(Int32).new(13, 0)
    counts[0] = 14
    counts[1] = 16
    counts[12] = 2
    fse_desc = Zstd::FSE.write_table_description(counts, 5)
    assert_raises(Zstd::CorruptionError) do
      Zstd::FSE.read_table_description(fse_desc, 11, 6)
    end
    parsed, _ = Zstd::FSE.read_table_description(fse_desc, 12, 6)
    assert_equal 12, parsed.max_symbol, "symbol 12 accepted at dictionary bound"
    wrapper = IO::Memory.new
    wrapper.write_byte((fse_desc.size + 1).to_u8)
    wrapper.write(fse_desc)
    wrapper.write_byte(0x01_u8)
    tree = wrapper.to_slice.dup
    frame_error = assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(tree, 0)
    end
    assert_includes frame_error.message.to_s, "FSE table description",
      "frame weight table rejects symbol 12 before weight decoding"
    dict_error = assert_raises(Zstd::CorruptionError) do
      Zstd::Huffman.read_table(tree, 0, Zstd::Huffman::MAX_DICTIONARY_BITS)
    end
    assert_includes dict_error.message.to_s, "Huffman weights",
      "dictionary bound reaches weight decoding instead of rejecting symbols"
  end
end
