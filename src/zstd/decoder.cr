module Zstd
  class Decoder
    LL_BASE = [0_i64, 1_i64, 2_i64, 3_i64, 4_i64, 5_i64, 6_i64, 7_i64,
               8_i64, 9_i64, 10_i64, 11_i64, 12_i64, 13_i64, 14_i64, 15_i64,
               16_i64, 18_i64, 20_i64, 22_i64, 24_i64, 28_i64, 32_i64, 40_i64,
               48_i64, 64_i64, 128_i64, 256_i64, 512_i64, 1024_i64, 2048_i64,
               4096_i64, 8192_i64, 16384_i64, 32768_i64, 65536_i64]
    LL_BITS = [0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               1, 1, 1, 1, 2, 2, 3, 3,
               4, 6, 7, 8, 9, 10, 11, 12,
               13, 14, 15, 16]
    ML_BASE = [3_i64, 4_i64, 5_i64, 6_i64, 7_i64, 8_i64, 9_i64, 10_i64,
               11_i64, 12_i64, 13_i64, 14_i64, 15_i64, 16_i64, 17_i64, 18_i64,
               19_i64, 20_i64, 21_i64, 22_i64, 23_i64, 24_i64, 25_i64, 26_i64,
               27_i64, 28_i64, 29_i64, 30_i64, 31_i64, 32_i64, 33_i64, 34_i64,
               35_i64, 37_i64, 39_i64, 41_i64, 43_i64, 47_i64, 51_i64, 59_i64,
               67_i64, 83_i64, 99_i64, 131_i64, 259_i64, 515_i64, 1027_i64,
               2051_i64, 4099_i64, 8195_i64, 16387_i64, 32771_i64, 65539_i64]
    ML_BITS = [0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               1, 1, 1, 1, 2, 2, 3, 3,
               4, 4, 5, 7, 8, 9, 10, 11,
               12, 13, 14, 15, 16]

    private struct SequenceBitReader
      getter bits_remaining : Int32
      getter? overread : Bool

      @buffer : Bytes
      @data_size : Int32

      def initialize(bitstream : Bytes)
        raise CorruptionError.new("empty bitstream") if bitstream.empty?
        last = bitstream[bitstream.size - 1]
        raise CorruptionError.new("bitstream end marker missing") if last == 0_u8
        @bits_remaining = (bitstream.size - 1) * 8 + (last.bit_length - 1)
        @data_size = bitstream.size
        padded = Bytes.new(bitstream.size + 8)
        padded[0, bitstream.size].copy_from(bitstream)
        @buffer = padded
        @overread = false
      end

      @[AlwaysInline]
      def read_bits_fast(count : Int32) : UInt32
        return 0_u32 if count == 0
        cursor = @bits_remaining
        ptr = @buffer.to_unsafe
        if count <= cursor
          start = cursor - count
          word = (ptr + (start >> 3)).as(UInt64*)[0]
          value = ((word >> (start & 7)) & ((1_u64 << count) - 1_u64)).to_u32
          @bits_remaining = cursor - count
          value
        else
          available = cursor
          raw = 0_u64
          if available > 0
            bytes = (available + 7) >> 3
            k = 0
            while k < bytes && k < @data_size
              raw |= ptr[k].to_u64 << (8 * k)
              k += 1
            end
            raw &= (1_u64 << available) - 1_u64
          end
          value = (raw << (count - available)).to_u32
          @overread = true
          @bits_remaining = 0
          value
        end
      end

      @[AlwaysInline]
      def read_initial_states(ll_log : Int32, of_log : Int32,
                              ml_log : Int32) : {Int32, Int32, Int32}
        ll_state = read_bits_fast(ll_log).to_i32
        raise CorruptionError.new("sequence bitstream overread") if overread?
        of_state = read_bits_fast(of_log).to_i32
        raise CorruptionError.new("sequence bitstream overread") if overread?
        ml_state = read_bits_fast(ml_log).to_i32
        raise CorruptionError.new("sequence bitstream overread") if overread?
        {ll_state, of_state, ml_state}
      end
    end

    class FrameState
      getter dictionary : Bytes?
      getter block_max : UInt64
      getter budget : UInt64?
      getter fcs : UInt64?
      getter window_size : UInt64
      property huffman : Huffman::DecodeTable?
      property ll_table : FSE::DecodeTable?
      property of_table : FSE::DecodeTable?
      property ml_table : FSE::DecodeTable?
      property r1 : UInt64
      property r2 : UInt64
      property r3 : UInt64

      @buffer : Bytes
      @seed_size : Int32
      @size : Int32

      def initialize(@block_max : UInt64, @budget : UInt64?,
                     @fcs : UInt64?, @window_size : UInt64,
                     dictionary : Bytes? = nil,
                     dict_tables : Dictionary? = nil)
        seed = self.class.bounded_dictionary_tail(dictionary, @window_size)
        @seed_size = seed.size
        initial = @seed_size
        if fcs = @fcs
          reserve = fcs > 16_777_216_u64 ? 16_777_216 : fcs.to_i32
          initial += reserve
        end
        @buffer = Bytes.new(initial + 8)
        @buffer[0, @seed_size].copy_from(seed) if @seed_size > 0
        @size = @seed_size
        @dictionary = dictionary ? dictionary.dup : nil
        # Formatted dictionaries seed the initial entropy/repeat
        # state (RFC 8878 section 5): repeat-mode sequence tables
        # and treeless Huffman literals may reference these tables
        # in the first block, and the repeat offsets start here.
        @huffman = dict_tables.try(&.huffman_table)
        @ll_table = dict_tables.try(&.ll_table)
        @of_table = dict_tables.try(&.of_table)
        @ml_table = dict_tables.try(&.ml_table)
        repeats = dict_tables.try(&.repeat_offsets) || {1_u32, 4_u32, 8_u32}
        @r1 = repeats[0].to_u64
        @r2 = repeats[1].to_u64
        @r3 = repeats[2].to_u64
        @block_start = 0
      end

      def output : Bytes
        @buffer[@seed_size, @size - @seed_size]
      end

      def self.bounded_dictionary_tail(dictionary : Bytes?, window_size : UInt64) : Bytes
        return Bytes.empty unless dictionary
        return Bytes.empty if dictionary.empty?
        tail_size = window_size >= dictionary.size.to_u64 ? dictionary.size : window_size.to_i32
        return Bytes.empty if tail_size <= 0
        dictionary[dictionary.size - tail_size, tail_size]
      end

      @[AlwaysInline]
      def dictionary? : Bool
        dict = @dictionary
        !dict.nil? && !dict.empty?
      end

      @[AlwaysInline]
      def dictionary_size : UInt64
        dict = @dictionary
        dict ? dict.size.to_u64 : 0_u64
      end

      @[AlwaysInline]
      def decoded_in_frame : UInt64
        (@size - @seed_size).to_u64
      end

      # Bytes a match at the current position may reference: dictionary
      # bytes precede frame output on the same virtual timeline.
      @[AlwaysInline]
      def available_history_size : UInt64
        dictionary_size + decoded_in_frame
      end

      def history_byte_at(offset : Int32) : UInt8?
        return @buffer[@size - offset] if offset <= @size
        dict = @dictionary
        computed : UInt8? = nil
        return computed unless dict
        virtual_size = dict.size.to_u64 + decoded_in_frame
        return computed if offset.to_u64 > virtual_size
        dict_index = virtual_size - offset.to_u64
        return computed if dict_index >= dict.size.to_u64
        dict[dict_index.to_i32]
      end

      def start_block : Nil
        @block_start = @size - @seed_size
      end

      @[AlwaysInline]
      def check_additional(additional : Int64) : Nil
        new_frame_size = decoded_in_frame.to_i64 + additional
        if frame_size = @fcs
          if new_frame_size.to_u64 > frame_size
            raise CorruptionError.new("decoded data exceeds frame content size")
          end
        end
        if limit = @budget
          if new_frame_size.to_u64 > limit
            raise LimitError.new("decompressed size exceeds max_size")
          end
        end
        if new_frame_size - @block_start.to_i64 > @block_max.to_i64
          raise CorruptionError.new("block decompressed size exceeds block maximum")
        end
      end

      @[AlwaysInline]
      private def ensure_capacity(additional : Int32) : Nil
        needed = @size + additional + 8
        return if needed <= @buffer.size
        new_size = @buffer.size
        new_size = 256 if new_size == 0
        while new_size < needed
          new_size *= 2
        end
        resized = Bytes.new(new_size)
        @buffer[0, @size].copy_to(resized)
        @buffer = resized
      end

      @[AlwaysInline]
      def append_slice(bytes : Bytes) : Nil
        append_slice(bytes.to_unsafe, bytes.size)
      end

      @[AlwaysInline]
      def append_slice(src : Pointer(UInt8), n : Int32) : Nil
        return if n <= 0
        check_additional(n.to_i64)
        ensure_capacity(n)
        dst = @buffer.to_unsafe + @size
        copy_run(dst, src, n)
        @size += n
      end

      # Copies *n* bytes reading only within [src, src + n).
      @[AlwaysInline]
      def copy_run(dst : Pointer(UInt8), src : Pointer(UInt8), n : Int32) : Nil
        i = 0
        while i + 8 <= n
          (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
          i += 8
        end
        if i + 4 <= n
          (dst + i).as(UInt32*)[0] = (src + i).as(UInt32*)[0]
          i += 4
        end
        if i + 2 <= n
          (dst + i).as(UInt16*)[0] = (src + i).as(UInt16*)[0]
          i += 2
        end
        dst[i] = src[i] if i < n
      end

      @[AlwaysInline]
      def append_fill(byte : UInt8, count : Int32) : Nil
        return if count <= 0
        check_additional(count.to_i64)
        ensure_capacity(count)
        @buffer[@size, count].fill(byte)
        @size += count
      end

      @[AlwaysInline]
      def append_match(offset : Int32, length : Int32) : Nil
        return if length <= 0
        check_additional(length.to_i64)
        ensure_capacity(length)
        if offset <= @size
          copy_match(offset, length)
          @size += length
          return
        end
        append_from_history(offset, length)
      end

      # Copies *length* bytes of a match at *offset* (already validated
      # against `@size`) writing exactly *length* bytes at `@size`.
      @[AlwaysInline]
      private def copy_match(offset : Int32, length : Int32) : Nil
        dest = @size
        src = dest - offset
        buf = @buffer.to_unsafe
        dst_ptr = buf + dest
        src_ptr = buf + src
        if offset >= 8
          i = 0
          while i < length
            (dst_ptr + i).as(UInt64*)[0] = (src_ptr + i).as(UInt64*)[0]
            i += 8
          end
          return
        end
        if offset >= length
          copy_run(dst_ptr, src_ptr, length)
          return
        end
        copy_match_small(offset, length, dst_ptr, src_ptr)
      end

      @[AlwaysInline]
      private def copy_match_small(offset : Int32, length : Int32,
                                   dst_ptr : Pointer(UInt8), src_ptr : Pointer(UInt8)) : Nil
        if offset == 1
          Slice.new(dst_ptr, length).fill(src_ptr[0])
          return
        end
        if offset == 2 || offset == 4
          word = if offset == 2
                   v = src_ptr.as(UInt16*)[0].to_u64
                   v | (v << 16) | (v << 32) | (v << 48)
                 else
                   v = src_ptr.as(UInt32*)[0].to_u64
                   v | (v << 32)
                 end
          i = 0
          while i + 8 <= length
            (dst_ptr + i).as(UInt64*)[0] = word
            i += 8
          end
          while i < length
            dst_ptr[i] = dst_ptr[i - offset]
            i += 1
          end
          return
        end
        i = 0
        while i + 8 <= length
          (dst_ptr + i).as(UInt64*)[0] = (src_ptr + i).as(UInt64*)[0]
          j = i + offset
          limit = i + 8
          while j < limit
            dst_ptr[j] = dst_ptr[j - offset]
            j += 1
          end
          i += 8
        end
        while i < length
          dst_ptr[i] = src_ptr[i]
          i += 1
        end
      end

      @[AlwaysInline]
      def append_literal_and_match(src : Pointer(UInt8), lit_len : Int32,
                                   offset : Int32, match_len : Int32) : Nil
        total = lit_len + match_len
        return if total <= 0
        check_additional(total.to_i64)
        ensure_capacity(total)
        if lit_len > 0
          (@buffer.to_unsafe + @size).copy_from(src, lit_len)
          @size += lit_len
        end
        return if match_len <= 0
        if offset <= @size
          copy_match(offset, match_len)
          @size += match_len
        else
          append_from_history(offset, match_len)
        end
      end

      private def append_from_history(offset : Int32, length : Int32) : Nil
        length.times do
          byte = history_byte_at(offset)
          unless byte
            raise CorruptionError.new(
              "match offset #{offset} is outside the retained window and dictionary")
          end
          @buffer[@size] = byte
          @size += 1
        end
      end
    end

    class SequenceContext
      getter reader : BitReader
      getter ll_table : FSE::DecodeTable
      getter of_table : FSE::DecodeTable
      getter ml_table : FSE::DecodeTable
      getter literals : Bytes
      getter frame_state : FrameState
      property ll_state : Int32
      property of_state : Int32
      property ml_state : Int32
      property lit_cursor : Int32
      property r1 : UInt64
      property r2 : UInt64
      property r3 : UInt64

      def initialize(@reader : BitReader, @ll_table : FSE::DecodeTable,
                     @of_table : FSE::DecodeTable, @ml_table : FSE::DecodeTable,
                     @literals : Bytes, @frame_state : FrameState,
                     @ll_state : Int32, @of_state : Int32, @ml_state : Int32)
        @lit_cursor = 0
        @r1 = @frame_state.r1
        @r2 = @frame_state.r2
        @r3 = @frame_state.r3
      end
    end

    getter max_size : Int32?
    getter max_window_size : UInt64
    getter? verify_checksum : Bool
    # Raw-content dictionary configured for this decoder, if any
    # (copied at construction; the caller's slice is never mutated).
    # Dictionary bytes are history preceding every frame's output:
    # they are not emitted, counted in output sizes, checksummed, or
    # counted against `max_size`. See `StreamingDecoder` docs for the
    # full window semantics (RFC 8878 section 5).
    getter dictionary : Bytes?
    # Parsed form of `dictionary` (raw or formatted), or nil when no
    # dictionary is configured. See `Dictionary`.
    getter parsed_dictionary : Dictionary?

    @predefined_ll : FSE::DecodeTable?
    @predefined_of : FSE::DecodeTable?
    @predefined_ml : FSE::DecodeTable?

    def initialize(@max_size : Int32? = nil,
                   @max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                   @verify_checksum : Bool = true,
                   dictionary : Bytes? = nil)
      @parsed_dictionary = Dictionary.parse(dictionary)
      @dictionary = @parsed_dictionary.try(&.content)
      @predefined_ll = nil
      @predefined_of = nil
      @predefined_ml = nil
    end

    # Dictionary ID this decoder expects/supplies (0 for raw or no
    # dictionary).
    def dictionary_id : UInt32
      parsed = @parsed_dictionary
      parsed ? parsed.id : 0_u32
    end

    def decompress(data : Bytes) : Bytes
      if data.empty?
        raise CorruptionError.new("empty zstd input")
      end
      pos = 0
      total = 0_u64
      data_size = data.size
      combined : IO::Memory? = nil
      while pos < data_size
        if data_size - pos < 4
          raise CorruptionError.new("truncated zstd frame magic")
        end
        magic = Zstd.read_u32_le(data, pos)
        if magic == MAGIC
          frame_output, next_pos = decode_frame(data, pos, total)
          total += frame_output.size.to_u64
          pos = next_pos
          if io = combined
            io.write(frame_output) unless frame_output.empty?
          elsif pos >= data_size
            return frame_output
          else
            io = IO::Memory.new
            io.write(frame_output) unless frame_output.empty?
            combined = io
          end
        elsif FrameHeader.skippable_magic?(magic)
          pos = skip_skippable_frame(data, pos)
        else
          raise CorruptionError.new("invalid zstd frame magic 0x#{magic.to(16)}")
        end
      end
      if io = combined
        io.to_slice.dup
      else
        Bytes.empty
      end
    end

    def decompress_to_io(data : Bytes, output : IO) : UInt64
      if data.empty?
        raise CorruptionError.new("empty zstd input")
      end
      pos = 0
      total = 0_u64
      data_size = data.size
      while pos < data_size
        if data_size - pos < 4
          raise CorruptionError.new("truncated zstd frame magic")
        end
        magic = Zstd.read_u32_le(data, pos)
        if magic == MAGIC
          frame_output, next_pos = decode_frame(data, pos, total)
          unless frame_output.empty?
            output.write(frame_output.to_unsafe.to_slice(frame_output.size))
          end
          total += frame_output.size.to_u64
          pos = next_pos
        elsif FrameHeader.skippable_magic?(magic)
          pos = skip_skippable_frame(data, pos)
        else
          raise CorruptionError.new("invalid zstd frame magic 0x#{magic.to_s(16)}")
        end
      end
      total
    end

    private def skip_skippable_frame(data : Bytes, pos : Int32) : Int32
      if data.size - pos < 8
        raise CorruptionError.new("truncated skippable frame header")
      end
      skip_size = Zstd.read_u32_le(data, pos + 4).to_u64
      available = (data.size - pos - 8).to_u64
      if skip_size > available
        raise CorruptionError.new("truncated skippable frame payload")
      end
      pos + 8 + skip_size.to_i32
    end

    private def frame_budget(total_before : UInt64) : UInt64?
      limit = @max_size
      return unless limit
      if limit < 0
        raise LimitError.new("max_size must not be negative")
      end
      max = limit.to_u64
      if total_before > max
        raise LimitError.new("decompressed size exceeds max_size #{limit}")
      end
      max - total_before
    end

    private def validate_frame_header(header : FrameHeader, total_before : UInt64) : {UInt64?, UInt64?}
      window_size = header.window_size
      if window_size > @max_window_size
        raise LimitError.new("window size #{window_size} exceeds maximum #{@max_window_size}")
      end
      Dictionary.validate_frame_id(header.dictionary_id, @parsed_dictionary)
      budget = frame_budget(total_before)
      fcs = header.frame_content_size
      if fcs
        if fcs > Int32::MAX.to_u64
          raise LimitError.new("frame content size #{fcs} is too large")
        end
        if remaining = budget
          if fcs > remaining
            raise LimitError.new("frame content size #{fcs} exceeds max_size")
          end
        end
      end
      {budget, fcs}
    end

    private def decode_frame(data : Bytes, offset : Int32, total_before : UInt64) : {Bytes, Int32}
      header = FrameHeader.parse(data, offset)
      pos = offset + header.header_size
      budget, fcs = validate_frame_header(header, total_before)
      window_size = header.window_size
      max_block = MAX_BLOCK_SIZE.to_u64
      block_max = window_size < max_block ? window_size : max_block
      state = FrameState.new(block_max, budget, fcs, window_size, @dictionary,
        @parsed_dictionary)
      pos = decode_frame_blocks(data, pos, state)
      pos = decode_frame_checksum(data, pos, state, header)
      validate_frame_size(state, fcs)
      {state.output, pos}
    end

    private def decode_frame_blocks(data : Bytes, pos : Int32, state : FrameState) : Int32
      loop do
        if data.size - pos < 3
          raise CorruptionError.new("truncated zstd block header")
        end
        block_header = Zstd.read_u24_le(data, pos)
        pos += 3
        last_block = (block_header & 1_u32) != 0
        block_type = ((block_header >> 1) & 3_u32).to_u8
        block_size = (block_header >> 3).to_u64
        pos = decode_frame_block(data, pos, block_type, block_size, state)
        return pos if last_block
      end
    end

    private def decode_frame_block(data : Bytes, pos : Int32, block_type : UInt8,
                                   block_size : UInt64, state : FrameState) : Int32
      if block_size > state.block_max
        raise CorruptionError.new("block size exceeds block maximum")
      end
      case block_type
      when BlockType::RAW
        decode_raw_block(data, pos, block_size, state)
      when BlockType::RLE
        decode_rle_block(data, pos, block_size, state)
      when BlockType::COMPRESSED
        decode_compressed_block_content(data, pos, block_size, state)
      else
        raise CorruptionError.new("reserved zstd block type")
      end
    end

    private def decode_raw_block(data : Bytes, pos : Int32, block_size : UInt64,
                                 state : FrameState) : Int32
      if block_size > (data.size - pos).to_u64
        raise CorruptionError.new("truncated raw block")
      end
      size = block_size.to_i32
      state.start_block
      state.append_slice(data[pos, size])
      pos + size
    end

    private def decode_rle_block(data : Bytes, pos : Int32, block_size : UInt64,
                                 state : FrameState) : Int32
      if data.size - pos < 1
        raise CorruptionError.new("truncated RLE block")
      end
      byte = data[pos]
      size = block_size.to_i32
      state.start_block
      state.append_fill(byte, size)
      pos + 1
    end

    private def decode_compressed_block_content(data : Bytes, pos : Int32,
                                                block_size : UInt64,
                                                state : FrameState) : Int32
      if block_size > (data.size - pos).to_u64
        raise CorruptionError.new("truncated compressed block")
      end
      size = block_size.to_i32
      content = data[pos, size]
      state.start_block
      decode_compressed_block(content, state)
      pos + size
    end

    private def decode_frame_checksum(data : Bytes, pos : Int32, state : FrameState,
                                      header : FrameHeader) : Int32
      return pos unless header.content_checksum?
      if data.size - pos < 4
        raise CorruptionError.new("truncated zstd content checksum")
      end
      expected_checksum = Zstd.read_u32_le(data, pos)
      pos += 4
      if @verify_checksum
        frame_bytes = state.output
        actual_checksum = (XXH64.digest(frame_bytes, 0_u64) & 0xFFFFFFFF_u64).to_u32
        if actual_checksum != expected_checksum
          raise CorruptionError.new("zstd content checksum mismatch")
        end
      end
      pos
    end

    private def validate_frame_size(state : FrameState, fcs : UInt64?) : Nil
      if expected_fcs = fcs
        if state.decoded_in_frame != expected_fcs
          raise CorruptionError.new("decoded frame size does not match frame content size")
        end
      end
    end

    private def decode_compressed_block(content : Bytes, state : FrameState) : Nil
      if content.empty?
        raise CorruptionError.new("empty compressed block")
      end
      first_byte = content[0]
      lit_type = first_byte & 3_u8
      size_format = (first_byte >> 2) & 3_u8
      literals, lit_section_size = decode_literals_section(content, lit_type, size_format, state)
      seq_data = content[lit_section_size, content.size - lit_section_size]
      decode_sequences(seq_data, literals, state)
    end

    private def decode_literals_section(content : Bytes, lit_type : UInt8,
                                        size_format : UInt8,
                                        state : FrameState) : {Bytes, Int32}
      if lit_type <= 1_u8
        decode_raw_rle_literals(content, lit_type, size_format, state)
      else
        decode_huffman_literals(content, lit_type, size_format, state)
      end
    end

    private def raw_literals_header(content : Bytes, first_byte : UInt8,
                                    size_format : UInt8) : {Int32, Int32}
      case size_format
      when 0_u8, 2_u8
        {1, (first_byte >> 3).to_i32}
      when 1_u8
        if content.size < 2
          raise CorruptionError.new("truncated literals header")
        end
        {2, (Zstd.read_u16_le(content, 0).to_u32 >> 4).to_i32}
      else
        if content.size < 3
          raise CorruptionError.new("truncated literals header")
        end
        {3, (Zstd.read_u24_le(content, 0) >> 4).to_i32}
      end
    end

    private def decode_raw_rle_literals(content : Bytes, lit_type : UInt8,
                                        size_format : UInt8,
                                        state : FrameState) : {Bytes, Int32}
      lh_size, regen = raw_literals_header(content, content[0], size_format)
      if regen.to_u64 > state.block_max
        raise CorruptionError.new("literals size exceeds block maximum")
      end
      if lit_type == 0_u8
        if lh_size.to_i64 + regen.to_i64 > content.size.to_i64
          raise CorruptionError.new("truncated raw literals")
        end
        {content[lh_size, regen], lh_size + regen}
      else
        if lh_size >= content.size
          raise CorruptionError.new("truncated RLE literals")
        end
        byte = content[lh_size]
        literals = Bytes.new(regen) { byte }
        {literals, lh_size + 1}
      end
    end

    private def compressed_literals_header(content : Bytes, size_format : UInt8) : {Int32, Int32, Int32, Int32}
      case size_format
      when 0_u8, 1_u8
        value = Zstd.read_u24_le(content, 0)
        regen = ((value >> 4) & 0x3FF_u32).to_i32
        comp_size = ((value >> 14) & 0x3FF_u32).to_i32
        streams = size_format == 0_u8 ? 1 : 4
        {3, regen, comp_size, streams}
      when 2_u8
        if content.size < 4
          raise CorruptionError.new("truncated literals header")
        end
        value = Zstd.read_u32_le(content, 0)
        regen = ((value >> 4) & 0x3FFF_u32).to_i32
        comp_size = ((value >> 18) & 0x3FFF_u32).to_i32
        {4, regen, comp_size, 4}
      else
        if content.size < 5
          raise CorruptionError.new("truncated literals header")
        end
        value = Zstd.read_u32_le(content, 0).to_u64 | (content[4].to_u64 << 32)
        regen = ((value >> 4) & 0x3FFFF_u64).to_i32
        comp_size = ((value >> 22) & 0x3FFFF_u64).to_i32
        {5, regen, comp_size, 4}
      end
    end

    private def resolve_huffman_table(lit_type : UInt8, lit_content : Bytes,
                                      state : FrameState) : {Huffman::DecodeTable, Bytes}
      if lit_type == 2_u8
        parsed, consumed = Huffman.read_table(lit_content)
        if consumed <= 0 || consumed > lit_content.size
          raise CorruptionError.new("invalid huffman table size")
        end
        state.huffman = parsed
        {parsed, lit_content[consumed, lit_content.size - consumed]}
      else
        previous = state.huffman
        if previous.nil?
          raise CorruptionError.new("treeless literals without previous huffman table")
        end
        {previous, lit_content}
      end
    end

    private def decode_huffman_literals(content : Bytes, lit_type : UInt8,
                                        size_format : UInt8,
                                        state : FrameState) : {Bytes, Int32}
      if content.size < 3
        raise CorruptionError.new("truncated literals header")
      end
      lh_size, regen, comp_size, nb_streams = compressed_literals_header(content, size_format)
      if comp_size <= 0
        raise CorruptionError.new("invalid compressed literals size")
      end
      if regen.to_u64 > state.block_max
        raise CorruptionError.new("literals size exceeds block maximum")
      end
      if nb_streams == 4 && regen < 6
        raise CorruptionError.new("too few literals for four streams")
      end
      if lh_size.to_i64 + comp_size.to_i64 > content.size.to_i64
        raise CorruptionError.new("truncated compressed literals")
      end
      lit_content = content[lh_size, comp_size]
      table, streams_data = resolve_huffman_table(lit_type, lit_content, state)
      literals = decode_huffman_streams(table, streams_data, regen, nb_streams)
      {literals, lh_size + comp_size}
    end

    private def decode_huffman_streams(table : Huffman::DecodeTable, streams_data : Bytes,
                                       regen : Int32, nb_streams : Int32) : Bytes
      if nb_streams == 1
        decode_single_huffman_stream(table, streams_data, regen)
      else
        decode_four_huffman_streams(table, streams_data, regen)
      end
    end

    private def decode_single_huffman_stream(table : Huffman::DecodeTable,
                                             streams_data : Bytes, regen : Int32) : Bytes
      decoded = table.decode_stream(streams_data, regen)
      if decoded.size != regen
        raise CorruptionError.new("huffman stream size mismatch")
      end
      decoded
    end

    private def huffman_stream_lengths(streams_data : Bytes) : {Int32, Int32, Int32, Int32}
      if streams_data.size < 10
        raise CorruptionError.new("truncated huffman jump table")
      end
      len1 = Zstd.read_u16_le(streams_data, 0).to_i32
      len2 = Zstd.read_u16_le(streams_data, 2).to_i32
      len3 = Zstd.read_u16_le(streams_data, 4).to_i32
      remaining = streams_data.size - 6
      if len1 < 1 || len2 < 1 || len3 < 1
        raise CorruptionError.new("invalid huffman jump table")
      end
      total123 = len1.to_i64 + len2.to_i64 + len3.to_i64
      if total123 > remaining.to_i64
        raise CorruptionError.new("invalid huffman jump table")
      end
      len4 = remaining - total123.to_i32
      if len4 < 1
        raise CorruptionError.new("invalid huffman jump table")
      end
      {len1, len2, len3, len4}
    end

    private def decode_huffman_slice(table : Huffman::DecodeTable, data : Bytes,
                                     offset : Int32, length : Int32,
                                     expected : Int32, dest : Pointer(UInt8),
                                     out_offset : Int32) : Nil
      table.decode_stream_into(data[offset, length], dest, out_offset, expected)
    end

    private def decode_four_huffman_streams(table : Huffman::DecodeTable,
                                            streams_data : Bytes, regen : Int32) : Bytes
      len1, len2, len3, len4 = huffman_stream_lengths(streams_data)
      segment_size = (regen + 3) // 4
      last_size = regen - 3 * segment_size
      if last_size < 0
        raise CorruptionError.new("invalid huffman stream sizes")
      end
      result = Bytes.new(regen)
      out_ptr = result.to_unsafe
      pos = 6
      decode_huffman_slice(table, streams_data, pos, len1, segment_size, out_ptr, 0)
      pos += len1
      decode_huffman_slice(table, streams_data, pos, len2, segment_size, out_ptr, segment_size)
      pos += len2
      decode_huffman_slice(table, streams_data, pos, len3, segment_size, out_ptr, 2 * segment_size)
      pos += len3
      decode_huffman_slice(table, streams_data, pos, len4, last_size, out_ptr, 3 * segment_size)
      result
    end

    private def parse_sequence_count(seq_data : Bytes) : {Int32, Int32}
      first_byte = seq_data[0].to_i32
      cursor = 1
      if first_byte == 0
        if cursor != seq_data.size
          raise CorruptionError.new("extraneous data in empty sequences section")
        end
        return {0, cursor}
      end
      if first_byte < 128
        {first_byte, cursor}
      elsif first_byte < 255
        if seq_data.size - cursor < 1
          raise CorruptionError.new("truncated sequence count")
        end
        count = ((first_byte - 128) << 8) + seq_data[cursor].to_i32
        {count, cursor + 1}
      else
        if seq_data.size - cursor < 2
          raise CorruptionError.new("truncated sequence count")
        end
        count = seq_data[cursor].to_i32 + (seq_data[cursor + 1].to_i32 << 8) + 0x7F00
        {count, cursor + 2}
      end
    end

    private def parse_sequence_modes(seq_data : Bytes, cursor : Int32) : {UInt8, UInt8, UInt8, Int32}
      if seq_data.size - cursor < 1
        raise CorruptionError.new("missing sequence modes byte")
      end
      modes = seq_data[cursor]
      if (modes & 3_u8) != 0
        raise CorruptionError.new("reserved sequence mode bits set")
      end
      ll_mode = (modes >> 6) & 3_u8
      of_mode = (modes >> 4) & 3_u8
      ml_mode = (modes >> 2) & 3_u8
      {ll_mode, of_mode, ml_mode, cursor + 1}
    end

    private def sequence_bitstream(seq_data : Bytes, cursor : Int32) : Bytes
      if cursor >= seq_data.size
        raise CorruptionError.new("missing sequence bitstream")
      end
      bitstream = seq_data[cursor, seq_data.size - cursor]
      if bitstream[bitstream.size - 1] == 0_u8
        raise CorruptionError.new("invalid sequence bitstream terminator")
      end
      bitstream
    end

    private def decode_sequences(seq_data : Bytes, literals : Bytes, state : FrameState) : Nil
      if seq_data.empty?
        raise CorruptionError.new("missing sequences section")
      end
      nb_seq, cursor = parse_sequence_count(seq_data)
      if nb_seq == 0
        state.append_slice(literals)
        return
      end
      ll_mode, of_mode, ml_mode, cursor = parse_sequence_modes(seq_data, cursor)
      ll_table, cursor = build_sequence_table(ll_mode, state.ll_table, :ll, seq_data, cursor)
      of_table, cursor = build_sequence_table(of_mode, state.of_table, :of, seq_data, cursor)
      ml_table, cursor = build_sequence_table(ml_mode, state.ml_table, :ml, seq_data, cursor)
      state.ll_table = ll_table
      state.of_table = of_table
      state.ml_table = ml_table
      bitstream = sequence_bitstream(seq_data, cursor)
      reader = SequenceBitReader.new(bitstream)
      ll_state, of_state, ml_state = reader.read_initial_states(ll_table.accuracy_log, of_table.accuracy_log, ml_table.accuracy_log)
      ll_entries = ll_table.entries.to_unsafe
      of_entries = of_table.entries.to_unsafe
      ml_entries = ml_table.entries.to_unsafe
      ll_base = LL_BASE.to_unsafe
      ml_base = ML_BASE.to_unsafe
      ll_bits = LL_BITS.to_unsafe
      ml_bits = ML_BITS.to_unsafe
      r1 = state.r1
      r2 = state.r2
      r3 = state.r3
      has_dict = state.dictionary?
      window_size = state.window_size
      lit_cursor = 0
      literals_size = literals.size
      last_index = nb_seq - 1
      i = 0
      while i < nb_seq
        ll_entry = ll_entries[ll_state]
        of_entry = of_entries[of_state]
        ml_entry = ml_entries[ml_state]
        of_symbol = of_entry.symbol
        offset_value = (1_u64 << of_symbol) + reader.read_bits_fast(of_symbol).to_u64
        ml_symbol = ml_entry.symbol
        ml_len = (ml_base[ml_symbol] + reader.read_bits_fast(ml_bits[ml_symbol]).to_i64).to_i32
        ll_symbol = ll_entry.symbol
        ll_len = (ll_base[ll_symbol] + reader.read_bits_fast(ll_bits[ll_symbol]).to_i64).to_i32
        if reader.overread?
          raise CorruptionError.new("sequence bitstream overread")
        end
        offset, r1, r2, r3 = resolve_offset(offset_value, ll_len == 0, r1, r2, r3)
        if ll_len < 0 || lit_cursor + ll_len > literals_size
          raise CorruptionError.new("literals length exceeds literals buffer")
        end
        ll_count = ll_len
        check_sequence_offset(offset, state, has_dict, window_size, ll_count)
        state.append_literal_and_match(literals.to_unsafe + lit_cursor, ll_count,
          offset.to_i32, ml_len)
        lit_cursor += ll_count
        unless i == last_index
          ll_state = ll_entry.baseline + reader.read_bits_fast(ll_entry.nb_bits).to_i32
          ml_state = ml_entry.baseline + reader.read_bits_fast(ml_entry.nb_bits).to_i32
          of_state = of_entry.baseline + reader.read_bits_fast(of_entry.nb_bits).to_i32
          if reader.overread?
            raise CorruptionError.new("sequence bitstream overread")
          end
        end
        i += 1
      end
      unless sequence_bitstream_consumed?(reader)
        raise CorruptionError.new("sequence bitstream not fully consumed")
      end
      remaining = literals_size - lit_cursor
      if remaining > 0
        state.append_slice(literals[lit_cursor, remaining])
      end
      state.r1 = r1
      state.r2 = r2
      state.r3 = r3
    end

    @[AlwaysInline]
    private def sequence_bitstream_consumed?(reader : SequenceBitReader) : Bool
      reader.bits_remaining == 0 && !reader.overread?
    end

    @[AlwaysInline]
    private def check_sequence_offset(offset : UInt64, state : FrameState,
                                      has_dict : Bool, window_size : UInt64,
                                      pending : Int32 = 0) : Nil
      if has_dict
        validate_offset(offset, state, pending)
        available = state.available_history_size + pending.to_u64
        if offset > available
          raise CorruptionError.new(
            "match offset #{offset} exceeds dictionary and decoded data " \
            "(#{available} bytes available); " \
            "missing or wrong dictionary")
        end
      else
        check_plain_offset(offset, state, window_size, pending)
      end
    end

    @[AlwaysInline]
    private def decode_one_sequence(context : SequenceContext, last : Bool) : Nil
      ll_entry, of_entry, ml_entry = read_sequence_entries(context)
      ll_len, ml_len, offset_value = read_sequence_lengths(context.reader, ll_entry, of_entry, ml_entry)
      offset, r1, r2, r3 = resolve_offset(offset_value, ll_len == 0, context.r1, context.r2, context.r3)
      context.r1 = r1
      context.r2 = r2
      context.r3 = r3
      execute_sequence(context, ll_len, ml_len, offset)
      unless last
        context.ll_state = next_state(context.ll_table, ll_entry, context.reader, "literals length")
        context.ml_state = next_state(context.ml_table, ml_entry, context.reader, "match length")
        context.of_state = next_state(context.of_table, of_entry, context.reader, "offset")
      end
    end

    @[AlwaysInline]
    private def read_sequence_entries(context : SequenceContext) : {FSE::Entry, FSE::Entry, FSE::Entry}
      ll_entry = lookup_entry(context.ll_table, context.ll_state, "literals length")
      of_entry = lookup_entry(context.of_table, context.of_state, "offset")
      ml_entry = lookup_entry(context.ml_table, context.ml_state, "match length")
      ll_symbol = ll_entry.symbol
      ml_symbol = ml_entry.symbol
      of_symbol = of_entry.symbol
      if ll_symbol < 0 || ll_symbol >= LL_BASE.size
        raise CorruptionError.new("invalid literals length code")
      end
      if ml_symbol < 0 || ml_symbol >= ML_BASE.size
        raise CorruptionError.new("invalid match length code")
      end
      if of_symbol < 0 || of_symbol > 31
        raise CorruptionError.new("invalid offset code")
      end
      {ll_entry, of_entry, ml_entry}
    end

    @[AlwaysInline]
    private def read_sequence_lengths(reader : BitReader, ll_entry : FSE::Entry,
                                      of_entry : FSE::Entry,
                                      ml_entry : FSE::Entry) : {Int64, Int64, UInt64}
      of_symbol = of_entry.symbol
      ll_symbol = ll_entry.symbol
      ml_symbol = ml_entry.symbol
      offset_extra = read_bits_checked(reader, of_symbol).to_u64
      offset_value = (1_u64 << of_symbol) + offset_extra
      ml_extra = read_bits_checked(reader, ML_BITS[ml_symbol]).to_i64
      ll_extra = read_bits_checked(reader, LL_BITS[ll_symbol]).to_i64
      ll_len = LL_BASE[ll_symbol] + ll_extra
      ml_len = ML_BASE[ml_symbol] + ml_extra
      {ll_len, ml_len, offset_value}
    end

    @[AlwaysInline]
    private def resolve_offset(offset_value : UInt64, ll_zero : Bool,
                               r1 : UInt64, r2 : UInt64,
                               r3 : UInt64) : {UInt64, UInt64, UInt64, UInt64}
      if offset_value > 3
        offset = offset_value - 3
        return {offset, offset, r1, r2}
      end
      case offset_value
      when 1_u64
        ll_zero ? {r2, r2, r1, r3} : {r1, r1, r2, r3}
      when 2_u64
        ll_zero ? {r3, r3, r1, r2} : {r2, r2, r1, r3}
      else
        if ll_zero
          if r1 == 0
            raise CorruptionError.new("invalid repeat offset")
          end
          offset = r1 - 1
          {offset, offset, r1, r2}
        else
          {r3, r3, r1, r2}
        end
      end
    end

    @[AlwaysInline]
    private def execute_sequence(context : SequenceContext, ll_len : Int64,
                                 ml_len : Int64, offset : UInt64) : Nil
      # Offset bounds are checked after literals are appended (the
      # offset is relative to the position after the literal copy).
      if ll_len < 0 || context.lit_cursor.to_i64 + ll_len > context.literals.size.to_i64
        raise CorruptionError.new("literals length exceeds literals buffer")
      end
      ll_count = ll_len.to_i32
      if ll_count > 0
        context.frame_state.append_slice(context.literals[context.lit_cursor, ll_count])
        context.lit_cursor += ll_count
      end
      validate_offset(offset, context.frame_state)
      if offset > context.frame_state.available_history_size
        if context.frame_state.dictionary?
          raise CorruptionError.new(
            "match offset #{offset} exceeds dictionary and decoded data " \
            "(#{context.frame_state.available_history_size} bytes available); " \
            "missing or wrong dictionary")
        else
          raise CorruptionError.new(
            "match offset #{offset} exceeds decoded data " \
            "(#{context.frame_state.available_history_size} bytes available); " \
            "missing dictionary")
        end
      end
      context.frame_state.append_match(offset.to_i32, ml_len.to_i32)
    end

    @[AlwaysInline]
    private def check_plain_offset(offset : UInt64, state : FrameState, window_size : UInt64,
                                   pending : Int32 = 0) : Nil
      if offset == 0 || offset > Int32::MAX.to_u64 || offset > window_size
        raise CorruptionError.new("invalid match offset #{offset}")
      end
      available = state.decoded_in_frame + pending.to_u64
      if offset > available
        raise CorruptionError.new(
          "match offset #{offset} exceeds decoded data " \
          "(#{available} bytes available); " \
          "missing dictionary")
      end
    end

    @[AlwaysInline]
    private def validate_offset(offset : UInt64, state : FrameState,
                                pending : Int32 = 0) : Nil
      if offset == 0 || offset > Int32::MAX.to_u64
        raise CorruptionError.new("invalid match offset #{offset}")
      end
      # Offsets into dictionary bytes are allowed beyond `window_size`
      # only while decoded output has not surpassed the window
      # (RFC 8878 section 5); see module docs. Without a dictionary
      # the classic `offset <= window_size` bound applies unchanged.
      if state.dictionary?
        if state.decoded_in_frame + pending.to_u64 > state.window_size
          raise CorruptionError.new(
            "match offset #{offset} references dictionary bytes after " \
            "decoded output surpassed window size #{state.window_size}")
        end
        if offset > state.window_size &&
           offset > state.available_history_size + pending.to_u64
          raise CorruptionError.new(
            "match offset #{offset} exceeds dictionary and decoded data " \
            "(#{state.available_history_size + pending.to_u64} bytes available); " \
            "missing or wrong dictionary")
        end
      elsif offset > state.window_size
        raise CorruptionError.new("invalid match offset #{offset}")
      end
    end

    @[AlwaysInline]
    private def next_state(table : FSE::DecodeTable, entry : FSE::Entry,
                           reader : BitReader, kind : String) : Int32
      updated = entry.baseline + read_bits_checked(reader, entry.nb_bits).to_i32
      if updated < 0 || updated >= table.entries.size
        raise CorruptionError.new("invalid #{kind} FSE state transition")
      end
      updated
    end

    @[AlwaysInline]
    private def finish_sequences(context : SequenceContext) : Nil
      reader = context.reader
      if reader.bits_remaining != 0 || reader.overread?
        raise CorruptionError.new("sequence bitstream not fully consumed")
      end
      remaining = context.literals.size - context.lit_cursor
      if remaining > 0
        context.frame_state.append_slice(context.literals[context.lit_cursor, remaining])
      end
      context.frame_state.r1 = context.r1
      context.frame_state.r2 = context.r2
      context.frame_state.r3 = context.r3
    end

    @[AlwaysInline]
    private def lookup_entry(table : FSE::DecodeTable, state : Int32, kind : String) : FSE::Entry
      entries = table.entries
      if state < 0 || state >= entries.size
        raise CorruptionError.new("invalid #{kind} FSE state")
      end
      entries.to_unsafe[state]
    end

    @[AlwaysInline]
    private def read_bits_checked(reader : BitReader, count : Int32) : UInt32
      return 0_u32 if count == 0
      if count < 0 || count > 31
        raise CorruptionError.new("invalid bit count #{count}")
      end
      value = reader.read_bits_fast(count)
      if reader.overread?
        raise CorruptionError.new("sequence bitstream overread")
      end
      value
    end

    private def build_sequence_table(mode : UInt8, previous : FSE::DecodeTable?,
                                     kind : Symbol, seq_data : Bytes,
                                     cursor : Int32) : {FSE::DecodeTable, Int32}
      max_symbol = max_symbol_for(kind)
      max_accuracy_log = kind == :of ? 8 : 9
      table, cursor = case mode
                      when 0_u8
                        {predefined_table(kind), cursor}
                      when 1_u8
                        build_rle_table(kind, max_symbol, seq_data, cursor)
                      when 2_u8
                        build_fse_table(kind, max_symbol, max_accuracy_log, seq_data, cursor)
                      else
                        {repeat_table(previous, kind), cursor}
                      end
      validate_table(table, max_symbol, max_accuracy_log, kind)
      {table, cursor}
    end

    private def max_symbol_for(kind : Symbol) : Int32
      case kind
      when :ll then 35
      when :of then 31
      else          52
      end
    end

    private def predefined_table(kind : Symbol) : FSE::DecodeTable
      case kind
      when :ll then predefined_ll_table
      when :of then predefined_of_table
      else          predefined_ml_table
      end
    end

    private def build_rle_table(kind : Symbol, max_symbol : Int32,
                                seq_data : Bytes, cursor : Int32) : {FSE::DecodeTable, Int32}
      if cursor >= seq_data.size
        raise CorruptionError.new("truncated RLE sequence table")
      end
      symbol = seq_data[cursor].to_i32
      if symbol < 0 || symbol > max_symbol
        raise CorruptionError.new("invalid #{kind} RLE symbol #{symbol}")
      end
      {FSE::DecodeTable.rle(symbol), cursor + 1}
    end

    private def build_fse_table(kind : Symbol, max_symbol : Int32, max_accuracy_log : Int32,
                                seq_data : Bytes, cursor : Int32) : {FSE::DecodeTable, Int32}
      if cursor >= seq_data.size
        raise CorruptionError.new("truncated FSE sequence table")
      end
      slice = seq_data[cursor, seq_data.size - cursor]
      table, consumed = FSE.read_table_description(slice, max_symbol, max_accuracy_log)
      if consumed <= 0 || consumed > slice.size
        raise CorruptionError.new("invalid #{kind} FSE table size")
      end
      {table, cursor + consumed}
    end

    private def repeat_table(previous : FSE::DecodeTable?, kind : Symbol) : FSE::DecodeTable
      if previous.nil?
        raise CorruptionError.new("repeat mode without previous #{kind} table")
      end
      previous
    end

    private def validate_table(table : FSE::DecodeTable, max_symbol : Int32,
                               max_accuracy_log : Int32, kind : Symbol) : Nil
      accuracy_log = table.accuracy_log
      if accuracy_log < 0 || accuracy_log > max_accuracy_log
        raise CorruptionError.new("invalid #{kind} FSE accuracy log #{accuracy_log}")
      end
      entries = table.entries
      expected = 1 << accuracy_log
      if entries.size != expected
        raise CorruptionError.new("invalid #{kind} FSE table size")
      end
      entries.each do |entry|
        if entry.symbol < 0 || entry.symbol > max_symbol
          raise CorruptionError.new("invalid #{kind} FSE symbol #{entry.symbol}")
        end
        if entry.nb_bits < 0 || entry.nb_bits > accuracy_log
          raise CorruptionError.new("invalid #{kind} FSE bit count")
        end
        if entry.baseline < 0 || entry.baseline >= expected
          raise CorruptionError.new("invalid #{kind} FSE baseline")
        end
        if entry.baseline + (1 << entry.nb_bits) > expected
          raise CorruptionError.new("invalid #{kind} FSE state range")
        end
      end
    end

    private def predefined_ll_table : FSE::DecodeTable
      existing = @predefined_ll
      return existing if existing
      table = FSE::DecodeTable.predefined_literals_length
      @predefined_ll = table
      table
    end

    private def predefined_of_table : FSE::DecodeTable
      existing = @predefined_of
      return existing if existing
      table = FSE::DecodeTable.predefined_offset
      @predefined_of = table
      table
    end

    private def predefined_ml_table : FSE::DecodeTable
      existing = @predefined_ml
      return existing if existing
      table = FSE::DecodeTable.predefined_match_length
      @predefined_ml = table
      table
    end
  end
end
