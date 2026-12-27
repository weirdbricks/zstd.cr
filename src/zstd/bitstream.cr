module Zstd
  # Extracts *count* bits (0..32) starting at bit *start* from the
  # little-endian bitstream at *ptr*, independent of host byte order.
  # The caller must ensure 8 bytes are readable at `ptr + (start >> 3)`
  # (the sequence readers use a padded scratch buffer).
  @[AlwaysInline]
  def self.extract_bits32_le(ptr : Pointer(UInt8), start : Int32, count : Int32) : UInt32
    word = load_u64_le(ptr + (start >> 3))
    ((word >> (start & 7)) & ((1_u64 << count) - 1_u64)).to_u32
  end

  class BitReader
    LITTLE_ENDIAN = Zstd::LITTLE_ENDIAN

    getter bits_remaining : Int32
    getter? overread : Bool

    def initialize(data : Bytes)
      raise CorruptionError.new("empty bitstream") if data.empty?
      last = data[data.size - 1]
      raise CorruptionError.new("bitstream end marker missing") if last == 0_u8
      marker = ((data.size - 1) * 8) + highbit(last)
      @data = data
      @bits_remaining = marker
      @overread = false
    end

    @[AlwaysInline]
    def read_bits(count : Int32) : UInt32
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 32
      return 0_u32 if count == 0
      value = peek_bits_fast(count)
      if count > @bits_remaining
        @overread = true
        @bits_remaining = 0
      else
        @bits_remaining -= count
      end
      value
    end

    @[AlwaysInline]
    def read_bits_fast(count : Int32) : UInt32
      return 0_u32 if count == 0
      cursor = @bits_remaining
      value = if count <= cursor
                extract(cursor - count, count)
              else
                available = cursor
                raw = available > 0 ? extract(0, available).to_u64 : 0_u64
                (raw << (count - available)).to_u32
              end
      remaining = cursor - count
      if remaining < 0
        @overread = true
        @bits_remaining = 0
      else
        @bits_remaining = remaining
      end
      value
    end

    @[AlwaysInline]
    def peek_bits(count : Int32) : UInt32
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 32
      return 0_u32 if count == 0
      peek_bits_fast(count)
    end

    @[AlwaysInline]
    def peek_bits_fast(count : Int32) : UInt32
      return 0_u32 if count == 0
      cursor = @bits_remaining
      if count <= cursor
        extract(cursor - count, count)
      else
        available = cursor
        raw = available > 0 ? extract(0, available).to_u64 : 0_u64
        (raw << (count - available)).to_u32
      end
    end

    @[AlwaysInline]
    def skip_bits(count : Int32) : Nil
      raise ArgumentError.new("negative bit count") if count < 0
      skip_bits_fast(count)
      nil
    end

    @[AlwaysInline]
    def skip_bits_fast(count : Int32) : Nil
      if count > @bits_remaining
        @overread = true
        @bits_remaining = 0
      else
        @bits_remaining -= count
      end
      nil
    end

    def exhausted? : Bool
      @bits_remaining == 0 && !@overread
    end

    def overflowed? : Bool
      @overread
    end

    private def highbit(byte : UInt8) : Int32
      bit = 0
      value = byte
      while value > 1_u8
        value >>= 1
        bit += 1
      end
      bit
    end

    @[AlwaysInline]
    private def extract(start : Int32, count : Int32) : UInt32
      return 0_u32 if count == 0
      byte_index = start >> 3
      bit_offset = start & 7
      mask = (1_u64 << count) - 1_u64
      size = @data.size
      ptr = @data.to_unsafe
      if byte_index + 8 <= size
        return Zstd.extract_bits32_le(ptr, start, count)
      elsif LITTLE_ENDIAN && size >= 8
        word = (ptr + size - 8).as(UInt64*)[0]
        shift = ((byte_index - (size - 8)) << 3) + bit_offset
        if shift < 64
          return ((word >> shift) & mask).to_u32
        end
      end
      needed = bit_offset + count
      bytes_needed = (needed + 7) >> 3
      word = 0_u64
      i = 0
      while i < bytes_needed
        idx = byte_index + i
        if idx < size
          word |= @data[idx].to_u64 << (8 * i)
        end
        i += 1
      end
      ((word >> bit_offset) & mask).to_u32
    end
  end

  class BitWriter
    @finished : Bytes?
    @finished_via_slice : Bool

    def initialize(initial_capacity : Int32 = 256)
      @buffer = Bytes.new(initial_capacity > 0 ? initial_capacity : 1)
      @length = 0
      @bit_buf = 0_u64
      @bit_count = 0
      @finished = nil
      @finished_via_slice = false
    end

    # Rewinds the writer for reuse, keeping the allocated buffer.
    # Any `Bytes` previously returned by `finish_slice` is invalid
    # afterwards; `finish` returns an owned copy that remains valid.
    def reset : Nil
      @length = 0
      @bit_buf = 0_u64
      @bit_count = 0
      @finished = nil
      @finished_via_slice = false
    end

    # Grows the internal buffer up front so per-flush capacity checks
    # always pass (avoids growth copies on hot encode paths).
    def reserve(bytes : Int32) : Nil
      ensure_capacity(bytes)
    end

    def write_bits(value : UInt64, count : Int32) : Nil
      raise Error.new("bit writer already finished") if @finished
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 64
      return if count == 0
      bits = value
      remaining = count
      while remaining > 32
        write_bits_small(bits & 0xFFFF_FFFF_u64, 32)
        bits >>= 32
        remaining -= 32
      end
      write_bits_small(bits, remaining)
      nil
    end

    @[AlwaysInline]
    def write_bits_fast(value : UInt64, count : Int32) : Nil
      write_bits_small(value, count)
      nil
    end

    @[AlwaysInline]
    private def write_bits_small(value : UInt64, count : Int32) : Nil
      # Both arms of the former `count == 32` special case produce the
      # same mask (`(1_u64 << 32) - 1 == 0xFFFF_FFFF`), so the select is
      # dead weight on every write; the shift/sub computes it directly.
      mask = (1_u64 << count) - 1_u64
      @bit_buf |= (value & mask) << @bit_count
      @bit_count += count
      flush_32 if @bit_count >= 32
    end

    @[AlwaysInline]
    def unsafe_buffer_ptr : Pointer(UInt8)
      @buffer.to_unsafe
    end

    @[AlwaysInline]
    def take_state : {Int32, UInt64, Int32}
      {@length, @bit_buf, @bit_count}
    end

    @[AlwaysInline]
    def restore_state(length : Int32, bit_buf : UInt64, bit_count : Int32) : Nil
      @length = length
      @bit_buf = bit_buf
      @bit_count = bit_count
    end

    @[AlwaysInline]
    def write_bits_unchecked(value : UInt64, count : Int32) : Nil
      @bit_buf |= value << @bit_count
      @bit_count += count
      if @bit_count >= 32
        pos = @length
        buf = @bit_buf
        if BitReader::LITTLE_ENDIAN
          (@buffer.to_unsafe + pos).as(UInt32*)[0] = (buf & 0xFFFF_FFFF_u64).to_u32
        else
          i = 0
          while i < 4
            @buffer[pos + i] = (buf & 0xFF_u64).to_u8
            buf >>= 8
            i += 1
          end
        end
        @length = pos + 4
        @bit_buf = buf >> 32
        @bit_count -= 32
      end
      nil
    end

    @[AlwaysInline]
    private def flush_32 : Nil
      ensure_capacity(4)
      pos = @length
      buf = @bit_buf
      if BitReader::LITTLE_ENDIAN
        (@buffer.to_unsafe + pos).as(UInt32*)[0] = (buf & 0xFFFF_FFFF_u64).to_u32
      else
        i = 0
        while i < 4
          @buffer[pos + i] = (buf & 0xFF_u64).to_u8
          buf >>= 8
          i += 1
        end
      end
      @length = pos + 4
      @bit_buf = buf >> 32
      @bit_count -= 32
      nil
    end

    @[AlwaysInline]
    private def flush_full_bytes : Nil
      bytes_to_flush = @bit_count >> 3
      return if bytes_to_flush == 0
      ensure_capacity(bytes_to_flush)
      pos = @length
      buf = @bit_buf
      i = 0
      while i < bytes_to_flush
        @buffer[pos + i] = (buf & 0xFF_u64).to_u8
        buf >>= 8
        i += 1
      end
      @length = pos + bytes_to_flush
      @bit_buf = buf
      @bit_count -= bytes_to_flush * 8
      nil
    end

    @[AlwaysInline]
    private def ensure_capacity(additional : Int32) : Nil
      needed = @length + additional
      return if needed <= @buffer.size
      new_size = @buffer.size
      new_size = 256 if new_size == 0
      while new_size < needed
        new_size *= 2
      end
      resized = Bytes.new(new_size)
      @buffer[0, @length].copy_to(resized)
      @buffer = resized
      nil
    end

    def write_bits(value : UInt32, count : Int32) : Nil
      write_bits(value.to_u64, count)
    end

    def write_bits(value : Int32, count : Int32) : Nil
      bits = value.unsafe_as(UInt32).to_u64
      bits |= 0xFFFF_FFFF_0000_0000_u64 if value < 0
      write_bits(bits, count)
    end

    def write_bit(bit : Bool) : Nil
      write_bits(bit ? 1_u64 : 0_u64, 1)
    end

    def write_bit(bit : Int32) : Nil
      write_bits((bit & 1).to_u64, 1)
    end

    # Finalizes the writer and returns an owned copy of the encoded
    # bytes that remains valid after `reset`. Idempotent; after this
    # call writes are rejected.
    def finish : Bytes
      if finished = @finished
        raise Error.new("bit writer already finalized by finish_slice") if @finished_via_slice
        return finished
      end
      finalized = finalize_bits
      result = Bytes.new(finalized.size)
      finalized.copy_to(result)
      @finished = result
      result
    end

    # Like `finish` but returns a view of the internal buffer with no
    # copy; valid only until the next `reset`. Idempotent: repeated calls
    # return the same finalized slice. After this call, writes and
    # `finish` are rejected.
    def finish_slice : Bytes
      if finished = @finished
        raise Error.new("bit writer already finished") unless @finished_via_slice
        return finished
      end
      finalized = finalize_bits
      @finished = finalized
      @finished_via_slice = true
      finalized
    end

    # Appends the end marker and flushes the remaining bits, returning a
    # view of the finalized bytes in the internal buffer. The caller is
    # responsible for caching the finalized state.
    private def finalize_bits : Bytes
      write_bits(1_u64, 1)
      flush_full_bytes
      extra = @bit_count > 0 ? 1 : 0
      ensure_capacity(extra) if extra > 0
      @buffer[@length] = (@bit_buf & 0xFF_u64).to_u8 if extra > 0
      @buffer[0, @length + extra]
    end

    def bits_written : Int32
      (@length << 3) + @bit_count
    end
  end
end
