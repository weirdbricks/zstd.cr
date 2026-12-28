module Zstd::FSE
  struct Entry
    @packed : UInt32

    def initialize(symbol : Int32, nb_bits : Int32, baseline : Int32)
      @packed = (symbol.to_u32 & 0xFF_u32) |
                ((nb_bits.to_u32 & 0xF_u32) << 8) |
                ((baseline.to_u32 & 0x7FFF_u32) << 12)
    end

    @[AlwaysInline]
    def symbol : Int32
      (@packed & 0xFF_u32).to_i32
    end

    @[AlwaysInline]
    def nb_bits : Int32
      ((@packed >> 8) & 0xF_u32).to_i32
    end

    @[AlwaysInline]
    def baseline : Int32
      (@packed >> 12).to_i32
    end
  end

  class DecodeTable
    getter accuracy_log : Int32
    getter entries : Slice(Entry)
    getter max_symbol : Int32
    getter normalized_counts : Array(Int32)?
    property encode_codec : EncodeCodec?

    def initialize(@accuracy_log, @entries, @max_symbol, @normalized_counts = nil)
      @encode_codec = nil
    end

    # True when *other* describes exactly the same decoding table:
    # same accuracy log and identical symbol/nb_bits/baseline per
    # state. Used by encoders to decide repeat-table emission.
    def same_as?(other : DecodeTable) : Bool
      return false unless accuracy_log == other.accuracy_log
      return false unless entries.size == other.entries.size
      entries.each_with_index do |entry, index|
        other_entry = other.entries[index]
        return false unless entry.symbol == other_entry.symbol
        return false unless entry.nb_bits == other_entry.nb_bits
        return false unless entry.baseline == other_entry.baseline
      end
      true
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
      raise CorruptionError.new("FSE distribution must have at least two symbols") unless at_least_two_symbols?(normalized)

      table_symbols = Array(Int32).new(size, -1)
      symbol_next = Array(Int32).new(normalized.size, 0)
      high_threshold = lay_negative_symbols(normalized, table_symbols, symbol_next)
      spread_positive_symbols(normalized, table_symbols, high_threshold, size)
      entries = build_entries(table_symbols, symbol_next, accuracy_log)
      DecodeTable.new(accuracy_log, entries, max_symbol, normalized.dup)
    end

    # Builds a table without allocating, writing entries/symbol/next
    # scratch into caller-owned buffers. The returned table's
    # `entries` slice references the first `1 << accuracy_log` slots
    # of *entries_buf* and holds no normalized counts. Used by the
    # decoder's per-table-type scratch buffers.
    def self.from_normalized_into(counts : Pointer(Int32), charnum : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                  accuracy_log : Int32, entries_buf : Slice(Entry),
                                  symbol_buf : Slice(Int32),
                                  next_buf : Slice(Int32)) : DecodeTable
      raise CorruptionError.new("invalid FSE accuracy log") unless accuracy_log >= 1 && accuracy_log <= 15
      max_symbol = charnum - 1
      raise CorruptionError.new("empty FSE distribution") if max_symbol < 0
      raise CorruptionError.new("FSE symbol value too large") if max_symbol > 255
      size = 1 << accuracy_log
      if entries_buf.size < size
        raise ArgumentError.new("FSE entries buffer too small: need #{size}, got #{entries_buf.size}")
      end
      if symbol_buf.size < size
        raise ArgumentError.new("FSE symbol buffer too small: need #{size}, got #{symbol_buf.size}")
      end
      if next_buf.size < charnum
        raise ArgumentError.new("FSE next-state buffer too small: need #{charnum}, got #{next_buf.size}")
      end
      total = 0
      nonzero = 0
      i = 0
      while i < charnum
        count = counts[i]
        raise CorruptionError.new("invalid FSE normalized count") if count < -1
        total += count == -1 ? 1 : count
        nonzero += 1 unless count == 0
        i += 1
      end
      raise CorruptionError.new("FSE distribution sum mismatch") unless total == size
      raise CorruptionError.new("FSE distribution must have at least two symbols") if nonzero < 2

      symbols_ptr = symbol_buf.to_unsafe
      next_ptr = next_buf.to_unsafe
      i = 0
      while i < size
        symbols_ptr[i] = -1
        i += 1
      end
      high_threshold = size - 1
      symbol = 0
      while symbol < charnum
        count = counts[symbol]
        if count == -1
          symbols_ptr[high_threshold] = symbol
          high_threshold -= 1
          next_ptr[symbol] = 1
        elsif count > 0
          next_ptr[symbol] = count
        end
        symbol += 1
      end
      step = (size >> 1) + (size >> 3) + 3
      mask = size - 1
      position = 0
      symbol = 0
      while symbol < charnum
        count = counts[symbol]
        if count > 0
          i = 0
          while i < count
            raise CorruptionError.new("invalid FSE distribution") if symbols_ptr[position] != -1
            symbols_ptr[position] = symbol
            position = (position + step) & mask
            while position > high_threshold
              position = (position + step) & mask
            end
            i += 1
          end
        end
        symbol += 1
      end
      raise CorruptionError.new("invalid FSE distribution") unless position == 0
      i = 0
      while i < size
        raise CorruptionError.new("incomplete FSE table") if symbols_ptr[i] < 0
        i += 1
      end
      entries_ptr = entries_buf.to_unsafe
      i = 0
      while i < size
        sym = symbols_ptr[i]
        next_state = next_ptr[sym]
        next_ptr[sym] = next_state + 1
        nb_bits = accuracy_log - (31 &- next_state.leading_zeros_count)
        baseline = (next_state << nb_bits) - size
        entries_ptr[i] = Entry.new(sym, nb_bits, baseline)
        i += 1
      end
      DecodeTable.new(accuracy_log, Slice(Entry).new(entries_ptr, size), max_symbol, nil)
    end

    def self.predefined_literals_length : DecodeTable
      PREDEFINED_LITERALS_LENGTH
    end

    def self.predefined_match_length : DecodeTable
      PREDEFINED_MATCH_LENGTH
    end

    def self.predefined_offset : DecodeTable
      PREDEFINED_OFFSET
    end

    def self.rle(symbol : Int32) : DecodeTable
      raise CorruptionError.new("invalid FSE RLE symbol") unless symbol >= 0 && symbol <= 255
      DecodeTable.new(0, Slice[Entry.new(symbol, 0, 0)], symbol)
    end

    private def self.normalized_total(normalized : Array(Int32)) : Int32
      total = 0
      ptr = normalized.to_unsafe
      i = 0
      size = normalized.size
      while i < size
        count = ptr[i]
        raise CorruptionError.new("invalid FSE normalized count") if count < -1
        total += count == -1 ? 1 : count
        i += 1
      end
      total
    end

    # The reference FSE decoder rejects a distribution whose only
    # nonzero count is the full table (`normalizedCounter[charnum-1]
    # == 1 << tableLog`): a valid FSE table must have at least two
    # symbols with nonzero probability (a single-symbol stream uses
    # RLE mode instead).
    private def self.at_least_two_symbols?(normalized : Array(Int32)) : Bool
      nonzero = 0
      normalized.each do |count|
        nonzero += 1 unless count == 0
        return true if nonzero >= 2
      end
      false
    end

    private def self.lay_negative_symbols(normalized : Array(Int32),
                                          table_symbols : Array(Int32),
                                          symbol_next : Array(Int32)) : Int32
      high_threshold = table_symbols.size - 1
      norm_ptr = normalized.to_unsafe
      symbols_ptr = table_symbols.to_unsafe
      next_ptr = symbol_next.to_unsafe
      symbol = 0
      size = normalized.size
      while symbol < size
        count = norm_ptr[symbol]
        if count == -1
          symbols_ptr[high_threshold] = symbol
          high_threshold -= 1
          next_ptr[symbol] = 1
        elsif count > 0
          next_ptr[symbol] = count
        end
        symbol += 1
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
      norm_ptr = normalized.to_unsafe
      symbols_ptr = table_symbols.to_unsafe
      symbol = 0
      norm_size = normalized.size
      while symbol < norm_size
        count = norm_ptr[symbol]
        if count > 0
          i = 0
          while i < count
            raise CorruptionError.new("invalid FSE distribution") if symbols_ptr[position] != -1
            symbols_ptr[position] = symbol
            position = (position + step) & mask
            while position > high_threshold
              position = (position + step) & mask
            end
            i += 1
          end
        end
        symbol += 1
      end
      raise CorruptionError.new("invalid FSE distribution") unless position == 0
      i = 0
      while i < table_symbols.size
        raise CorruptionError.new("incomplete FSE table") if symbols_ptr[i] < 0
        i += 1
      end
    end

    private def self.build_entries(table_symbols : Array(Int32),
                                   symbol_next : Array(Int32),
                                   accuracy_log : Int32) : Slice(Entry)
      size = table_symbols.size
      entries_ptr = GC.malloc_atomic(size * sizeof(Entry)).as(Entry*)
      symbols_ptr = table_symbols.to_unsafe
      next_ptr = symbol_next.to_unsafe
      i = 0
      while i < size
        symbol = symbols_ptr[i]
        next_state = next_ptr[symbol]
        next_ptr[symbol] = next_state + 1
        nb_bits = accuracy_log - (31 &- next_state.leading_zeros_count)
        baseline = (next_state << nb_bits) - size
        entries_ptr[i] = Entry.new(symbol, nb_bits, baseline)
        i += 1
      end
      Slice(Entry).new(entries_ptr, size)
    end
  end

  PREDEFINED_LITERALS_LENGTH = DecodeTable.from_normalized([
    4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
    -1, -1, -1, -1,
  ] of Int32, 6)

  PREDEFINED_MATCH_LENGTH = DecodeTable.from_normalized([
    1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    -1, -1, -1, -1, -1, -1, -1,
  ] of Int32, 6)

  PREDEFINED_OFFSET = DecodeTable.from_normalized([
    1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
  ] of Int32, 5)

  # Sequence table modes (RFC 8878 section 3.1.1.2): the two bits
  # per symbol type in the sequences section header byte.
  MODE_PREDEFINED = 0
  MODE_RLE        = 1
  MODE_FSE        = 2
  MODE_REPEAT     = 3

  # Backward FSE encoder for a decode table: walks the table in
  # reverse, exactly inverting `DecodeTable` transitions. `encode`
  # returns the initial state (for the first symbol) plus, for each
  # position except the last, the {value, nb_bits} update that the
  # decoder consumes *after* reading that position's extra bits to
  # reach the next state. Raises `ArgumentError` when a symbol is
  # absent from the table.
  class EncodeCodec
    getter table : DecodeTable
    getter accuracy_log : Int32

    # Per-symbol state lists, flattened: the states of symbol *s*
    # occupy `@states[@state_offsets[s]...@state_offsets[s + 1]]` in
    # ascending table order (equivalently ascending next-state value).
    @states : Slice(Int32)
    @state_offsets : Array(Int32)
    @symbol_count : Int32
    @table_size : Int32
    # Direct predecessor lookup with one compact row per *present*
    # symbol (`@row_for[symbol]` gives the row, `-1` when absent),
    # built only for structurally canonical tables at `accuracy_log
    # <= 10`. Each present symbol's states tile its row completely,
    # so rows need no initialization and no sentinels: `build_direct`
    # validates the canonical layout while filling and falls back to
    # the predecessor-search path otherwise. Nil selects that path.
    @direct : Slice(UInt16)?
    # symbol -> row base (`row * @table_size`) in `@direct`, `-1` absent
    @row_for : Array(Int32)
    @entries : Slice(Entry)
    @counts : Array(Int32)

    UPDATE_BITS_SHIFT = 16

    def initialize(@table)
      @accuracy_log = @table.accuracy_log
      entries = @table.entries
      @entries = entries
      @table_size = entries.size
      max_symbol = 0
      entries.each do |entry|
        max_symbol = entry.symbol if entry.symbol > max_symbol
      end
      symbol_count = max_symbol + 1
      @symbol_count = symbol_count
      offsets = Array(Int32).new(symbol_count + 1, 0)
      entries.each do |entry|
        offsets[entry.symbol + 1] += 1
      end
      i = 0
      while i < symbol_count
        offsets[i + 1] += offsets[i]
        i += 1
      end
      # Every entry lands in exactly one slot, so no initialization.
      states = Slice(Int32).new(
        GC.malloc_atomic(entries.size * sizeof(Int32)).as(Int32*), entries.size)
      # Reuse `offsets` as the fill cursor: at the end of the pass the
      # cursors have become `offsets[s + 1]`, so restore them.
      entries.each_with_index do |entry, index|
        symbol = entry.symbol
        states[offsets[symbol]] = index
        offsets[symbol] += 1
      end
      i = symbol_count
      while i > 0
        offsets[i] = offsets[i - 1]
        i -= 1
      end
      offsets[0] = 0
      @states = states
      @state_offsets = offsets
      @row_for = Array(Int32).new(symbol_count, -1)
      counts = Array(Int32).new(symbol_count, 0)
      entries.each { |entry| counts[entry.symbol] += 1 }
      @counts = counts
      @direct = @accuracy_log <= 10 ? build_direct(offsets, states) : nil
    end

    def self.for(table : DecodeTable) : EncodeCodec
      existing = table.encode_codec
      return existing if existing
      codec = new(table)
      table.encode_codec = codec
      codec
    end

    def direct? : Bool
      !@direct.nil?
    end

    def direct_rows : Slice(UInt16)
      @direct || raise ArgumentError.new("FSE table has no direct encoding rows")
    end

    def row_for_array : Array(Int32)
      @row_for
    end

    def entries_slice : Slice(Entry)
      @entries
    end

    def state_offsets_array : Array(Int32)
      @state_offsets
    end

    def states_slice : Slice(Int32)
      @states
    end

    def counts_array : Array(Int32)
      @counts
    end

    def supports?(frequencies : Slice(Int32), max_symbol : Int32) : Bool
      i = 0
      limit = Math.min(max_symbol, frequencies.size - 1)
      counts = @counts
      symbol_count = @symbol_count
      while i <= limit
        if frequencies[i] > 0 && (i >= symbol_count || counts[i] == 0)
          return false
        end
        i += 1
      end
      true
    end

    def cross_entropy_bits(frequencies : Slice(Int32), max_symbol : Int32) : Float64
      bits = 0.0
      log_size = @accuracy_log.to_f64
      counts = @counts
      i = 0
      limit = Math.min(max_symbol, frequencies.size - 1)
      while i <= limit
        f = frequencies[i]
        if f > 0
          bits += f.to_f64 * (log_size - Math.log2(counts[i].to_f64))
        end
        i += 1
      end
      bits
    end

    def encode(codes : Array(Int32)) : {Int32, Array({Int32, Int32})}
      initial_state, packed = encode_stream(Slice.new(codes.to_unsafe, codes.size))
      updates = Array({Int32, Int32}).new(packed.size) do |i|
        value = packed[i]
        {(value & 0xFFFF).to_i32, ((value >> UPDATE_BITS_SHIFT) & 0xF).to_i32}
      end
      {initial_state, updates}
    end

    def encode_stream(codes : Slice(Int32)) : {Int32, Slice(UInt32)}
      raise ArgumentError.new("cannot encode empty symbol stream") if codes.empty?
      updates = Slice(UInt32).new(Math.max(codes.size - 1, 1))
      initial_state, _ = encode_into(codes, updates)
      {initial_state, updates[0, codes.size - 1]}
    end

    def encode_into(codes : Slice(Int32), updates : Slice(UInt32)) : {Int32, Int32}
      n = codes.size
      raise ArgumentError.new("cannot encode empty symbol stream") if n == 0
      if updates.size < n - 1
        raise ArgumentError.new("FSE update buffer too small: need #{n - 1}, got #{updates.size}")
      end
      codes_ptr = codes.to_unsafe
      s_next = initial_state(codes_ptr[n - 1])
      updates_ptr = updates.to_unsafe
      if direct = @direct
        encode_direct(codes_ptr, n, s_next, updates_ptr, direct)
      else
        encode_fallback(codes_ptr, n, s_next, updates_ptr)
      end
    end

    def cost_without_updates(codes : Slice(Int32)) : Int32
      n = codes.size
      raise ArgumentError.new("cannot encode empty symbol stream") if n == 0
      codes_ptr = codes.to_unsafe
      s_next = initial_state(codes_ptr[n - 1])
      if direct = @direct
        cost_direct(codes_ptr, n, s_next, direct)
      else
        cost_fallback(codes_ptr, n, s_next)
      end
    end

    private def cost_direct(codes_ptr : Pointer(Int32), n : Int32, s_next : Int32,
                            direct : Slice(UInt16)) : Int32
      symbol_count = @symbol_count
      rows_ptr = direct.to_unsafe
      entries_ptr = @entries.to_unsafe
      row_for_ptr = @row_for.to_unsafe
      total_bits = 0
      i = n - 2
      while i >= 0
        symbol = codes_ptr[i]
        base = symbol >= 0 && symbol < symbol_count ? row_for_ptr[symbol] : -1
        lookup_error(symbol, symbol_count) if base < 0
        state = rows_ptr[base + s_next].to_i32
        total_bits += entries_ptr[state].nb_bits
        s_next = state
        i -= 1
      end
      total_bits
    end

    private def cost_fallback(codes_ptr : Pointer(Int32), n : Int32, s_next : Int32) : Int32
      symbol_count = @symbol_count
      entries = @entries.to_unsafe
      offsets_ptr = @state_offsets.to_unsafe
      states_ptr = @states.to_unsafe
      total_bits = 0
      i = n - 2
      while i >= 0
        symbol = codes_ptr[i]
        if symbol < 0 || symbol >= symbol_count
          raise ArgumentError.new("symbol #{symbol} outside FSE table")
        end
        start = offsets_ptr[symbol]
        count = offsets_ptr[symbol + 1] - start
        if count == 0
          raise ArgumentError.new("symbol #{symbol} absent from FSE table")
        end
        state = find_predecessor(states_ptr + start, count, s_next, entries)
        entry = entries[state]
        total_bits += entry.nb_bits
        s_next = state
        i -= 1
      end
      total_bits
    end

    private def encode_direct(codes_ptr : Pointer(Int32), n : Int32, s_next : Int32,
                              updates_ptr : Pointer(UInt32),
                              direct : Slice(UInt16)) : {Int32, Int32}
      symbol_count = @symbol_count
      rows_ptr = direct.to_unsafe
      entries_ptr = @entries.to_unsafe
      row_for_ptr = @row_for.to_unsafe
      total_bits = 0
      i = n - 2
      while i >= 0
        symbol = codes_ptr[i]
        base = symbol >= 0 && symbol < symbol_count ? row_for_ptr[symbol] : -1
        lookup_error(symbol, symbol_count) if base < 0
        state = rows_ptr[base + s_next].to_i32
        entry = entries_ptr[state]
        bits = entry.nb_bits
        updates_ptr[i] = (s_next - entry.baseline).to_u32 | (bits.to_u32 << UPDATE_BITS_SHIFT)
        total_bits += bits
        s_next = state
        i -= 1
      end
      {s_next, total_bits}
    end

    private def encode_fallback(codes_ptr : Pointer(Int32), n : Int32, s_next : Int32,
                                updates_ptr : Pointer(UInt32)) : {Int32, Int32}
      symbol_count = @symbol_count
      entries = @entries.to_unsafe
      offsets_ptr = @state_offsets.to_unsafe
      states_ptr = @states.to_unsafe
      total_bits = 0
      i = n - 2
      while i >= 0
        symbol = codes_ptr[i]
        if symbol < 0 || symbol >= symbol_count
          raise ArgumentError.new("symbol #{symbol} outside FSE table")
        end
        start = offsets_ptr[symbol]
        count = offsets_ptr[symbol + 1] - start
        if count == 0
          raise ArgumentError.new("symbol #{symbol} absent from FSE table")
        end
        state = find_predecessor(states_ptr + start, count, s_next, entries)
        entry = entries[state]
        bits = entry.nb_bits
        value = s_next - entry.baseline
        updates_ptr[i] = value.to_u32 | (bits.to_u32 << UPDATE_BITS_SHIFT)
        total_bits += bits
        s_next = state
        i -= 1
      end
      {s_next, total_bits}
    end

    private def find_predecessor(states_ptr : Pointer(Int32), count : Int32,
                                 s_next : Int32, entries : Pointer(Entry)) : Int32
      i = 0
      while i < count
        state = states_ptr[i]
        entry = entries[state]
        bits = entry.nb_bits
        baseline = entry.baseline
        if s_next >= baseline && s_next < baseline + (1 << bits)
          return state
        end
        i += 1
      end
      raise ArgumentError.new("failed to find FSE predecessor state")
    end

    private def initial_state(symbol : Int32) : Int32
      if symbol < 0 || symbol >= @symbol_count
        raise ArgumentError.new("symbol #{symbol} outside FSE table")
      end
      start = @state_offsets[symbol]
      if start == @state_offsets[symbol + 1]
        raise ArgumentError.new("symbol #{symbol} absent from FSE table")
      end
      @states[start]
    end

    private def lookup_error(symbol : Int32, symbol_count : Int32) : NoReturn
      if symbol < 0 || symbol >= symbol_count
        raise ArgumentError.new("symbol #{symbol} outside FSE table")
      end
      raise ArgumentError.new("symbol #{symbol} absent from FSE table")
    end

    # Builds the direct predecessor rows for the structurally
    # canonical tables `DecodeTable.from_normalized` and
    # `DecodeTable.rle` produce: the k-th state of a symbol with
    # `count` states has next-state `count + k`, `nb_bits ==
    # accuracy_log - highbit(next_state)` and `baseline ==
    # (next_state << nb_bits) - table_size`. Such tables have each
    # symbol's state ranges tile `[0, table_size)` exactly, which is
    # what the per-state check below establishes before each fill, so
    # rows need no sentinels. Returns nil for anything else (only
    # reachable through hand-built tables), keeping the exact legacy
    # semantics through the predecessor-search path.
    private def build_direct(offsets : Array(Int32),
                             states : Slice(Int32)) : Slice(UInt16)?
      symbol_count = @symbol_count
      table_size = @table_size
      accuracy_log = @accuracy_log
      return unless table_size == (1 << accuracy_log)
      row_for = @row_for.to_unsafe
      entries_ptr = @entries.to_unsafe
      states_ptr = states.to_unsafe
      offsets_ptr = offsets.to_unsafe
      row_count = 0
      symbol = 0
      while symbol < symbol_count
        row_count += 1 if offsets_ptr[symbol] < offsets_ptr[symbol + 1]
        symbol += 1
      end
      # Rows of present symbols are filled completely, so the backing
      # memory needs no initialization and is allocated unscanned
      # and uncleared.
      direct = Slice(UInt16).new(
        GC.malloc_atomic(row_count * table_size * sizeof(UInt16)).as(UInt16*),
        row_count * table_size)
      direct_ptr = direct.to_unsafe
      symbol = 0
      row = 0
      while symbol < symbol_count
        start = offsets_ptr[symbol]
        count = offsets_ptr[symbol + 1] - start
        if count > 0
          base = row * table_size
          row_for[symbol] = base
          row += 1
          k = 0
          while k < count
            next_state = count + k
            bits = accuracy_log - highbit(next_state)
            state = states_ptr[start + k]
            entry = entries_ptr[state]
            return unless entry.nb_bits == bits
            baseline = (next_state << bits) - table_size
            return unless entry.baseline == baseline
            state_slot = state.to_u16
            pattern = state_slot.to_u64 * 0x0001_0001_0001_0001_u64
            j = baseline
            finish = baseline + (1 << bits)
            while j + 4 <= finish
              (direct_ptr + base + j).as(UInt64*)[0] = pattern
              j += 4
            end
            while j < finish
              direct_ptr[base + j] = state_slot
              j += 1
            end
            k += 1
          end
        end
        symbol += 1
      end
      direct
    end

    private def highbit(value : Int32) : Int32
      bit = -1
      v = value
      while v > 0
        bit += 1
        v >>= 1
      end
      bit
    end
  end

  # The chosen encoding for one symbol type of a sequences section:
  # which table mode to emit, the effective decode table (also the
  # table a later block may repeat), the optional FSE table
  # description or RLE symbol, and the backward-encoded initial
  # state plus per-position updates.
  struct EncodePlan
    getter mode : Int32
    getter table : DecodeTable
    getter description : Bytes?
    getter rle_symbol : Int32?
    getter initial_state : Int32
    getter packed_updates : Slice(UInt32)
    getter cost_bits : Int32

    def initialize(@mode, @table, @description, @rle_symbol,
                   @initial_state, @packed_updates, @cost_bits)
    end
  end

  # Shape-only result of the frequency planner: which table mode to
  # emit and its table/description, without backward-encoded state
  # (that depends on symbol order and is derived by the fused writer).
  struct PlanChoice
    getter mode : Int32
    getter table : DecodeTable
    getter description : Bytes?
    getter rle_symbol : Int32?
    getter cost_bits : Int32

    def initialize(@mode, @table, @description, @rle_symbol, @cost_bits)
    end
  end

  # Selects the cheapest valid table mode for *codes* (one symbol
  # type of one sequences section): repeat of *previous* (the
  # previous block's table for this type in the same frame, when
  # any), RLE for single-symbol streams, the *predefined* table, or
  # a custom normalized table (accuracy log `ceil(log2(n))` clamped
  # to `5..max_accuracy_log`, plus the maximum log). Cost is header
  # bits (table description bytes or the RLE byte) plus initial
  # state and update bits; ties prefer repeat, then RLE, then
  # predefined. Falls back to whichever candidate encodes; raises
  # `ArgumentError` only when no table can encode the codes (which
  # cannot happen for sequence codes within the type's range).
  LARGE_STREAM_THRESHOLD = 4096
  # The frequency planner used to accept a repeat table when its
  # estimated cost was within 1024 bits of the entropy ideal, and the
  # large-stream exact path used a 512-bit version; both could return
  # a strictly more expensive table. The slack is now zero (all
  # candidates are compared), kept as named constants so the boundary
  # is explicit and regression-tested.
  REPEAT_SLACK_BITS              = 0
  LARGE_STREAM_REPEAT_SLACK_BITS = 0
  # Lower bound on any custom FSE candidate's non-update cost: a table
  # description is at least one byte (8 bits) and accuracy_log >= 5.
  # If an already-evaluated repeat/predefined candidate is within this
  # floor of the empirical entropy ideal, a custom table's cross
  # entropy (which is >= the ideal) plus description/log can never beat
  # it, so the custom build can be skipped safely.
  MIN_CUSTOM_COST_BITS = 8 + 5

  def self.plan_encoding(codes : Array(Int32), max_symbol : Int32,
                         max_accuracy_log : Int32, predefined : DecodeTable,
                         previous : DecodeTable?) : EncodePlan
    updates = Slice(UInt32).new(Math.max(codes.size, 2))
    plan_encoding(Slice.new(codes.to_unsafe, codes.size), max_symbol, max_accuracy_log,
      predefined, previous, updates)
  end

  def self.plan_encoding(codes : Array(Int32), max_symbol : Int32,
                         max_accuracy_log : Int32, predefined : DecodeTable,
                         previous : DecodeTable?, updates : Slice(UInt32)) : EncodePlan
    plan_encoding(Slice.new(codes.to_unsafe, codes.size), max_symbol, max_accuracy_log,
      predefined, previous, updates)
  end

  # Frequency-based planner for the fused encoder path. It selects a
  # table using the exact-cost candidate set (repeat/predefined/custom
  # at the ideal and maximum accuracy logs, evaluated with the
  # cross-entropy model available from frequencies alone). Ties prefer
  # repeat, then predefined, then custom; there is no slack shortcut.
  # The returned `PlanChoice` is shape-only: the fused writer re-derives
  # backward-encoded states and updates live with `FastFse`. Callers
  # needing state/updates must use `plan_encoding`, not this planner.
  def self.plan_for_encoder(n : Int32, max_symbol : Int32, max_accuracy_log : Int32,
                            previous : DecodeTable?, frequencies : Slice(Int32)) : PlanChoice?
    plan_for_encoder(n, max_symbol, max_accuracy_log, previous, frequencies,
      predefined_table_for(max_symbol))
  end

  def self.plan_for_encoder(n : Int32, max_symbol : Int32, max_accuracy_log : Int32,
                            previous : DecodeTable?, frequencies : Slice(Int32),
                            predefined : DecodeTable?) : PlanChoice?
    plan_for_encoder_impl(n, max_symbol, max_accuracy_log, predefined, previous, frequencies)
  end

  def self.plan_for_encoder(n : Int32, max_symbol : Int32, max_accuracy_log : Int32,
                            predefined : DecodeTable?, previous : DecodeTable?,
                            frequencies : Slice(Int32)) : PlanChoice?
    plan_for_encoder_impl(n, max_symbol, max_accuracy_log, predefined, previous, frequencies)
  end

  private def self.predefined_table_for(max_symbol : Int32) : DecodeTable?
    case max_symbol
    when 35 then DecodeTable.predefined_literals_length
    when 31 then DecodeTable.predefined_offset
    when 52 then DecodeTable.predefined_match_length
    end
  end

  private def self.plan_for_encoder_impl(n : Int32, max_symbol : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                         max_accuracy_log : Int32,
                                         predefined : DecodeTable?,
                                         previous : DecodeTable?,
                                         frequencies : Slice(Int32)) : PlanChoice?
    return if n <= 0
    return if max_symbol < 0 || max_accuracy_log < 5 || max_accuracy_log > 15
    distinct = 0
    first_symbol = -1
    ideal = 0.0
    total = n.to_f64
    limit = Math.min(max_symbol, frequencies.size - 1)
    freq_array = Array(Int32).new(max_symbol + 1, 0)
    i = 0
    while i <= limit
      f = frequencies[i]
      return if f < 0
      freq_array[i] = f
      if f > 0
        distinct += 1
        first_symbol = i if first_symbol < 0
        ideal += f.to_f64 * Math.log2(total / f.to_f64)
      end
      i += 1
    end
    return if distinct == 0
    if distinct == 1
      table = DecodeTable.rle(first_symbol)
      return PlanChoice.new(MODE_RLE, table, nil, first_symbol, 8 + table.accuracy_log)
    end
    freq_view = Slice.new(freq_array.to_unsafe, freq_array.size)
    best : PlanChoice? = nil
    if prev = previous
      codec = EncodeCodec.for(prev)
      if codec.direct? && codec.supports?(freq_view, max_symbol)
        cost = prev.accuracy_log + codec.cross_entropy_bits(freq_view, max_symbol).ceil.to_i32
        best = pick_candidate(best, PlanChoice.new(MODE_REPEAT, prev, nil, nil, cost))
      end
    end
    if pre = predefined
      codec = EncodeCodec.for(pre)
      if codec.direct? && codec.supports?(freq_view, max_symbol)
        cost = pre.accuracy_log + codec.cross_entropy_bits(freq_view, max_symbol).ceil.to_i32
        best = pick_candidate(best, PlanChoice.new(MODE_PREDEFINED, pre, nil, nil, cost))
      end
    end
    if current = best
      if current.cost_bits.to_f64 <= ideal + MIN_CUSTOM_COST_BITS
        return current
      end
    end
    # Evaluate the custom table at the same accuracy logs the exact
    # planner tries (ideal log for the stream length plus the maximum)
    # and cost every candidate with the same model: no early repeat
    # shortcut and no zero-frequency boost spending current-block bits.
    # Only the winning custom candidate is materialized as a decode
    # table; losing candidates are costed from their normalized counts.
    best_fse_cost : Int32? = nil
    best_fse_norm : Array(Int32)? = nil
    best_fse_desc : Bytes? = nil
    best_fse_log = 0
    accuracy_logs(n, max_accuracy_log).each do |accuracy_log|
      normalized = build_normalized(freq_array, accuracy_log, max_accuracy_log)
      next unless normalized
      description = write_table_description(normalized, accuracy_log)
      cross = 0.0
      supported = true
      j = 0
      while j <= limit
        f = freq_view[j]
        if f > 0
          count = j < normalized.size ? normalized[j] : 0
          if count == 0
            supported = false
            break
          end
          count = 1 if count < 0
          cross += f.to_f64 * (accuracy_log.to_f64 - Math.log2(count.to_f64))
        end
        j += 1
      end
      next unless supported
      cost = description.size * 8 + accuracy_log + cross.ceil.to_i32
      better = best_fse_cost ? cost < best_fse_cost : true
      if better
        if current_best = best
          better = cost < current_best.cost_bits
        end
      end
      if better
        best_fse_cost = cost
        best_fse_norm = normalized
        best_fse_desc = description
        best_fse_log = accuracy_log
      end
    end
    if fse_cost = best_fse_cost
      if normalized = best_fse_norm
        table = DecodeTable.from_normalized(normalized, best_fse_log)
        codec = EncodeCodec.for(table)
        if codec.direct? && codec.supports?(freq_view, max_symbol)
          return PlanChoice.new(MODE_FSE, table, best_fse_desc, nil, fse_cost)
        end
      end
    end
    best
  rescue ArgumentError
    nil
  rescue CorruptionError
    nil
  end

  private def self.single_symbol_plan(codes : Slice(Int32), max_symbol : Int32,
                                      predefined : DecodeTable,
                                      previous : DecodeTable?,
                                      updates : Slice(UInt32)) : EncodePlan?
    return unless codes.size == 1
    symbol = codes[0]
    return unless symbol >= 0 && symbol <= max_symbol
    if prev = previous
      begin
        prev_codec = EncodeCodec.for(prev)
        prev_state, _ = prev_codec.encode_into(codes, updates)
        if prev.accuracy_log <= predefined.accuracy_log
          return EncodePlan.new(MODE_REPEAT, prev, nil, nil, prev_state,
            Slice(UInt32).empty, prev.accuracy_log)
        end
      rescue ArgumentError
      end
    end
    begin
      codec = EncodeCodec.for(predefined)
      initial_state, _ = codec.encode_into(codes, updates)
      EncodePlan.new(MODE_PREDEFINED, predefined, nil, nil, initial_state,
        Slice(UInt32).empty, predefined.accuracy_log)
    rescue ArgumentError
      nil
    end
  end

  def self.plan_encoding(codes : Slice(Int32), max_symbol : Int32,
                         max_accuracy_log : Int32, predefined : DecodeTable,
                         previous : DecodeTable?, updates : Slice(UInt32),
                         frequencies : Slice(Int32)? = nil) : EncodePlan
    raise ArgumentError.new("cannot plan encoding for empty symbol stream") if codes.empty?
    if updates.size < codes.size - 1
      raise ArgumentError.new("FSE update buffer too small: need #{codes.size - 1}, got #{updates.size}")
    end
    if plan = single_symbol_plan(codes, max_symbol, predefined, previous, updates)
      return plan
    end
    if codes.size >= LARGE_STREAM_THRESHOLD
      if plan = fast_plan_for_large_stream(codes, max_symbol, max_accuracy_log,
           predefined, previous, updates, frequencies)
        return plan
      end
    end

    best : PlanChoice? = nil
    if prev = previous
      best = pick_candidate(best, evaluate_candidate(codes, MODE_REPEAT, prev, 0, nil, nil))
    end
    if codes.all? { |code| code == codes[0] }
      symbol = codes[0]
      if symbol >= 0 && symbol <= max_symbol
        table = DecodeTable.rle(symbol)
        best = pick_candidate(best, evaluate_candidate(codes, MODE_RLE, table, 8, nil, symbol))
      end
    end
    best = pick_candidate(best, evaluate_candidate(codes, MODE_PREDEFINED, predefined, 0, nil, nil))
    best = pick_candidate(best, custom_candidate(codes, max_symbol, max_accuracy_log))
    chosen = best || raise(ArgumentError.new("no FSE table can encode the symbol stream"))
    codec = EncodeCodec.for(chosen.table)
    initial_state, _ = codec.encode_into(codes, updates)
    EncodePlan.new(chosen.mode, chosen.table, chosen.description, chosen.rle_symbol,
      initial_state, updates[0, codes.size - 1], chosen.cost_bits)
  end

  # Fills *updates* with the zero updates an RLE table produces for an
  # all-*symbol* stream, raising exactly the `ArgumentError`s
  # `EncodeCodec#encode_into` would raise when the stream contains any
  # other code.
  private def self.fill_rle_updates(codes : Slice(Int32), symbol : Int32,
                                    updates : Slice(UInt32)) : Nil
    n = codes.size
    if updates.size < n - 1
      raise ArgumentError.new("FSE update buffer too small: need #{n - 1}, got #{updates.size}")
    end
    codes_ptr = codes.to_unsafe
    i = 0
    bad = 0
    while i < n
      bad |= codes_ptr[i] ^ symbol
      i += 1
    end
    if bad != 0
      rle_code_error(codes_ptr[n - 1], symbol)
      j = n - 2
      while j >= 0
        rle_code_error(codes_ptr[j], symbol)
        j -= 1
      end
    end
    updates.to_unsafe.clear(n - 1) if n > 1
    nil
  end

  private def self.rle_code_error(code : Int32, symbol : Int32) : Nil
    return if code == symbol
    if code < 0 || code > symbol
      raise ArgumentError.new("symbol #{code} outside FSE table")
    end
    raise ArgumentError.new("symbol #{code} absent from FSE table")
  end

  private def self.pick_candidate(current : PlanChoice?,
                                  candidate : PlanChoice?) : PlanChoice?
    return current unless candidate
    return candidate unless current
    candidate.cost_bits < current.cost_bits ? candidate : current
  end

  private def self.accuracy_logs(count : Int32, max_accuracy_log : Int32) : Array(Int32)
    ideal = 0
    while (1 << ideal) < count
      ideal += 1
    end
    ideal = 5 if ideal < 5
    ideal = max_accuracy_log if ideal > max_accuracy_log
    ideal == max_accuracy_log ? [ideal] : [ideal, max_accuracy_log]
  end

  private def self.stream_frequencies(codes : Slice(Int32), max_symbol : Int32,
                                      provided : Slice(Int32)?) : {Array(Int32), Int32}?
    frequencies = Array(Int32).new(max_symbol + 1, 0)
    distinct = 0
    if provided
      j = 0
      while j <= max_symbol && j < provided.size
        f = provided[j]
        frequencies[j] = f
        distinct += 1 if f > 0
        j += 1
      end
    else
      codes.each do |code|
        return if code < 0 || code > max_symbol
        frequencies[code] += 1
        distinct += 1 if frequencies[code] == 1
      end
    end
    {frequencies, distinct}
  end

  private def self.fast_plan_for_large_stream(codes : Slice(Int32), max_symbol : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                              max_accuracy_log : Int32,
                                              predefined : DecodeTable,
                                              previous : DecodeTable?,
                                              updates : Slice(UInt32),
                                              provided : Slice(Int32)?) : EncodePlan?
    if updates.size < codes.size - 1
      raise ArgumentError.new("FSE update buffer too small: need #{codes.size - 1}, got #{updates.size}")
    end
    frequencies, distinct = stream_frequencies(codes, max_symbol, provided) ||
                            return
    if distinct == 1
      first = codes[0]
      table = DecodeTable.rle(first)
      # An all-equal stream on an RLE table encodes to initial state 0
      # with every update `{0, 0}`; fill the slice directly instead of
      # walking it, after verifying the codes against the RLE symbol
      # exactly like `encode_into` would (error order and messages
      # included -- reachable only when caller-supplied frequencies
      # disagree with the stream).
      fill_rle_updates(codes, first, updates)
      rle_best = PlanChoice.new(MODE_RLE, table, nil, first, 8 + table.accuracy_log)
      if prev = previous
        if candidate = evaluate_candidate(codes, MODE_REPEAT, prev, 0, nil, nil)
          rle_best = pick_candidate(candidate, rle_best)
        end
      end
      if candidate = evaluate_candidate(codes, MODE_PREDEFINED, predefined, 0, nil, nil)
        rle_best = pick_candidate(rle_best, candidate)
      end
      if rle_best.mode == MODE_RLE
        return EncodePlan.new(MODE_RLE, table, nil, first, 0,
          updates[0, codes.size - 1], rle_best.cost_bits)
      end
      state, _ = EncodeCodec.for(rle_best.table).encode_into(codes, updates)
      return EncodePlan.new(rle_best.mode, rle_best.table, nil, nil, state,
        updates[0, codes.size - 1], rle_best.cost_bits)
    end
    return if distinct < 2
    best : PlanChoice? = nil
    if prev = previous
      if candidate = evaluate_candidate(codes, MODE_REPEAT, prev, 0, nil, nil)
        best = pick_candidate(best, candidate)
      end
    end
    best = pick_candidate(best, evaluate_candidate(codes, MODE_PREDEFINED, predefined, 0, nil, nil))
    # Exact custom candidates across the same accuracy logs the
    # generic path uses. The update buffer is not touched until the
    # winning table is re-encoded below.
    accuracy_logs(codes.size, max_accuracy_log).each do |accuracy_log|
      candidate = custom_candidate_at_log(codes, frequencies, accuracy_log,
        max_symbol, max_accuracy_log)
      best = pick_candidate(best, candidate)
    end
    chosen = best || return
    if chosen.mode == MODE_FSE
      codec = EncodeCodec.for(chosen.table)
      state, _ = codec.encode_into(codes, updates)
      return EncodePlan.new(MODE_FSE, chosen.table, chosen.description, nil, state,
        updates[0, codes.size - 1], chosen.cost_bits)
    end
    state, _ = EncodeCodec.for(chosen.table).encode_into(codes, updates)
    EncodePlan.new(chosen.mode, chosen.table, nil, nil, state,
      updates[0, codes.size - 1], chosen.cost_bits)
  rescue ArgumentError
    nil
  rescue CorruptionError
    nil
  end

  private def self.evaluate_candidate(codes : Slice(Int32), mode : Int32, table : DecodeTable,
                                      header_bits : Int32, description : Bytes?,
                                      rle_symbol : Int32?) : PlanChoice?
    codec = EncodeCodec.for(table)
    update_bits = codec.cost_without_updates(codes)
    cost = header_bits + table.accuracy_log + update_bits
    PlanChoice.new(mode, table, description, rle_symbol, cost)
  rescue ArgumentError
    nil
  end

  private def self.custom_candidate(codes : Slice(Int32), max_symbol : Int32,
                                    max_accuracy_log : Int32) : PlanChoice?
    frequencies = Array(Int32).new(max_symbol + 1, 0)
    distinct = 0
    codes.each do |code|
      return if code < 0 || code > max_symbol
      frequencies[code] += 1
      distinct += 1 if frequencies[code] == 1
    end
    return if distinct < 2
    best : PlanChoice? = nil
    accuracy_logs(codes.size, max_accuracy_log).each do |accuracy_log|
      candidate = custom_candidate_at_log(codes, frequencies, accuracy_log, max_symbol, max_accuracy_log)
      best = pick_candidate(best, candidate)
    end
    best
  end

  private def self.custom_candidate_at_log(codes : Slice(Int32), frequencies : Array(Int32),
                                           accuracy_log : Int32, max_symbol : Int32,
                                           max_accuracy_log : Int32) : PlanChoice?
    normalized = build_normalized(frequencies, accuracy_log, max_accuracy_log)
    return unless normalized
    description = write_table_description(normalized, accuracy_log)
    table = DecodeTable.from_normalized(normalized, accuracy_log)
    evaluate_candidate(codes, MODE_FSE, table, description.size * 8, description, nil)
  rescue CorruptionError
    nil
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

  def self.read_table_description_into(data : Bytes, max_symbol : Int32,
                                       max_accuracy_log : Int32,
                                       entries_buf : Slice(Entry),
                                       symbol_buf : Slice(Int32),
                                       next_buf : Slice(Int32)) : {DecodeTable, Int32}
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

    table = DecodeTable.from_normalized_into(parsed[:counts].to_unsafe, parsed[:charnum],
      accuracy_log, entries_buf, symbol_buf, next_buf)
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

  # --- Encoder-side helpers --------------------------------------
  #
  private def self.validated_total(frequencies : Array(Int32)) : Int64?
    total = 0_i64
    frequencies.each do |freq|
      return if freq < 0
      total += freq.to_i64
    end
    return if total == 0_i64
    total
  end

  private def self.valid_normalized_sum?(normalized : Array(Int32), size : Int32) : Bool
    sum = 0
    normalized.each do |count|
      return false if count < -1
      sum += count == -1 ? 1 : count
    end
    sum == size
  end

  private def self.initial_counts(frequencies : Array(Int32), size : Int32, total : Int64)
    normalized = Array(Int32).new(frequencies.size, 0)
    remainders = Array(Int64).new(frequencies.size, 0_i64)
    occupied = 0
    max_symbol = -1
    frequencies.each_with_index do |freq, symbol|
      next if freq == 0
      max_symbol = symbol
      scaled = freq.to_i64 * size
      if scaled < total
        normalized[symbol] = -1
        occupied += 1
      else
        normalized[symbol] = (scaled // total).to_i32
        remainders[symbol] = scaled % total
        occupied += normalized[symbol]
      end
    end
    {normalized, remainders, occupied, max_symbol}
  end

  private def self.distribute_residual(normalized : Array(Int32),
                                       remainders : Array(Int64), residual : Int32) : Bool
    if residual > 0
      add_residual(normalized, remainders, residual)
    elsif residual < 0
      remove_residual(normalized, remainders, residual)
    else
      true
    end
  end

  private def self.add_residual(normalized : Array(Int32),
                                remainders : Array(Int64), residual : Int32) : Bool
    order = Array(Int32).new(normalized.size)
    candidate = 0
    while candidate < normalized.size
      order << candidate if normalized[candidate] > 0
      candidate += 1
    end
    order.sort_by! { |sym| {-remainders[sym], sym} }
    return false if order.empty?
    left = residual
    i = 0
    while left > 0
      normalized[order[i % order.size]] += 1
      left -= 1
      i += 1
    end
    true
  end

  private def self.remove_residual(normalized : Array(Int32),
                                   remainders : Array(Int64), residual : Int32) : Bool
    order = Array(Int32).new(normalized.size)
    candidate = 0
    while candidate < normalized.size
      order << candidate if normalized[candidate] > 1
      candidate += 1
    end
    order.sort_by! { |sym| {remainders[sym], -sym} }
    left = residual
    i = 0
    while left < 0
      return false if order.empty?
      sym = order[i % order.size]
      if normalized[sym] > 1
        normalized[sym] -= 1
        left += 1
      end
      i += 1
      return false if i > 4 * normalized.size + 4
    end
    true
  end

  # Builds normalized counts for *frequencies* (one entry per symbol
  # value, zeros allowed) at the requested *accuracy_log*, following
  # RFC 8878 section 3.1.1 (FSE table description) and 4.2.1:
  # prob = freq / total, count = round(prob * 2^log); symbols whose
  # probability is below 1/2^log get the special count -1 (they still
  # occupy one state), and the residual is distributed to the largest
  # remainders so the counts sum (with -1 counting as 1) to 2^log.
  # Returns nil when a valid table cannot be built (empty input,
  # a single distinct symbol, accuracy log out of range, or at least
  # two distinct symbols but fewer states than distinct symbols).
  def self.build_normalized(frequencies : Array(Int32), accuracy_log : Int32,
                            max_accuracy_log : Int32 = 9) : Array(Int32)?
    return if frequencies.empty?
    return if accuracy_log < 5 || accuracy_log > max_accuracy_log || accuracy_log > 15
    total = validated_total(frequencies)
    return unless total
    size = 1 << accuracy_log
    distinct = frequencies.count { |freq| freq > 0 }
    return if distinct < 2
    return if distinct > size

    normalized, remainders, occupied, max_symbol =
      initial_counts(frequencies, size, total)
    return if max_symbol < 0
    # Accuracy log must be able to represent the largest symbol:
    # RFC requires 2^log > max_symbol-ish; the description reader
    # derives counts only up to max_symbol+1 entries, and zstd
    # requires accuracy_log >= ceil(log2(max_symbol+1)) is not
    # needed -- any log with size >= distinct works for the
    # decoder. Keep the table trimmed to the last used symbol.
    normalized = normalized[0, max_symbol + 1]
    remainders = remainders[0, max_symbol + 1]

    return unless distribute_residual(normalized, remainders, size - occupied)
    return unless valid_normalized_sum?(normalized, size)
    normalized
  end

  # Writes the FSE table description for *normalized* counts at
  # *accuracy_log* in exactly the format `read_table_description`
  # parses (RFC 8878 3.1.1/4.2.1): 4 bits little-endian accuracy log
  # minus 5, then per-symbol counts with the variable-width scheme:
  # with remaining R (initially 2^log + 1) and threshold T = highest
  # power of two <= R... the reader uses nb_bits = log+1 initially
  # then nb_bits = highbit(remaining)+1 with threshold = 1 <<
  # (nb_bits - 1) once remaining < 2^log. A count c is written as
  # value c+1: if that needs only nb_bits-1 bits and is below the
  # "max" cut-over it is written in nb_bits-1 bits, otherwise in
  # nb_bits bits (values >= threshold subtract max). Zero runs
  # following a zero count are written as 2-bit repeat flags.
  # Raises ArgumentError on invalid input.
  def self.write_table_description(normalized : Array(Int32), accuracy_log : Int32) : Bytes
    validate_normalized!(normalized, accuracy_log)
    writer = BitWriter.new
    writer.write_bits((accuracy_log - 5).to_u64, 4)
    remaining = (1 << accuracy_log) + 1
    threshold = 1 << accuracy_log
    nb_bits = accuracy_log + 1
    index = 0
    while index < normalized.size
      count = normalized[index]
      if count == 0
        # Count the zero run starting here, then emit the first zero
        # as a count and the rest via repeat flags -- but the reader
        # only processes repeat flags *after* a zero count, so emit
        # this zero as a normal count first.
        run = 0
        while index + run < normalized.size && normalized[index + run] == 0
          run += 1
        end
        write_count(writer, 0, remaining, threshold, nb_bits)
        remaining -= 0
        index += 1
        run -= 1
        # The reader always parses 2-bit repeat flags after a zero
        # count (when symbols remain), even when no *additional*
        # zeros follow: flag 0 terminates the run.
        if index < normalized.size
          repeats_left = run
          loop do
            if repeats_left >= 3
              writer.write_bits(3_u64, 2)
              repeats_left -= 3
            else
              writer.write_bits(repeats_left.to_u64, 2)
              break
            end
          end
          index += run
        end
      else
        write_count(writer, count, remaining, threshold, nb_bits)
        remaining -= count.abs
        index += 1
      end
      if remaining < threshold
        break if remaining <= 1
        nb_bits = highbit(remaining) + 1
        threshold = 1 << (nb_bits - 1)
      end
      # The reader stops as soon as remaining reaches 1; trailing
      # zero counts are never read.
      break if remaining == 1
    end
    written = writer.bits_written
    finished = writer.finish
    # Table descriptions are forward bitstreams without the
    # backward-stream sentinel bit: when the bit count is a
    # multiple of 8 the sentinel occupies a whole extra byte,
    # which the reader's consumed-byte count excludes -- drop it.
    if written > 0 && (written % 8) == 0
      finished[0, finished.size - 1].dup
    else
      finished
    end
  end

  def self.validate_normalized!(normalized : Array(Int32), accuracy_log : Int32) : Nil
    raise ArgumentError.new("invalid FSE accuracy log") if accuracy_log < 5 || accuracy_log > 15
    raise ArgumentError.new("empty FSE distribution") if normalized.empty?
    size = 1 << accuracy_log
    total = 0
    last_nonzero = -1
    nonzero = 0
    normalized.each_with_index do |count, i|
      raise ArgumentError.new("invalid FSE normalized count") if count < -1
      total += count == -1 ? 1 : count
      if count != 0
        last_nonzero = i
        nonzero += 1
      end
    end
    raise ArgumentError.new("FSE distribution sum mismatch") unless total == size
    raise ArgumentError.new("FSE distribution has no nonzero symbol") if last_nonzero < 0
    raise ArgumentError.new("FSE distribution must have at least two symbols") if nonzero < 2
    nil
  end

  private def self.write_count(writer : BitWriter, count : Int32, remaining : Int32,
                               threshold : Int32, nb_bits : Int32) : Nil
    max = (2 * threshold - 1) - remaining
    value = count + 1
    if value < max
      writer.write_bits(value.to_u64, nb_bits - 1)
    else
      raw = value
      raw += max if raw >= threshold
      writer.write_bits(raw.to_u64, nb_bits)
    end
    nil
  end
end
