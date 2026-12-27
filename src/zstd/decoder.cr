module Zstd
  # One-shot frame decoder used by `Zstd.decompress` and
  # `Zstd.decompress_to_io`.
  #
  # Decoding is whole-frame buffered: every block of a standard frame is
  # decoded into one frame-sized output buffer, and the frame's checksum
  # and declared content size are validated before any of that frame's
  # bytes are exposed. `decompress_to_io` therefore writes one frame at a
  # time only after that frame succeeds: a corrupt checksum, content-size
  # mismatch, or truncation writes nothing for the failing frame (frames
  # completed earlier in concatenated input have already been written),
  # but memory is still O(frame size), not bounded. For bounded memory
  # use `Zstd::StreamingDecoder` instead.
  class Decoder
    LL_BASE = [0, 1, 2, 3, 4, 5, 6, 7,
               8, 9, 10, 11, 12, 13, 14, 15,
               16, 18, 20, 22, 24, 28, 32, 40,
               48, 64, 128, 256, 512, 1024, 2048,
               4096, 8192, 16384, 32768, 65536]
    LL_BITS = [0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               1, 1, 1, 1, 2, 2, 3, 3,
               4, 6, 7, 8, 9, 10, 11, 12,
               13, 14, 15, 16]
    ML_BASE = [3, 4, 5, 6, 7, 8, 9, 10,
               11, 12, 13, 14, 15, 16, 17, 18,
               19, 20, 21, 22, 23, 24, 25, 26,
               27, 28, 29, 30, 31, 32, 33, 34,
               35, 37, 39, 41, 43, 47, 51, 59,
               67, 83, 99, 131, 259, 515, 1027,
               2051, 4099, 8195, 16387, 32771, 65539]
    ML_BITS = [0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               1, 1, 1, 1, 2, 2, 3, 3,
               4, 4, 5, 7, 8, 9, 10, 11,
               12, 13, 14, 15, 16]

    private class TableCache(T)
      MAX_ENTRIES = 4

      @entries : Array({Bytes, T})

      def initialize
        @entries = Array({Bytes, T}).new(MAX_ENTRIES)
      end

      def lookup(slice : Bytes) : Tuple(T, Int32)?
        @entries.each do |(key, table)|
          next unless slice.size >= key.size
          if slice[0, key.size] == key
            return {table, key.size}
          end
        end
        nil
      end

      def store(key : Bytes, table : T) : Nil
        @entries.shift if @entries.size >= MAX_ENTRIES
        @entries << {key, table}
      end
    end

    private struct SequenceBitReader
      getter bits_remaining : Int32
      getter? overread : Bool

      @ptr : Pointer(UInt8)
      @buffer : Bytes
      @data_size : Int32

      def initialize(bitstream : Bytes, padded : Bytes)
        raise CorruptionError.new("empty bitstream") if bitstream.empty?
        last = bitstream[bitstream.size - 1]
        raise CorruptionError.new("bitstream end marker missing") if last == 0_u8
        @bits_remaining = (bitstream.size - 1) * 8 + (last.bit_length - 1)
        @data_size = bitstream.size
        padded[0, bitstream.size].copy_from(bitstream)
        @ptr = padded.to_unsafe
        @buffer = padded
        @overread = false
      end

      @[AlwaysInline]
      def read_bits_fast(count : Int32) : UInt32
        return 0_u32 if count == 0
        cursor = @bits_remaining
        if count <= cursor
          start = cursor - count
          word = (((@ptr + (start >> 3)).as(UInt64*)[0] >> (start & 7)) & 0xFFFF_FFFF_u64).to_u32
          value = word & ((1_u32 << count) - 1_u32)
          @bits_remaining = start
          value
        else
          read_bits_overrun(count)
        end
      end

      @[AlwaysInline]
      def read_bits_nz(count : Int32) : UInt32
        return 0_u32 if count == 0
        cursor = @bits_remaining
        if count <= cursor
          start = cursor - count
          word = (((@ptr + (start >> 3)).as(UInt64*)[0] >> (start & 7)) & 0xFFFF_FFFF_u64).to_u32
          @bits_remaining = start
          word & ((1_u32 << count) - 1_u32)
        else
          read_bits_overrun(count)
        end
      end

      @[NoInline]
      private def read_bits_overrun(count : Int32) : UInt32
        cursor = @bits_remaining
        ptr = @ptr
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
        @buffer = self.class.allocate_output_buffer(initial + 32)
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

      def self.allocate_output_buffer(size : Int32) : Bytes
        return Bytes.empty if size <= 0
        Slice(UInt8).new(GC.malloc_atomic(size.to_u64).as(UInt8*), size)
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
      def prepare_output(additional : Int32) : Nil
        ensure_capacity(additional)
      end

      @[AlwaysInline]
      def raw_pointer : Pointer(UInt8)
        @buffer.to_unsafe
      end

      @[AlwaysInline]
      def output_size : Int32
        @size
      end

      @[AlwaysInline]
      def output_size=(size : Int32) : Nil
        @size = size
      end

      def block_output_limit : UInt64
        limit = @block_start.to_u64 &+ @block_max
        if fcs = @fcs
          limit = fcs if fcs < limit
        end
        if budget = @budget
          limit = budget if budget < limit
        end
        limit
      end

      def raise_limit_exceeded(frame_decoded : Int32, additional : Int64) : NoReturn
        new_frame_size = frame_decoded.to_i64 + additional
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
        raise CorruptionError.new("block decompressed size exceeds block maximum")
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
        needed = @size.to_i64 + additional.to_i64 + 32
        return if needed <= @buffer.size
        if needed > Int32::MAX.to_i64
          raise LimitError.new("decompressed size is too large")
        end
        new_size = @buffer.size.to_i64
        new_size = 256 if new_size == 0
        while new_size < needed
          new_size *= 2
        end
        new_size = Int32::MAX.to_i64 if new_size > Int32::MAX.to_i64
        resized = Bytes.new(new_size.to_i32)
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
    @ll_info : Slice(UInt64)
    @of_info : Slice(UInt32)
    @ml_info : Slice(UInt64)
    @bitstream_scratch : Bytes
    @table_symbols_buf : Slice(Int32)
    @table_next_buf : Slice(Int32)
    @ll_cache : TableCache(FSE::DecodeTable)
    @of_cache : TableCache(FSE::DecodeTable)
    @ml_cache : TableCache(FSE::DecodeTable)
    @huffman_cache : TableCache(Huffman::DecodeTable)
    @ll_info_table : FSE::DecodeTable?
    @of_info_table : FSE::DecodeTable?
    @ml_info_table : FSE::DecodeTable?
    @literals_scratch : Bytes

    def initialize(@max_size : Int32? = nil,
                   @max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                   @verify_checksum : Bool = true,
                   dictionary : Bytes? = nil)
      validate_max_size!
      @parsed_dictionary = Dictionary.parse(dictionary)
      @dictionary = @parsed_dictionary.try(&.content)
      @predefined_ll = nil
      @predefined_of = nil
      @predefined_ml = nil
      @ll_info = Slice(UInt64).empty
      @of_info = Slice(UInt32).empty
      @ml_info = Slice(UInt64).empty
      @bitstream_scratch = Bytes.empty
      @table_symbols_buf = Slice(Int32).empty
      @table_next_buf = Slice(Int32).empty
      @ll_cache = TableCache(FSE::DecodeTable).new
      @of_cache = TableCache(FSE::DecodeTable).new
      @ml_cache = TableCache(FSE::DecodeTable).new
      @huffman_cache = TableCache(Huffman::DecodeTable).new
      @ll_info_table = nil
      @of_info_table = nil
      @ml_info_table = nil
      @literals_scratch = Bytes.empty
    end

    # Dictionary ID this decoder expects/supplies (0 for raw or no
    # dictionary).
    def dictionary_id : UInt32
      parsed = @parsed_dictionary
      parsed ? parsed.id : 0_u32
    end

    # Decode all frames in *data* into a single returned buffer.
    #
    # Each standard frame is decoded into its own frame-sized buffer
    # (validated for checksum/content size) before being combined or
    # returned, so requires O(frame size) memory. For bounded memory use
    # `Zstd::StreamingDecoder`.
    def decompress(data : Bytes) : Bytes
      validate_max_size!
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

    # Decode all frames in *data*, writing decoded bytes to *output* and
    # returning the total number of bytes written.
    #
    # Despite the streaming-looking API this is not a bounded-memory
    # operation: each standard frame is decoded into a whole-frame buffer
    # (blocks, match history, checksum, and content-size validation) and
    # only then written to *output*. Concatenated frames avoid one
    # aggregate buffer, but each individual frame is still buffered in
    # full, so peak memory is O(frame size). A corrupt checksum,
    # content-size mismatch, or truncation raises before writing anything
    # for the failing frame; frames completed earlier in the input have
    # already been written. There are no partial writes within a frame.
    #
    # For bounded memory (one block plus the match window) use
    # `Zstd::StreamingDecoder` instead.
    def decompress_to_io(data : Bytes, output : IO) : UInt64
      validate_max_size!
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

    private def literals_scratch(size : Int32) : Bytes
      return Bytes.empty if size <= 0
      scratch = @literals_scratch
      if scratch.size < size
        scratch = Slice(UInt8).new(GC.malloc_atomic(size.to_u64).as(UInt8*), size)
        @literals_scratch = scratch
      end
      scratch[0, size]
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

    private def validate_max_size! : Nil
      limit = @max_size
      if limit && limit < 0
        raise LimitError.new("max_size must not be negative")
      end
    end

    private def frame_budget(total_before : UInt64) : UInt64?
      limit = @max_size
      return unless limit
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
      hasher = header.content_checksum? && @verify_checksum ? XXH64::State.new(0_u64) : nil
      pos = decode_frame_blocks(data, pos, state, hasher)
      pos = decode_frame_checksum(data, pos, state, header, hasher)
      validate_frame_size(state, fcs)
      {state.output, pos}
    end

    private def decode_frame_blocks(data : Bytes, pos : Int32, state : FrameState,
                                    hasher : XXH64::State?) : Int32
      hashed = state.decoded_in_frame.to_i32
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
        if hasher
          output = state.output
          hasher.update(output[hashed, output.size - hashed])
          hashed = output.size
        end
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
                                      header : FrameHeader,
                                      hasher : XXH64::State?) : Int32
      return pos unless header.content_checksum?
      if data.size - pos < 4
        raise CorruptionError.new("truncated zstd content checksum")
      end
      expected_checksum = Zstd.read_u32_le(data, pos)
      pos += 4
      if @verify_checksum
        actual_checksum = if hasher
                            (hasher.digest & 0xFFFFFFFF_u64).to_u32
                          else
                            frame_bytes = state.output
                            (XXH64.digest(frame_bytes, 0_u64) & 0xFFFFFFFF_u64).to_u32
                          end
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
        literals = literals_scratch(regen)
        literals.fill(byte)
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
        if hit = @huffman_cache.lookup(lit_content)
          parsed, consumed = hit
          state.huffman = parsed
          return {parsed, lit_content[consumed, lit_content.size - consumed]}
        end
        parsed, consumed = Huffman.read_table(lit_content)
        if consumed <= 0 || consumed > lit_content.size
          raise CorruptionError.new("invalid huffman table size")
        end
        @huffman_cache.store(lit_content[0, consumed].dup, parsed)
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
      decoded = literals_scratch(regen)
      table.decode_stream_into(streams_data, decoded.to_unsafe, 0, regen)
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
      result = literals_scratch(regen)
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
      buffer_size = bitstream.size + 8
      padded = @bitstream_scratch
      if padded.size < buffer_size
        padded = Bytes.new(buffer_size)
        @bitstream_scratch = padded
      end
      reader = SequenceBitReader.new(bitstream, padded)
      if state.dictionary?
        decode_sequences_dictionary(reader, nb_seq, literals, state,
          ll_table, of_table, ml_table)
      elsif ll_table.accuracy_log == 0 && ll_table.entries[0].symbol == 0
        decode_sequences_plain_ll_rle0(reader, nb_seq, literals, state,
          of_table, ml_table)
      else
        decode_sequences_plain(reader, nb_seq, literals, state,
          ll_table, of_table, ml_table)
      end
    end

    @[NoInline]
    private def decode_sequences_dictionary(reader : SequenceBitReader, nb_seq : Int32,
                                            literals : Bytes, state : FrameState,
                                            ll_table : FSE::DecodeTable,
                                            of_table : FSE::DecodeTable,
                                            ml_table : FSE::DecodeTable) : Nil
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
        ml_len = ml_base[ml_symbol] &+ reader.read_bits_fast(ml_bits[ml_symbol]).to_i32!
        ll_symbol = ll_entry.symbol
        ll_len = ll_base[ll_symbol] &+ reader.read_bits_fast(ll_bits[ll_symbol]).to_i32!
        if reader.overread?
          raise_sequence_overread
        end
        offset, r1, r2, r3 = resolve_offset(offset_value, ll_len == 0, r1, r2, r3)
        if ll_len < 0 || lit_cursor + ll_len > literals_size
          raise_literals_overflow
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
            raise_sequence_overread
          end
        end
        i += 1
      end
      unless sequence_bitstream_consumed?(reader)
        raise_bitstream_not_consumed
      end
      remaining = literals_size - lit_cursor
      if remaining > 0
        state.append_slice(literals[lit_cursor, remaining])
      end
      state.r1 = r1
      state.r2 = r2
      state.r3 = r3
    end

    @[NoInline]
    private def build_ll_info(table : FSE::DecodeTable) : Pointer(UInt64)
      if source = @ll_info_table
        return @ll_info.to_unsafe if source.same?(table)
      end
      @ll_info_table = table
      entries = table.entries
      n = entries.size
      info = @ll_info
      if info.size < n
        info = Slice(UInt64).new(n)
        @ll_info = info
      end
      base_tab = LL_BASE
      bits_tab = LL_BITS
      i = 0
      while i < n
        e = entries[i]
        sym = e.symbol
        info[i] = base_tab[sym].to_u64 | (bits_tab[sym].to_u64 << 17) |
                  (e.nb_bits.to_u64 << 22) | (e.baseline.to_u64 << 26)
        i += 1
      end
      info.to_unsafe
    end

    @[NoInline]
    private def build_ml_info(table : FSE::DecodeTable) : Pointer(UInt64)
      if source = @ml_info_table
        return @ml_info.to_unsafe if source.same?(table)
      end
      @ml_info_table = table
      entries = table.entries
      n = entries.size
      info = @ml_info
      if info.size < n
        info = Slice(UInt64).new(n)
        @ml_info = info
      end
      base_tab = ML_BASE
      bits_tab = ML_BITS
      i = 0
      while i < n
        e = entries[i]
        sym = e.symbol
        info[i] = base_tab[sym].to_u64 | (bits_tab[sym].to_u64 << 17) |
                  (e.nb_bits.to_u64 << 22) | (e.baseline.to_u64 << 26)
        i += 1
      end
      info.to_unsafe
    end

    @[NoInline]
    private def build_of_info(table : FSE::DecodeTable) : Pointer(UInt32)
      if source = @of_info_table
        return @of_info.to_unsafe if source.same?(table)
      end
      @of_info_table = table
      entries = table.entries
      n = entries.size
      info = @of_info
      if info.size < n
        info = Slice(UInt32).new(n)
        @of_info = info
      end
      i = 0
      while i < n
        e = entries[i]
        info[i] = e.symbol.to_u32 | (e.nb_bits.to_u32 << 5) | (e.baseline.to_u32 << 9)
        i += 1
      end
      info.to_unsafe
    end

    @[NoInline]
    private def decode_sequences_plain(reader : SequenceBitReader, nb_seq : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                       literals : Bytes, state : FrameState,
                                       ll_table : FSE::DecodeTable,
                                       of_table : FSE::DecodeTable,
                                       ml_table : FSE::DecodeTable) : Nil
      ll_state, of_state, ml_state = reader.read_initial_states(ll_table.accuracy_log, of_table.accuracy_log, ml_table.accuracy_log)
      ll_info_ptr = build_ll_info(ll_table)
      of_info_ptr = build_of_info(of_table)
      ml_info_ptr = build_ml_info(ml_table)
      r1 = state.r1.to_u32!
      r2 = state.r2.to_u32!
      r3 = state.r3.to_u32!
      lit_cursor = 0
      literals_size = literals.size
      lit_ptr = literals.to_unsafe
      window_cap_u64 = state.window_size
      window_cap = window_cap_u64 > Int32::MAX.to_u64 ? Int32::MAX.to_u32 : window_cap_u64.to_u32
      limit = state.block_output_limit
      out_size = state.output_size
      remaining = (limit.to_i64 - out_size.to_i64).to_i32!
      state.prepare_output(remaining > 0 ? remaining : 0)
      buf = state.raw_pointer
      last_index = nb_seq - 1
      i = 0
      while i < nb_seq
        of_data = of_info_ptr[of_state]
        of_symbol = (of_data & 0x1F_u32).to_i32
        offset_value = (1_u32 << of_symbol) &+ reader.read_bits_fast(of_symbol)
        ml_data = ml_info_ptr[ml_state]
        ml_len = (ml_data & 0x1FFFF_u64).to_i32! &+ reader.read_bits_fast(((ml_data >> 17) & 0x1F_u64).to_i32!).to_i32!
        ll_data = ll_info_ptr[ll_state]
        ll_len = (ll_data & 0x1FFFF_u64).to_i32! &+ reader.read_bits_fast(((ll_data >> 17) & 0x1F_u64).to_i32!).to_i32!
        if reader.overread?
          raise_sequence_overread
        end
        if offset_value > 3_u32
          offset = offset_value &- 3_u32
          r3 = r2
          r2 = r1
          r1 = offset
        elsif ll_len == 0
          if offset_value == 1_u32
            offset = r2
            r2 = r1
            r1 = offset
          elsif offset_value == 2_u32
            offset = r3
            r3 = r2
            r2 = r1
            r1 = offset
          else
            if r1 <= 1_u32
              raise_invalid_repeat_offset
            end
            offset = r1 &- 1_u32
            r3 = r2
            r2 = r1
            r1 = offset
          end
        else
          if offset_value == 1_u32
            offset = r1
          elsif offset_value == 2_u32
            offset = r2
            r2 = r1
            r1 = offset
          else
            offset = r3
            r3 = r2
            r2 = r1
            r1 = offset
          end
        end
        if (lit_cursor &+ ll_len) > literals_size
          raise_literals_overflow
        end
        available = (out_size &+ ll_len).to_u32
        max_off = window_cap < available ? window_cap : available
        if offset > max_off
          raise_plain_offset(offset.to_u64, state, out_size, window_cap_u64, ll_len)
        end
        total = ll_len &+ ml_len
        if total > remaining
          state.raise_limit_exceeded(out_size, total.to_i64)
        end
        remaining = remaining &- total
        if ll_len > 0
          dst_lit = buf + out_size
          src_lit = lit_ptr + lit_cursor
          if ll_len >= 16
            dst_lit.copy_from(src_lit, ll_len)
          else
            j = 0
            while j + 8 <= ll_len
              (dst_lit + j).as(UInt64*)[0] = (src_lit + j).as(UInt64*)[0]
              j += 8
            end
            if j + 4 <= ll_len
              (dst_lit + j).as(UInt32*)[0] = (src_lit + j).as(UInt32*)[0]
              j += 4
            end
            if j + 2 <= ll_len
              (dst_lit + j).as(UInt16*)[0] = (src_lit + j).as(UInt16*)[0]
              j += 2
            end
            dst_lit[j] = src_lit[j] if j < ll_len
          end
          lit_cursor &+= ll_len
          out_size &+= ll_len
        end
        offset_i = offset.to_i32!
        dst = buf + out_size
        src = dst - offset_i
        copy_match_words(dst, src, offset_i, ml_len)
        out_size &+= ml_len
        unless i == last_index
          ll_state = (ll_data >> 26).to_i32! &+ reader.read_bits_nz(((ll_data >> 22) & 0xF_u64).to_i32!).to_i32!
          ml_state = (ml_data >> 26).to_i32! &+ reader.read_bits_nz(((ml_data >> 22) & 0xF_u64).to_i32!).to_i32!
          of_state = (of_data >> 9).to_i32 &+ reader.read_bits_nz(((of_data >> 5) & 0xF_u32).to_i32).to_i32
        end
        i &+= 1
      end
      unless sequence_bitstream_consumed?(reader)
        raise_bitstream_not_consumed
      end
      state.output_size = out_size
      remaining_lits = literals_size - lit_cursor
      if remaining_lits > 0
        state.append_slice(lit_ptr + lit_cursor, remaining_lits)
      end
      state.r1 = r1.to_u64
      state.r2 = r2.to_u64
      state.r3 = r3.to_u64
    end

    @[NoInline]
    private def decode_sequences_plain_ll_rle0(reader : SequenceBitReader, nb_seq : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                               literals : Bytes, state : FrameState,
                                               of_table : FSE::DecodeTable,
                                               ml_table : FSE::DecodeTable) : Nil
      of_state = reader.read_bits_fast(of_table.accuracy_log).to_i32
      if reader.overread?
        raise_sequence_overread
      end
      ml_state = reader.read_bits_fast(ml_table.accuracy_log).to_i32
      if reader.overread?
        raise_sequence_overread
      end
      of_info_ptr = build_of_info(of_table)
      ml_info_ptr = build_ml_info(ml_table)
      r1 = state.r1
      r2 = state.r2
      r3 = state.r3
      window_cap = state.window_size
      window_cap = Int32::MAX.to_u64 if window_cap > Int32::MAX.to_u64
      limit = state.block_output_limit
      out_size = state.output_size
      remaining = (limit.to_i64 - out_size.to_i64).to_i32!
      state.prepare_output(remaining > 0 ? remaining : 0)
      buf = state.raw_pointer
      last_index = nb_seq - 1
      i = 0
      while i < last_index
        of_data = of_info_ptr[of_state]
        of_symbol = (of_data & 0x1F_u32).to_i32
        offset_value = (1_u64 << of_symbol) &+ reader.read_bits_fast(of_symbol).to_u64
        ml_data = ml_info_ptr[ml_state]
        ml_len = (ml_data & 0x1FFFF_u64).to_i32! &+ reader.read_bits_fast(((ml_data >> 17) & 0x1F_u64).to_i32!).to_i32!
        if reader.overread?
          raise_sequence_overread
        end
        if offset_value > 3_u64
          offset = offset_value &- 3_u64
          r3 = r2
          r2 = r1
          r1 = offset
        elsif offset_value == 1_u64
          offset = r2
          r2 = r1
          r1 = offset
        elsif offset_value == 2_u64
          offset = r3
          r3 = r2
          r2 = r1
          r1 = offset
        else
          if r1 <= 1_u64
            raise_invalid_repeat_offset
          end
          offset = r1 &- 1_u64
          r3 = r2
          r2 = r1
          r1 = offset
        end
        max_off = window_cap < out_size.to_u64 ? window_cap : out_size.to_u64
        if offset > max_off
          raise_plain_offset(offset, state, out_size, window_cap, 0)
        end
        if ml_len > remaining
          state.raise_limit_exceeded(out_size, ml_len.to_i64)
        end
        remaining = remaining &- ml_len
        offset_i = offset.to_i32!
        dst = buf + out_size
        src = dst - offset_i
        copy_match_words(dst, src, offset_i, ml_len)
        out_size &+= ml_len
        ml_state = (ml_data >> 26).to_i32! &+ reader.read_bits_nz(((ml_data >> 22) & 0xF_u64).to_i32!).to_i32!
        of_state = (of_data >> 9).to_i32 &+ reader.read_bits_nz(((of_data >> 5) & 0xF_u32).to_i32).to_i32
        i &+= 1
      end
      of_data = of_info_ptr[of_state]
      of_symbol = (of_data & 0x1F_u32).to_i32
      offset_value = (1_u64 << of_symbol) &+ reader.read_bits_fast(of_symbol).to_u64
      ml_data = ml_info_ptr[ml_state]
      ml_len = (ml_data & 0x1FFFF_u64).to_i32! &+ reader.read_bits_fast(((ml_data >> 17) & 0x1F_u64).to_i32!).to_i32!
      if reader.overread?
        raise_sequence_overread
      end
      if offset_value > 3_u64
        offset = offset_value &- 3_u64
        r3 = r2
        r2 = r1
        r1 = offset
      elsif offset_value == 1_u64
        offset = r2
        r2 = r1
        r1 = offset
      elsif offset_value == 2_u64
        offset = r3
        r3 = r2
        r2 = r1
        r1 = offset
      else
        if r1 <= 1_u64
          raise_invalid_repeat_offset
        end
        offset = r1 &- 1_u64
        r3 = r2
        r2 = r1
        r1 = offset
      end
      max_off = window_cap < out_size.to_u64 ? window_cap : out_size.to_u64
      if offset > max_off
        raise_plain_offset(offset, state, out_size, window_cap, 0)
      end
      if ml_len > remaining
        state.raise_limit_exceeded(out_size, ml_len.to_i64)
      end
      offset_i = offset.to_i32!
      dst = buf + out_size
      src = dst - offset_i
      copy_match_words(dst, src, offset_i, ml_len)
      out_size &+= ml_len
      unless sequence_bitstream_consumed?(reader)
        raise_bitstream_not_consumed
      end
      state.output_size = out_size
      unless literals.empty?
        state.append_slice(literals)
      end
      state.r1 = r1
      state.r2 = r2
      state.r3 = r3
    end

    @[AlwaysInline]
    private def copy_match_words(dst : Pointer(UInt8), src : Pointer(UInt8),
                                 offset : Int32, length : Int32) : Nil
      if offset >= 8
        if length <= 16
          dst.as(UInt64*)[0] = src.as(UInt64*)[0]
          (dst + 8).as(UInt64*)[0] = (src + 8).as(UInt64*)[0]
          return
        end
        copy_match_wide(dst, src, offset, length)
        return
      end
      copy_match_overlap(dst, src, offset, length)
    end

    @[AlwaysInline]
    private def copy_match_wide(dst : Pointer(UInt8), src : Pointer(UInt8),
                                offset : Int32, length : Int32) : Nil
      if length <= 32
        dst.as(UInt64*)[0] = src.as(UInt64*)[0]
        (dst + 8).as(UInt64*)[0] = (src + 8).as(UInt64*)[0]
        (dst + 16).as(UInt64*)[0] = (src + 16).as(UInt64*)[0]
        (dst + 24).as(UInt64*)[0] = (src + 24).as(UInt64*)[0]
        return
      end
      if length <= 64
        dst.as(UInt64*)[0] = src.as(UInt64*)[0]
        (dst + 8).as(UInt64*)[0] = (src + 8).as(UInt64*)[0]
        (dst + 16).as(UInt64*)[0] = (src + 16).as(UInt64*)[0]
        (dst + 24).as(UInt64*)[0] = (src + 24).as(UInt64*)[0]
        (dst + 32).as(UInt64*)[0] = (src + 32).as(UInt64*)[0]
        (dst + 40).as(UInt64*)[0] = (src + 40).as(UInt64*)[0]
        (dst + 48).as(UInt64*)[0] = (src + 48).as(UInt64*)[0]
        (dst + 56).as(UInt64*)[0] = (src + 56).as(UInt64*)[0]
        return
      end
      if offset == 16
        w0 = src.as(UInt64*)[0]
        w1 = (src + 8).as(UInt64*)[0]
        i = 0
        while i < length
          (dst + i).as(UInt64*)[0] = w0
          (dst + i + 8).as(UInt64*)[0] = w1
          i &+= 16
        end
        return
      end
      if offset == 8
        w = src.as(UInt64*)[0]
        i = 0
        while i < length
          (dst + i).as(UInt64*)[0] = w
          i &+= 8
        end
        return
      end
      if offset >= 32
        i = 0
        while i < length
          w0 = (src + i).as(UInt64*)[0]
          w1 = (src + i + 8).as(UInt64*)[0]
          w2 = (src + i + 16).as(UInt64*)[0]
          w3 = (src + i + 24).as(UInt64*)[0]
          (dst + i).as(UInt64*)[0] = w0
          (dst + i + 8).as(UInt64*)[0] = w1
          (dst + i + 16).as(UInt64*)[0] = w2
          (dst + i + 24).as(UInt64*)[0] = w3
          i &+= 32
        end
        return
      end
      if offset >= 16
        i = 0
        while i < length
          w0 = (src + i).as(UInt64*)[0]
          w1 = (src + i + 8).as(UInt64*)[0]
          (dst + i).as(UInt64*)[0] = w0
          (dst + i + 8).as(UInt64*)[0] = w1
          i &+= 16
        end
        return
      end
      i = 0
      while i < length
        (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
        i &+= 8
      end
    end

    @[AlwaysInline]
    private def copy_match_overlap(dst : Pointer(UInt8), src : Pointer(UInt8), # ameba:disable Metrics/CyclomaticComplexity
                                   offset : Int32, length : Int32) : Nil
      if offset >= length
        i = 0
        while i &+ 8 <= length
          (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
          i &+= 8
        end
        if i &+ 4 <= length
          (dst + i).as(UInt32*)[0] = (src + i).as(UInt32*)[0]
          i &+= 4
        end
        if i &+ 2 <= length
          (dst + i).as(UInt16*)[0] = (src + i).as(UInt16*)[0]
          i &+= 2
        end
        dst[i] = src[i] if i < length
        return
      end
      if offset == 1
        Slice.new(dst, length).fill(src[0])
        return
      end
      if offset == 2 || offset == 4
        word = if offset == 2
                 v = src.as(UInt16*)[0].to_u64
                 v | (v << 16) | (v << 32) | (v << 48)
               else
                 v = src.as(UInt32*)[0].to_u64
                 v | (v << 32)
               end
        i = 0
        while i &+ 8 <= length
          (dst + i).as(UInt64*)[0] = word
          i &+= 8
        end
        while i < length
          dst[i] = dst[i &- offset]
          i &+= 1
        end
        return
      end
      i = 0
      while i &+ 8 <= length
        (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
        j = i &+ offset
        limit = i &+ 8
        while j < limit
          dst[j] = dst[j &- offset]
          j &+= 1
        end
        i &+= 8
      end
      while i < length
        dst[i] = src[i]
        i &+= 1
      end
    end

    @[AlwaysInline]
    private def sequence_bitstream_consumed?(reader : SequenceBitReader) : Bool
      reader.bits_remaining == 0 && !reader.overread?
    end

    @[NoInline]
    private def raise_sequence_overread : NoReturn
      raise CorruptionError.new("sequence bitstream overread")
    end

    @[NoInline]
    private def raise_literals_overflow : NoReturn
      raise CorruptionError.new("literals length exceeds literals buffer")
    end

    @[NoInline]
    private def raise_invalid_repeat_offset : NoReturn
      raise CorruptionError.new("invalid repeat offset")
    end

    @[NoInline]
    private def raise_bitstream_not_consumed : NoReturn
      raise CorruptionError.new("sequence bitstream not fully consumed")
    end

    @[NoInline]
    private def raise_plain_offset(offset : UInt64, state : FrameState,
                                   out_size : Int32, window_size : UInt64,
                                   pending : Int32) : NoReturn
      state.output_size = out_size
      check_plain_offset(offset, state, window_size, pending)
      raise CorruptionError.new("invalid match offset #{offset}")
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
          if r1 <= 1
            raise_invalid_repeat_offset
          end
          offset = r1 - 1
          {offset, offset, r1, r2}
        else
          {r3, r3, r1, r2}
        end
      end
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
        if offset > state.window_size &&
           state.decoded_in_frame + pending.to_u64 > state.window_size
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
      cache = table_cache_for(kind)
      if hit = cache.lookup(slice)
        table, consumed = hit
        return {table, cursor + consumed}
      end
      symbols_buf = table_symbols_buffer(max_accuracy_log)
      next_buf = table_next_buffer
      needed = 1 << max_accuracy_log
      entries_buf = Slice(FSE::Entry).new(
        GC.malloc_atomic(needed * sizeof(FSE::Entry)).as(FSE::Entry*), needed)
      table, consumed = FSE.read_table_description_into(slice, max_symbol, max_accuracy_log,
        entries_buf, symbols_buf, next_buf)
      if consumed <= 0 || consumed > slice.size
        raise CorruptionError.new("invalid #{kind} FSE table size")
      end
      cache.store(slice[0, consumed].dup, table)
      {table, cursor + consumed}
    end

    private def table_cache_for(kind : Symbol) : TableCache(FSE::DecodeTable)
      case kind
      when :ll then @ll_cache
      when :of then @of_cache
      else          @ml_cache
      end
    end

    private def table_symbols_buffer(max_accuracy_log : Int32) : Slice(Int32)
      needed = 1 << max_accuracy_log
      if @table_symbols_buf.size < needed
        @table_symbols_buf = Slice(Int32).new(needed)
      end
      @table_symbols_buf
    end

    private def table_next_buffer : Slice(Int32)
      if @table_next_buf.size < 64
        @table_next_buf = Slice(Int32).new(64)
      end
      @table_next_buf
    end

    private def repeat_table(previous : FSE::DecodeTable?, kind : Symbol) : FSE::DecodeTable
      if previous.nil?
        raise CorruptionError.new("repeat mode without previous #{kind} table")
      end
      previous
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
