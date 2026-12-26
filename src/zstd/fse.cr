module Zstd::FSE
  struct Entry
    getter symbol : Int32
    getter nb_bits : Int32
    getter baseline : Int32

    def initialize(@symbol, @nb_bits, @baseline)
    end
  end

  class DecodeTable
    getter accuracy_log : Int32
    getter entries : Array(Entry)
    getter max_symbol : Int32

    def initialize(@accuracy_log, @entries, @max_symbol)
    end

    def [](state : Int32) : Entry
      @entries[state]
    end

    def self.from_normalized(normalized : Array(Int32), accuracy_log : Int32) : DecodeTable
      raise CorruptionError.new("invalid FSE accuracy log") unless accuracy_log >= 1 && accuracy_log <= 15
      max_symbol = normalized.size - 1
      raise CorruptionError.new("empty FSE distribution") if max_symbol < 0
      raise CorruptionError.new("FSE symbol value too large") if max_symbol > 255

      size = 1 << accuracy_log
      raise CorruptionError.new("FSE distribution sum mismatch") unless normalized_total(normalized) == size

      table_symbols = Array(Int32).new(size, -1)
      symbol_next = Array(Int32).new(normalized.size, 0)
      high_threshold = lay_negative_symbols(normalized, table_symbols, symbol_next)
      spread_positive_symbols(normalized, table_symbols, high_threshold, size)
      entries = build_entries(table_symbols, symbol_next, accuracy_log)
      DecodeTable.new(accuracy_log, entries, max_symbol)
    end

    def self.predefined_literals_length : DecodeTable
      normalized = [
        4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
        2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
        -1, -1, -1, -1,
      ] of Int32
      from_normalized(normalized, 6)
    end

    def self.predefined_match_length : DecodeTable
      normalized = [
        1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
        -1, -1, -1, -1, -1, -1, -1,
      ] of Int32
      from_normalized(normalized, 6)
    end

    def self.predefined_offset : DecodeTable
      normalized = [
        1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
      ] of Int32
      from_normalized(normalized, 5)
    end

    def self.rle(symbol : Int32) : DecodeTable
      raise CorruptionError.new("invalid FSE RLE symbol") unless symbol >= 0 && symbol <= 255
      DecodeTable.new(0, [Entry.new(symbol, 0, 0)], symbol)
    end

    private def self.normalized_total(normalized : Array(Int32)) : Int32
      total = 0
      normalized.each do |count|
        raise CorruptionError.new("invalid FSE normalized count") if count < -1
        total += count == -1 ? 1 : count
      end
      total
    end

    private def self.lay_negative_symbols(normalized : Array(Int32),
                                          table_symbols : Array(Int32),
                                          symbol_next : Array(Int32)) : Int32
      high_threshold = table_symbols.size - 1
      normalized.each_with_index do |count, symbol|
        if count == -1
          table_symbols[high_threshold] = symbol
          high_threshold -= 1
          symbol_next[symbol] = 1
        elsif count > 0
          symbol_next[symbol] = count
        end
      end
      high_threshold
    end

    private def self.spread_positive_symbols(normalized : Array(Int32),
                                             table_symbols : Array(Int32),
                                             high_threshold : Int32,
                                             size : Int32) : Nil
      step = (size >> 1) + (size >> 3) + 3
      mask = size - 1
      position = 0
      normalized.each_with_index do |count, symbol|
        next unless count > 0
        position = spread_symbol_run(symbol, count, position, table_symbols,
          high_threshold, mask, step)
      end
      raise CorruptionError.new("invalid FSE distribution") unless position == 0
      raise CorruptionError.new("incomplete FSE table") if table_symbols.any? { |sym| sym < 0 }
    end

    private def self.spread_symbol_run(symbol : Int32, count : Int32, position : Int32,
                                       table_symbols : Array(Int32),
                                       high_threshold : Int32, mask : Int32,
                                       step : Int32) : Int32
      i = 0
      while i < count
        raise CorruptionError.new("invalid FSE distribution") if table_symbols[position] != -1
        table_symbols[position] = symbol
        position = (position + step) & mask
        while position > high_threshold
          position = (position + step) & mask
        end
        i += 1
      end
      position
    end

    private def self.build_entries(table_symbols : Array(Int32),
                                   symbol_next : Array(Int32),
                                   accuracy_log : Int32) : Array(Entry)
      size = table_symbols.size
      Array(Entry).new(size) do |state_index|
        symbol = table_symbols[state_index]
        next_state = symbol_next[symbol]
        symbol_next[symbol] = next_state + 1
        nb_bits = accuracy_log - highbit(next_state)
        baseline = (next_state << nb_bits) - size
        Entry.new(symbol, nb_bits, baseline)
      end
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

  def self.read_table_description(data : Bytes, max_symbol : Int32,
                                  max_accuracy_log : Int32) : {DecodeTable, Int32}
    raise CorruptionError.new("truncated FSE table description") if data.empty?
    raise CorruptionError.new("invalid FSE max symbol") if max_symbol < 0 || max_symbol > 255
    max_sv1 = max_symbol + 1

    accuracy_log = read_le_bits(data, 0, 4).to_i32 + 5
    if accuracy_log > 15 || accuracy_log > max_accuracy_log
      raise CorruptionError.new("FSE accuracy log too large")
    end

    parsed = parse_counts(data, max_sv1, accuracy_log)
    raise CorruptionError.new("invalid FSE table description") unless parsed[:remaining] == 1
    raise CorruptionError.new("FSE symbols exceed maximum") if parsed[:charnum] > max_sv1
    raise CorruptionError.new("empty FSE table description") if parsed[:charnum] <= 0
    consumed = (parsed[:pos] + 7) >> 3
    raise CorruptionError.new("truncated FSE table description") if consumed > data.size

    table = DecodeTable.from_normalized(parsed[:counts][0, parsed[:charnum]], accuracy_log)
    {table, consumed}
  end

  private def self.parse_counts(data : Bytes, max_sv1 : Int32, accuracy_log : Int32) : NamedTuple(counts: Array(Int32), charnum: Int32, pos: Int32, remaining: Int32)
    remaining = (1 << accuracy_log) + 1
    threshold = 1 << accuracy_log
    nb_bits = accuracy_log + 1
    counts = Array(Int32).new(max_sv1, 0)
    charnum = 0
    pos = 4
    previous_zero = false

    loop do
      if previous_zero
        pos, added = parse_zero_repeats(data, pos)
        charnum += added
        break if charnum >= max_sv1
      end

      count, used = decode_normalized_count(data, pos, remaining, threshold, nb_bits)
      pos += used
      remaining -= count.abs
      counts[charnum] = count
      charnum += 1
      previous_zero = count == 0

      if remaining < threshold
        break if remaining <= 1
        nb_bits = highbit(remaining) + 1
        threshold = 1 << (nb_bits - 1)
      end
      break if charnum >= max_sv1
    end

    {counts: counts, charnum: charnum, pos: pos, remaining: remaining}
  end

  private def self.read_le_bits(data : Bytes, bit_pos : Int32, count : Int32) : UInt32
    value = 0_u32
    i = 0
    while i < count
      bit_index = bit_pos + i
      byte_index = bit_index >> 3
      if byte_index < data.size
        if ((data[byte_index].to_u32 >> (bit_index & 7)) & 1_u32) != 0_u32
          value |= 1_u32 << i
        end
      end
      i += 1
    end
    value
  end

  private def self.parse_zero_repeats(data : Bytes, pos : Int32) : {Int32, Int32}
    added = 0
    loop do
      flag = read_le_bits(data, pos, 2)
      pos += 2
      if flag == 3_u32
        added += 3
      else
        added += flag.to_i32
        return {pos, added}
      end
    end
  end

  private def self.decode_normalized_count(data : Bytes, pos : Int32, remaining : Int32,
                                           threshold : Int32, nb_bits : Int32) : {Int32, Int32}
    max = (2 * threshold - 1) - remaining
    low = read_le_bits(data, pos, nb_bits - 1).to_i32
    if low < max
      {low - 1, nb_bits - 1}
    else
      raw = read_le_bits(data, pos, nb_bits).to_i32
      raw -= max if raw >= threshold
      {raw - 1, nb_bits}
    end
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
