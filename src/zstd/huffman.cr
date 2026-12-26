module Zstd::Huffman
  MAX_BITS = 11

  struct DecodeEntry
    getter symbol : UInt8
    getter nb_bits : Int32

    def initialize(@symbol, @nb_bits)
    end
  end

  class DecodeTable
    getter max_bits : Int32
    getter entries : Array(DecodeEntry)

    def initialize(@max_bits, @entries)
    end

    def decode_stream(data : Bytes, expected_size : Int32) : Bytes
      raise CorruptionError.new("negative Huffman output size") if expected_size < 0
      reader = BitReader.new(data)
      result = Bytes.new(expected_size)
      i = 0
      while i < expected_size
        index = reader.peek_bits(@max_bits).to_i32
        raise CorruptionError.new("invalid Huffman table lookup") if index < 0 || index >= @entries.size
        entry = @entries[index]
        if entry.nb_bits <= 0 || entry.nb_bits > @max_bits
          raise CorruptionError.new("invalid Huffman table entry")
        end
        result[i] = entry.symbol
        reader.skip_bits(entry.nb_bits)
        i += 1
      end
      raise CorruptionError.new("corrupt Huffman bitstream") unless reader.exhausted?
      result
    end
  end

  class EncodeTable
    getter max_bits : Int32
    getter lengths : Array(Int32)
    getter codes : Array(UInt32)
    getter weights : Array(Int32)
    getter last_symbol : Int32

    private def initialize(@max_bits, @lengths, @codes, @weights, @last_symbol)
    end

    def self.build(data : Bytes) : EncodeTable?
      return if data.empty?
      freqs = Array(Int32).new(256, 0)
      data.each { |byte| freqs[byte] += 1 }
      last_symbol = -1
      nonzero = 0
      256.times do |symbol|
        next if freqs[symbol] == 0
        last_symbol = symbol
        nonzero += 1
      end
      return if nonzero < 2 || last_symbol > 128
      lengths = limited_lengths(freqs, last_symbol, MAX_BITS)
      max_bits = 0
      lengths.each { |len| max_bits = len if len > max_bits }
      return if max_bits <= 0 || max_bits > MAX_BITS
      weights = Array(Int32).new(256, 0)
      lengths.each_with_index do |len, symbol|
        weights[symbol] = len == 0 ? 0 : max_bits + 1 - len
      end
      codes = assign_codes(weights, max_bits)
      new(max_bits, lengths, codes, weights, last_symbol)
    end

    def tree_description : Bytes
      count = @last_symbol
      result = Bytes.new(1 + (count + 1) // 2)
      result[0] = (127 + count).to_u8
      i = 0
      while i < count
        high = @weights[i]
        low = i + 1 < count ? @weights[i + 1] : 0
        result[1 + i // 2] = ((high << 4) | low).to_u8
        i += 2
      end
      result
    end

    def encode_stream(data : Bytes) : Bytes
      writer = BitWriter.new
      i = data.size - 1
      while i >= 0
        symbol = data[i]
        nb_bits = @lengths[symbol]
        raise CorruptionError.new("symbol absent from Huffman table") if nb_bits <= 0
        writer.write_bits(@codes[symbol].to_u64, nb_bits)
        i -= 1
      end
      writer.finish
    end

    private def self.limited_lengths(freqs : Array(Int32), last_symbol : Int32,
                                     max_bits : Int32) : Array(Int32)
      leaves = Array({Int64, Int32}).new
      (0..last_symbol).each do |symbol|
        freq = freqs[symbol]
        leaves << {freq.to_i64, symbol} if freq > 0
      end
      leaves.sort_by! { |entry| {entry[0], entry[1]} }
      current = leaves.map { |entry| {entry[0], [entry[1]]} }
      (max_bits - 1).times do
        packages = Array({Int64, Array(Int32)}).new
        i = 0
        while i + 1 < current.size
          left = current[i]
          right = current[i + 1]
          packages << {left[0] + right[0], left[1] + right[1]}
          i += 2
        end
        merged = Array({Int64, Array(Int32)}).new
        li = 0
        pi = 0
        while li < leaves.size || pi < packages.size
          if pi >= packages.size || (li < leaves.size && leaves[li][0] <= packages[pi][0])
            merged << {leaves[li][0], [leaves[li][1]]}
            li += 1
          else
            merged << packages[pi]
            pi += 1
          end
        end
        current = merged
      end
      needed = 2 * leaves.size - 2
      raise CorruptionError.new("cannot build length-limited Huffman tree") if current.size < needed
      lengths = Array(Int32).new(256, 0)
      current[0, needed].each do |item|
        item[1].each { |symbol| lengths[symbol] += 1 }
      end
      leaves.each do |leaf|
        symbol = leaf[1]
        if lengths[symbol] <= 0 || lengths[symbol] > max_bits
          raise CorruptionError.new("invalid length-limited Huffman tree")
        end
      end
      lengths
    end

    private def self.assign_codes(weights : Array(Int32), max_bits : Int32) : Array(UInt32)
      codes = Array(UInt32).new(256, 0_u32)
      position = 0
      w = 1
      while w <= max_bits
        length = 1 << (w - 1)
        weights.each_with_index do |weight, symbol|
          next unless weight == w
          codes[symbol] = (position >> (w - 1)).to_u32
          position += length
        end
        w += 1
      end
      raise CorruptionError.new("incomplete Huffman tree") unless position == (1 << max_bits)
      codes
    end
  end

  def self.build_table(weights : Array(Int32)) : DecodeTable
    raise CorruptionError.new("invalid Huffman weights") if weights.empty?
    raise CorruptionError.new("too many Huffman symbols") if weights.size > 256
    weight_total, nonzero, rank_one = weight_summary(weights)
    raise CorruptionError.new("empty Huffman tree") if weight_total == 0
    if (weight_total & (weight_total - 1)) != 0
      return build_table(complete_weights(weights))
    end
    raise CorruptionError.new("invalid Huffman tree") if nonzero < 2
    table_log = highbit(weight_total)
    raise CorruptionError.new("Huffman tree too deep") if table_log > MAX_BITS
    if rank_one < 2 || (rank_one & 1) != 0
      raise CorruptionError.new("invalid Huffman weight distribution")
    end
    entries = fill_decode_entries(weights, table_log)
    DecodeTable.new(table_log, entries)
  end

  def self.read_table(data : Bytes, offset : Int32 = 0) : {DecodeTable, Int32}
    if offset < 0 || offset >= data.size
      raise CorruptionError.new("truncated Huffman table description")
    end
    header = data[offset].to_i32
    if header >= 128
      parse_direct_table(data, offset, header)
    else
      parse_fse_table(data, offset, header)
    end
  end

  private def self.weight_summary(weights : Array(Int32)) : {Int32, Int32, Int32}
    weight_total = 0
    nonzero = 0
    rank_one = 0
    weights.each do |weight|
      raise CorruptionError.new("invalid Huffman weight") if weight < 0 || weight > MAX_BITS
      next if weight == 0
      nonzero += 1
      rank_one += 1 if weight == 1
      weight_total += (1 << weight) >> 1
    end
    {weight_total, nonzero, rank_one}
  end

  private def self.fill_decode_entries(weights : Array(Int32),
                                       table_log : Int32) : Array(DecodeEntry)
    size = 1 << table_log
    entries = Array(DecodeEntry).new(size) { DecodeEntry.new(0_u8, 0) }
    position = 0
    w = 1
    while w <= table_log
      length = 1 << (w - 1)
      nb_bits = table_log + 1 - w
      weights.each_with_index do |weight, symbol|
        next unless weight == w
        raise CorruptionError.new("too many Huffman symbols") if symbol > 255
        position = fill_repeated(entries, position, size, symbol, nb_bits, length)
      end
      w += 1
    end
    raise CorruptionError.new("invalid Huffman tree") unless position == size
    entries
  end

  private def self.fill_repeated(entries : Array(DecodeEntry), position : Int32,
                                 size : Int32, symbol : Int32, nb_bits : Int32,
                                 length : Int32) : Int32
    j = 0
    while j < length
      raise CorruptionError.new("invalid Huffman tree") if position >= size
      entries[position] = DecodeEntry.new(symbol.to_u8, nb_bits)
      position += 1
      j += 1
    end
    position
  end

  private def self.parse_direct_table(data : Bytes, offset : Int32,
                                      header : Int32) : {DecodeTable, Int32}
    nweights = header - 127
    nbytes = (nweights + 1) // 2
    if offset + 1 + nbytes > data.size
      raise CorruptionError.new("truncated Huffman table description")
    end
    listed = Array(Int32).new(nweights) do |i|
      byte = data[offset + 1 + (i // 2)]
      i.even? ? (byte >> 4).to_i32 : (byte & 0x0f_u8).to_i32
    end
    listed.each do |weight|
      raise CorruptionError.new("invalid Huffman weight") if weight > MAX_BITS
    end
    {build_table(complete_weights(listed)), 1 + nbytes}
  end

  private def self.parse_fse_table(data : Bytes, offset : Int32,
                                   header : Int32) : {DecodeTable, Int32}
    comp_size = header
    if comp_size == 0 || offset + 1 + comp_size > data.size
      raise CorruptionError.new("truncated Huffman table description")
    end
    fse_data = data[offset + 1, comp_size]
    fse_table, hdr_bytes = FSE.read_table_description(fse_data, 255, 6)
    if hdr_bytes >= comp_size
      raise CorruptionError.new("truncated Huffman weight bitstream")
    end
    bitstream = fse_data[hdr_bytes, comp_size - hdr_bytes]
    listed = decode_weights(fse_table, bitstream)
    {build_table(complete_weights(listed)), 1 + comp_size}
  end

  private def self.complete_weights(listed : Array(Int32)) : Array(Int32)
    raise CorruptionError.new("empty Huffman weight list") if listed.empty?
    weight_total = 0
    listed.each do |weight|
      raise CorruptionError.new("invalid Huffman weight") if weight < 0 || weight > MAX_BITS
      next if weight == 0
      weight_total += (1 << weight) >> 1
    end
    raise CorruptionError.new("empty Huffman tree") if weight_total == 0
    table_log = highbit(weight_total) + 1
    raise CorruptionError.new("Huffman tree too deep") if table_log > MAX_BITS
    total = 1 << table_log
    rest = total - weight_total
    unless rest > 0 && (rest & (rest - 1)) == 0
      raise CorruptionError.new("invalid Huffman last weight")
    end
    last_weight = highbit(rest) + 1
    raise CorruptionError.new("invalid Huffman last weight") if last_weight > MAX_BITS
    result = listed.dup
    result << last_weight
    raise CorruptionError.new("too many Huffman symbols") if result.size > 256
    result
  end

  private def self.decode_weights(table : FSE::DecodeTable,
                                  bitstream : Bytes) : Array(Int32)
    reader = BitReader.new(bitstream)
    accuracy_log = table.accuracy_log
    s1 = reader.read_bits(accuracy_log).to_i32
    raise CorruptionError.new("truncated Huffman weights") if reader.overread?
    s2 = reader.read_bits(accuracy_log).to_i32
    raise CorruptionError.new("truncated Huffman weights") if reader.overread?

    weights = Array(Int32).new
    emit = ->(entry : FSE::Entry) do
      raise CorruptionError.new("too many Huffman weights") if weights.size >= 255
      weights << entry.symbol
    end

    loop do
      e1 = entry_for(table, s1)
      emit.call(e1)
      s1 = e1.baseline + reader.read_bits(e1.nb_bits).to_i32
      if reader.overread?
        e2 = entry_for(table, s2)
        emit.call(e2)
        s2 = e2.baseline + reader.read_bits(e2.nb_bits).to_i32
        break
      end

      e2 = entry_for(table, s2)
      emit.call(e2)
      s2 = e2.baseline + reader.read_bits(e2.nb_bits).to_i32
      if reader.overread?
        e1b = entry_for(table, s1)
        emit.call(e1b)
        s1 = e1b.baseline + reader.read_bits(e1b.nb_bits).to_i32
        break
      end
    end

    raise CorruptionError.new("empty Huffman weight list") if weights.empty?
    weights
  end

  private def self.entry_for(table : FSE::DecodeTable, state : Int32) : FSE::Entry
    if state < 0 || state >= table.entries.size
      raise CorruptionError.new("invalid FSE state in Huffman weights")
    end
    table[state]
  end

  private def self.highbit(value : Int32) : Int32
    bit = -1
    v = value
    while v > 0
      bit += 1
      v >>= 1
    end
    bit
  end
end
