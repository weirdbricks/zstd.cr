module Zstd::Huffman
  MAX_BITS            = 11
  MAX_DICTIONARY_BITS = 12

  def self.valid_entry_bits?(nb_bits : Int32, max_bits : Int32) : Bool
    nb_bits > 0 && nb_bits <= max_bits
  end

  struct DecodeEntry
    getter symbol : UInt8
    getter nb_bits : Int32

    def initialize(@symbol, @nb_bits)
    end
  end

  class DecodeTable
    LITTLE_ENDIAN = BitReader::LITTLE_ENDIAN

    getter max_bits : Int32
    getter entries : Array(DecodeEntry)

    @packed : Array(UInt32)

    def initialize(@max_bits, @entries)
      max_bits = @max_bits
      packed = Array(UInt32).new(@entries.size) do |i|
        entry = @entries[i]
        unless Zstd::Huffman.valid_entry_bits?(entry.nb_bits, max_bits)
          raise CorruptionError.new("invalid Huffman table entry")
        end
        (entry.nb_bits.to_u32 << 8) | entry.symbol.to_u32
      end
      @packed = packed
    end

    def decode_stream(data : Bytes, expected_size : Int32) : Bytes
      raise CorruptionError.new("negative Huffman output size") if expected_size < 0
      result = Bytes.new(expected_size)
      decode_stream_into(data, result.to_unsafe, 0, expected_size)
      result
    end

    def decode_stream_into(data : Bytes, dest : Pointer(UInt8), out_offset : Int32,
                           expected_size : Int32) : Nil
      raise CorruptionError.new("negative Huffman output size") if expected_size < 0
      raise CorruptionError.new("empty bitstream") if data.empty?
      data_size = data.size
      last = data[data_size - 1]
      raise CorruptionError.new("bitstream end marker missing") if last == 0_u8
      cursor = (data_size - 1) * 8 + (last.bit_length - 1)
      ptr = data.to_unsafe
      packed_ptr = @packed.to_unsafe
      max_bits = @max_bits
      mask = (1_u32 << max_bits) - 1_u32
      overread = false
      i = 0
      while i < expected_size
        start = cursor - max_bits
        if LITTLE_ENDIAN && start >= 0
          byte_index = start >> 3
          if byte_index + 8 <= data_size
            word = (ptr + byte_index).as(UInt64*)[0]
            index = ((word >> (start & 7)) & mask).to_u32
            entry = packed_ptr[index]
            nb_bits = (entry >> 8).to_i32
            dest[out_offset + i] = (entry & 0xFF_u32).to_u8
            cursor -= nb_bits
            if cursor < 0
              overread = true
              cursor = 0
            end
            i += 1
            next
          end
        end
        symbol, _, cursor, overread = decode_slow_step(ptr, data_size, cursor,
          max_bits, mask, packed_ptr, overread)
        dest[out_offset + i] = symbol
        i += 1
      end
      if cursor != 0 || overread
        raise CorruptionError.new("corrupt Huffman bitstream")
      end
      nil
    end

    @[AlwaysInline]
    private def decode_slow_step(ptr : Pointer(UInt8), data_size : Int32, cursor : Int32,
                                 max_bits : Int32, mask : UInt32,
                                 packed_ptr : Pointer(UInt32),
                                 overread : Bool) : {UInt8, Int32, Int32, Bool}
      index = peek_index_slow(ptr, data_size, cursor, max_bits, mask)
      entry = packed_ptr[index]
      nb_bits = (entry >> 8).to_i32
      symbol = (entry & 0xFF_u32).to_u8
      if nb_bits > cursor
        overread = true
        cursor = 0
      else
        cursor -= nb_bits
      end
      {symbol, nb_bits, cursor, overread}
    end

    @[AlwaysInline]
    private def peek_index_slow(ptr : Pointer(UInt8), data_size : Int32, cursor : Int32,
                                max_bits : Int32, mask : UInt32) : UInt32
      if cursor >= max_bits
        start = cursor - max_bits
        byte_index = start >> 3
        bit_offset = start & 7
        word = 0_u64
        k = 0
        while k < 3 && byte_index + k < data_size
          word |= ptr[byte_index + k].to_u64 << (8 * k)
          k += 1
        end
        ((word >> bit_offset) & mask).to_u32
      else
        raw = 0_u64
        if cursor > 0
          bytes = (cursor + 7) >> 3
          k = 0
          while k < bytes && k < data_size
            raw |= ptr[k].to_u64 << (8 * k)
            k += 1
          end
          raw &= (1_u64 << cursor) - 1_u64
        end
        (raw << (max_bits - cursor)).to_u32
      end
    end
  end

  class EncodeTable
    getter max_bits : Int32
    getter lengths : Array(Int32)
    getter codes : Array(UInt32)
    getter weights : Array(Int32)
    getter last_symbol : Int32
    getter? fse_tree : Bool

    @tree_description_bytes : Bytes

    private def initialize(@max_bits, @lengths, @codes, @weights, @last_symbol, @tree_description_bytes, @fse_tree)
    end

    def self.build(data : Bytes, best_size : Int32? = nil) : EncodeTable?
      return if data.empty?
      freqs = Array(Int32).new(256, 0)
      data_ptr = data.to_unsafe
      freqs_ptr = freqs.to_unsafe
      i = 0
      size = data.size
      while i < size
        freqs_ptr[data_ptr[i]] += 1
        i += 1
      end
      last_symbol = -1
      nonzero = 0
      256.times do |symbol|
        next if freqs[symbol] == 0
        last_symbol = symbol
        nonzero += 1
      end
      return if nonzero < 2
      if limit = best_size
        return if exceeds_size_limit_before_lengths?(freqs, last_symbol, size, limit)
      end
      lengths = limited_lengths(freqs, last_symbol, MAX_BITS)
      lengths = lengths_with_uniform_perturbation(lengths, last_symbol)
      return unless lengths
      max_bits = lengths.max
      return unless Zstd::Huffman.valid_entry_bits?(max_bits, MAX_BITS)
      if limit = best_size
        return if exceeds_size_limit_after_lengths?(freqs, last_symbol, lengths, size, limit)
      end
      weights = weights_for_lengths(lengths, max_bits)
      codes = assign_codes(weights, max_bits)
      tree, fse_tree = build_tree_description(weights, last_symbol)
      return unless tree
      new(max_bits, lengths, codes, weights, last_symbol, tree, fse_tree)
    end

    private def self.literal_section_overhead(size : Int32) : Int32
      size <= 1023 ? 4 : 11
    end

    private def self.exceeds_size_limit_before_lengths?(freqs : Array(Int32),
                                                        last_symbol : Int32, size : Int32,
                                                        limit : Int32) : Bool
      freqs_ptr = freqs.to_unsafe
      total = size.to_f64
      entropy_bits = 0.0
      sym = 0
      while sym < 256
        f = freqs_ptr[sym]
        if f > 0
          entropy_bits -= f.to_f64 * Math.log2(f.to_f64 / total)
        end
        sym += 1
      end
      threshold_bits = (limit - literal_section_overhead(size)).to_f64 * 8.0
      return true if entropy_bits >= threshold_bits + 1.0
      return true if threshold_bits <= 0.0
      unlimited_huffman_cost(freqs, last_symbol) >= threshold_bits.to_i64
    end

    private def self.exceeds_size_limit_after_lengths?(freqs : Array(Int32),
                                                       last_symbol : Int32,
                                                       lengths : Array(Int32),
                                                       size : Int32, limit : Int32) : Bool
      freqs_ptr = freqs.to_unsafe
      lengths_ptr = lengths.to_unsafe
      total_bits = 0_i64
      sym = 0
      while sym <= last_symbol
        freq = freqs_ptr[sym]
        total_bits += freq.to_i64 * lengths_ptr[sym] if freq > 0
        sym += 1
      end
      stream_min = ((total_bits + 7) >> 3).to_i32
      stream_min + literal_section_overhead(size) >= limit
    end

    # A listed-weight sequence with a single distinct value cannot be
    # terminated by the two-state FSE weight decoder (every state
    # read consumes 0 bits, so decoding never overreads). This
    # arises for a contiguous full alphabet above symbol 128 with
    # uniform lengths; perturb the lengths Kraft-neutrally so the
    # weights take several distinct values at negligible cost.
    private def self.lengths_with_uniform_perturbation(lengths : Array(Int32),
                                                       last_symbol : Int32) : Array(Int32)?
      return lengths if last_symbol <= 128
      weights = weights_for_lengths(lengths, lengths.max)
      return lengths unless listed_weights_uniform?(weights, last_symbol)
      perturb_uniform_lengths(lengths, last_symbol)
    end

    def tree_description : Bytes
      @tree_description_bytes.dup
    end

    # Exact encoded byte size of *data* under this table, including
    # the end-marker bit and rounding up to a whole byte.
    def stream_size(data : Bytes) : Int32
      data_ptr = data.to_unsafe
      lengths_ptr = @lengths.to_unsafe
      bits = 0
      i = 0
      size = data.size
      while i < size
        nb_bits = lengths_ptr[data_ptr[i]]
        raise CorruptionError.new("symbol absent from Huffman table") if nb_bits <= 0
        bits += nb_bits
        i += 1
      end
      (bits + 8) // 8
    end

    def encode_stream(data : Bytes) : Bytes
      encode_stream(data, stream_size(data))
    end

    # Encodes with a precomputed exact *encoded_size* (from
    # `stream_size`): the writer allocates the final-sized buffer once
    # and hands it over without the copy `finish` would make.
    def encode_stream(data : Bytes, encoded_size : Int32) : Bytes
      writer = BitWriter.new(encoded_size)
      data_ptr = data.to_unsafe
      lengths_ptr = @lengths.to_unsafe
      codes_ptr = @codes.to_unsafe
      i = data.size - 1
      while i >= 0
        symbol = data_ptr[i]
        nb_bits = lengths_ptr[symbol]
        raise CorruptionError.new("symbol absent from Huffman table") if nb_bits <= 0
        writer.write_bits_fast(codes_ptr[symbol].to_u64, nb_bits)
        i -= 1
      end
      writer.finish_slice
    end

    private def self.unlimited_huffman_cost(freqs : Array(Int32), last_symbol : Int32) : Int64
      leaves = Array(Int64).new
      i = 0
      while i <= last_symbol
        freq = freqs[i]
        leaves << freq.to_i64 if freq > 0
        i += 1
      end
      return 0_i64 if leaves.size < 2
      leaves.sort!
      n = leaves.size
      internal = Array(Int64).new(n - 1, 0_i64)
      li = 0
      pi = 0
      internal_count = 0
      cost = 0_i64
      (n - 1).times do
        a = if li < n && (pi >= internal_count || leaves[li] <= internal[pi])
              value = leaves[li]
              li += 1
              value
            else
              value = internal[pi]
              pi += 1
              value
            end
        b = if li < n && (pi >= internal_count || leaves[li] <= internal[pi])
              value = leaves[li]
              li += 1
              value
            else
              value = internal[pi]
              pi += 1
              value
            end
        merged = a + b
        internal[internal_count] = merged
        internal_count += 1
        cost += merged
      end
      cost
    end

    private def self.limited_lengths(freqs : Array(Int32), last_symbol : Int32,
                                     max_bits : Int32) : Array(Int32)
      leaves = Array({Int64, Int32}).new
      (0..last_symbol).each do |symbol|
        freq = freqs[symbol]
        leaves << {freq.to_i64, symbol} if freq > 0
      end
      leaves.sort_by! { |entry| {entry[0], entry[1]} }
      capacity = leaves.size * max_bits + 1
      weights = Array(Int64).new(capacity)
      symbols = Array(Int32).new(capacity)
      lefts = Array(Int32).new(capacity)
      rights = Array(Int32).new(capacity)
      leaves.each do |leaf|
        weights << leaf[0]
        symbols << leaf[1]
        lefts << -1
        rights << -1
      end
      current = Array(Int32).new(leaves.size) { |i| i }
      (max_bits - 1).times do
        current = package_merge_round(leaves, current, weights, symbols, lefts, rights)
      end
      needed = 2 * leaves.size - 2
      raise CorruptionError.new("cannot build length-limited Huffman tree") if current.size < needed
      lengths = Array(Int32).new(256, 0)
      stack = Array(Int32).new(2 * max_bits)
      current[0, needed].each do |root|
        stack << root
        while !stack.empty?
          node = stack.pop
          if symbols[node] >= 0
            lengths[symbols[node]] += 1
          else
            stack << lefts[node]
            stack << rights[node]
          end
        end
      end
      leaves.each do |leaf|
        symbol = leaf[1]
        if lengths[symbol] <= 0 || lengths[symbol] > max_bits
          raise CorruptionError.new("invalid length-limited Huffman tree")
        end
      end
      lengths
    end

    private def self.package_merge_round(leaves : Array({Int64, Int32}), current : Array(Int32),
                                         weights : Array(Int64), symbols : Array(Int32),
                                         lefts : Array(Int32), rights : Array(Int32)) : Array(Int32)
      packages = Array(Int32).new(current.size // 2)
      i = 0
      while i + 1 < current.size
        left = current[i]
        right = current[i + 1]
        weights << weights[left] + weights[right]
        symbols << -1
        lefts << left
        rights << right
        packages << weights.size - 1
        i += 2
      end
      merged = Array(Int32).new(leaves.size + packages.size)
      li = 0
      pi = 0
      while li < leaves.size || pi < packages.size
        if pi >= packages.size || (li < leaves.size && leaves[li][0] <= weights[packages[pi]])
          merged << li
          li += 1
        else
          merged << packages[pi]
          pi += 1
        end
      end
      merged
    end

    private def self.weights_for_lengths(lengths : Array(Int32), max_bits : Int32) : Array(Int32)
      weights = Array(Int32).new(256, 0)
      lengths.each_with_index do |len, symbol|
        weights[symbol] = len == 0 ? 0 : max_bits + 1 - len
      end
      weights
    end

    private def self.listed_weights_uniform?(weights : Array(Int32), last_symbol : Int32) : Bool
      return true if last_symbol < 2
      first = weights[0]
      return false if first == 0
      (0...last_symbol).each do |symbol|
        return false unless weights[symbol] == first
      end
      true
    end

    # Kraft-neutral perturbation for the uniform listed-weights case:
    # lengthen two symbols by one bit and shorten one symbol by one
    # bit (delta: -2 * 2^-(L+1) + 2^-L = 0), yielding three distinct
    # weights so the FSE weight stream can terminate. Returns nil
    # when shortening is impossible (all lengths <= 2 in the
    # candidate slots, e.g. the two-symbol alphabet -- such data
    # falls back to raw/RLE literal sections in the encoders).
    private def self.perturb_uniform_lengths(lengths : Array(Int32), last_symbol : Int32) : Array(Int32)?
      return if lengths[0] < 1
      shorts = [] of Int32
      symbol = 0
      while symbol <= last_symbol && shorts.size < 1
        shorts << symbol if lengths[symbol] > 2
        symbol += 1
      end
      short = shorts.first?
      return unless short
      # Prefer a short candidate distinct from the two lengthened
      # symbols, which are the first two symbols != short.
      lengthens = [] of Int32
      sym = 0
      while sym <= last_symbol && lengthens.size < 2
        lengthens << sym if sym != short
        sym += 1
      end
      return if lengthens.size < 2
      perturbed = lengths.dup
      perturbed[short] -= 1
      lengthens.each { |lengthen| perturbed[lengthen] += 1 }
      perturbed
    end

    # RFC 8878 section 4.2.1 tree descriptions. When the last used
    # symbol is <= 128 the direct form (header byte `127 + n` coding
    # `n` listed nibbles, the final weight implied) always suffices
    # and is chosen, matching prior encoder behaviour. For larger
    # alphabets the listed weights (symbols `0...last_symbol`, the
    # last symbol's weight left implied) are FSE-compressed with the
    # two-state interleaved scheme reversed from `decode_weights`:
    # a one-byte header holding the FSE payload size (< 128 because
    # the listed weights really compress), then the FSE table
    # description (`FSE.write_table_description` at accuracy log 6,
    # the log `parse_fse_table` requests as maximum), then a
    # backward bitstream whose first-read values are the two initial
    # states. Alternating the even/odd listed weights between the
    # two states wastes no bits: each encoder stream's trailing
    # update is flushed with the decoder's overread rule.
    private def self.build_tree_description(weights : Array(Int32), last_symbol : Int32) : {Bytes?, Bool}
      if last_symbol <= 128
        count = last_symbol
        result = Bytes.new(1 + (count + 1) // 2)
        result[0] = (127 + count).to_u8
        i = 0
        while i < count
          high = weights[i]
          low = i + 1 < count ? weights[i + 1] : 0
          result[1 + i // 2] = ((high << 4) | low).to_u8
          i += 2
        end
        return {result, false}
      end
      listed = weights[0, last_symbol]
      fse = encode_fse_weights(listed)
      return {nil, true} unless fse
      return {nil, true} if fse.size >= 127
      io = IO::Memory.new
      io.write_byte(fse.size.to_u8)
      io.write(fse)
      {io.to_slice.dup, true}
    rescue ArgumentError
      {nil, true}
    end

    private def self.encode_fse_weights(listed : Array(Int32)) : Bytes?
      prepared = prepare_fse_weight_table(listed)
      return unless prepared
      table, description = prepared
      encoded = encode_fse_weight_bitstream(table, listed)
      return unless encoded
      bitstream, _accuracy_log = encoded
      return unless verify_fse_weights(table, bitstream, listed)
      io = IO::Memory.new
      io.write(description)
      io.write(bitstream)
      io.to_slice.dup
    rescue ArgumentError
      nil
    end

    private def self.prepare_fse_weight_table(listed : Array(Int32)) : {FSE::DecodeTable, Bytes}?
      frequencies = Array(Int32).new(MAX_BITS + 1, 0)
      listed.each do |weight|
        return if weight < 0 || weight > MAX_BITS
        frequencies[weight] += 1
      end
      distinct = frequencies.count { |freq| freq > 0 }
      return if distinct < 2 || listed.size < 2
      normalized = FSE.build_normalized(frequencies, 6, 6)
      return unless normalized
      description = FSE.write_table_description(normalized, 6)
      table = FSE::DecodeTable.from_normalized(normalized, 6)
      begin
        parsed, consumed = FSE.read_table_description(description, MAX_BITS, 6)
      rescue CorruptionError
        return
      end
      return unless consumed == description.size && parsed.same_as?(table)
      {table, description}
    end

    # Decoder `decode_weights` alternates states s1, s2, s1, s2...
    # and reads each update *after* emitting that state's symbol,
    # so the read order is: s1 init, s2 init, upd(s1@0), upd(s2@0),
    # upd(s1@1), upd(s2@1), ... The encoder therefore interleaves
    # the two streams' updates pairwise; each stream's last symbol
    # needs no emitted update, since the decoder emits the final
    # symbol(s) after its overread check.
    private def self.encode_fse_weight_bitstream(table : FSE::DecodeTable,
                                                 listed : Array(Int32)) : {Bytes, Int32}?
      evens = [] of Int32
      odds = [] of Int32
      listed.each_with_index do |weight, idx|
        if idx.even?
          evens << weight
        else
          odds << weight
        end
      end
      return if odds.empty?
      codec = FSE::EncodeCodec.new(table)
      even_state, even_updates = codec.encode(evens)
      odd_state, odd_updates = codec.encode(odds)
      ops = Array({UInt64, Int32}).new
      ops << {even_state.to_u64, table.accuracy_log}
      ops << {odd_state.to_u64, table.accuracy_log}
      append_interleaved_updates(ops, even_updates, odd_updates)
      {write_backward_ops(ops), table.accuracy_log}
    rescue ArgumentError
      nil
    end

    private def self.append_interleaved_updates(ops : Array({UInt64, Int32}),
                                                even_updates : Array({Int32, Int32}),
                                                odd_updates : Array({Int32, Int32})) : Nil
      pairs = Math.max(even_updates.size, odd_updates.size)
      pairs.times do |i|
        if i < even_updates.size && even_updates[i][1] > 0
          ops << {even_updates[i][0].to_u64, even_updates[i][1]}
        end
        if i < odd_updates.size && odd_updates[i][1] > 0
          ops << {odd_updates[i][0].to_u64, odd_updates[i][1]}
        end
      end
      nil
    end

    private def self.write_backward_ops(ops : Array({UInt64, Int32})) : Bytes
      writer = BitWriter.new
      index = ops.size - 1
      while index >= 0
        value, bits = ops[index]
        writer.write_bits(value, bits) if bits > 0
        index -= 1
      end
      writer.finish
    end

    # Exact simulation of `Huffman.decode_weights` (the private
    # decoder used by `parse_fse_table`), so a candidate bitstream
    # is accepted only when the shipped decoder reproduces the
    # listed weights bit-for-bit.
    private def self.verify_fse_weights(table : FSE::DecodeTable, bitstream : Bytes,
                                        listed : Array(Int32)) : Bool
      decoded = simulate_fse_weight_decode(table, bitstream)
      !decoded.nil? && decoded == listed
    rescue CorruptionError
      false
    end

    private def self.simulate_fse_weight_decode(table : FSE::DecodeTable,
                                                bitstream : Bytes) : Array(Int32)?
      reader = BitReader.new(bitstream)
      accuracy_log = table.accuracy_log
      s1 = reader.read_bits(accuracy_log).to_i32
      return if reader.overread?
      s2 = reader.read_bits(accuracy_log).to_i32
      return if reader.overread?
      decoded = [] of Int32
      loop do
        step = weight_decode_step(table, reader, s1, s2, decoded)
        return if step.nil?
        s1, s2, done = step
        break if done
      end
      decoded
    end

    private def self.weight_decode_step(table : FSE::DecodeTable, reader : BitReader,
                                        s1_in : Int32, s2_in : Int32,
                                        decoded : Array(Int32)) : {Int32, Int32, Bool}?
      s1 = s1_in
      s2 = s2_in
      return unless emit_weight(table, s1, decoded)
      s1 = advance_weight_state(table, reader, s1)
      if reader.overread?
        return unless emit_weight(table, s2, decoded)
        return {s1, s2, true}
      end
      return unless emit_weight(table, s2, decoded)
      s2 = advance_weight_state(table, reader, s2)
      if reader.overread?
        return unless emit_weight(table, s1, decoded)
        return {s1, s2, true}
      end
      {s1, s2, false}
    end

    private def self.emit_weight(table : FSE::DecodeTable, state : Int32,
                                 decoded : Array(Int32)) : Bool
      return false if state < 0 || state >= table.entries.size || decoded.size >= 255
      decoded << table[state].symbol
      true
    end

    private def self.advance_weight_state(table : FSE::DecodeTable, reader : BitReader,
                                          state : Int32) : Int32
      entry = table[state]
      entry.baseline + reader.read_bits(entry.nb_bits).to_i32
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

  def self.build_table(weights : Array(Int32), max_bits : Int32 = MAX_BITS) : DecodeTable
    raise CorruptionError.new("invalid Huffman max bits") unless max_bits >= 1 && max_bits <= MAX_DICTIONARY_BITS
    raise CorruptionError.new("invalid Huffman weights") if weights.empty?
    raise CorruptionError.new("too many Huffman symbols") if weights.size > 256
    weight_total, nonzero, rank_one = weight_summary(weights, max_bits)
    raise CorruptionError.new("empty Huffman tree") if weight_total == 0
    if (weight_total & (weight_total - 1)) != 0
      return build_table(complete_weights(weights, max_bits), max_bits)
    end
    raise CorruptionError.new("invalid Huffman tree") if nonzero < 2
    table_log = highbit(weight_total)
    raise CorruptionError.new("Huffman tree too deep") if table_log > max_bits
    if rank_one < 2 || (rank_one & 1) != 0
      raise CorruptionError.new("invalid Huffman weight distribution")
    end
    entries = fill_decode_entries(weights, table_log)
    DecodeTable.new(table_log, entries)
  end

  def self.read_table(data : Bytes, offset : Int32 = 0,
                      max_bits : Int32 = MAX_BITS) : {DecodeTable, Int32}
    raise CorruptionError.new("invalid Huffman max bits") unless max_bits >= 1 && max_bits <= MAX_DICTIONARY_BITS
    if offset < 0 || offset >= data.size
      raise CorruptionError.new("truncated Huffman table description")
    end
    header = data[offset].to_i32
    if header >= 128
      parse_direct_table(data, offset, header, max_bits)
    else
      parse_fse_table(data, offset, header, max_bits)
    end
  end

  private def self.weight_summary(weights : Array(Int32),
                                  max_bits : Int32 = MAX_BITS) : {Int32, Int32, Int32}
    weight_total = 0
    nonzero = 0
    rank_one = 0
    weights.each do |weight|
      raise CorruptionError.new("invalid Huffman weight") if weight < 0 || weight > max_bits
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
                                      header : Int32, max_bits : Int32) : {DecodeTable, Int32}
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
      raise CorruptionError.new("invalid Huffman weight") if weight > max_bits
    end
    {build_table(complete_weights(listed, max_bits), max_bits), 1 + nbytes}
  end

  private def self.parse_fse_table(data : Bytes, offset : Int32,
                                   header : Int32, max_bits : Int32) : {DecodeTable, Int32}
    comp_size = header
    if comp_size == 0 || offset + 1 + comp_size > data.size
      raise CorruptionError.new("truncated Huffman table description")
    end
    fse_data = data[offset + 1, comp_size]
    # The weight FSE symbols are the weights themselves, so the tight
    # bound is maxTableLog (11 in frames, 12 in dictionaries), not the
    # full 8-bit symbol range.
    fse_table, hdr_bytes = FSE.read_table_description(fse_data, max_bits, 6)
    if hdr_bytes >= comp_size
      raise CorruptionError.new("truncated Huffman weight bitstream")
    end
    bitstream = fse_data[hdr_bytes, comp_size - hdr_bytes]
    listed = decode_weights(fse_table, bitstream)
    {build_table(complete_weights(listed, max_bits), max_bits), 1 + comp_size}
  end

  private def self.complete_weights(listed : Array(Int32),
                                    max_bits : Int32 = MAX_BITS) : Array(Int32)
    raise CorruptionError.new("empty Huffman weight list") if listed.empty?
    weight_total = 0
    listed.each do |weight|
      raise CorruptionError.new("invalid Huffman weight") if weight < 0 || weight > max_bits
      next if weight == 0
      weight_total += (1 << weight) >> 1
    end
    raise CorruptionError.new("empty Huffman tree") if weight_total == 0
    table_log = highbit(weight_total) + 1
    raise CorruptionError.new("Huffman tree too deep") if table_log > max_bits
    total = 1 << table_log
    rest = total - weight_total
    unless rest > 0 && (rest & (rest - 1)) == 0
      raise CorruptionError.new("invalid Huffman last weight")
    end
    last_weight = highbit(rest) + 1
    raise CorruptionError.new("invalid Huffman last weight") if last_weight > max_bits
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
