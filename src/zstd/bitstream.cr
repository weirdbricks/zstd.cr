module Zstd
  class BitReader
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

    def read_bits(count : Int32) : UInt32
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 32
      return 0_u32 if count == 0
      value = peek_bits(count)
      if count > @bits_remaining
        @overread = true
        @bits_remaining = 0
      else
        @bits_remaining -= count
      end
      value
    end

    def peek_bits(count : Int32) : UInt32
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 32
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

    def skip_bits(count : Int32) : Nil
      raise ArgumentError.new("negative bit count") if count < 0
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

    private def extract(start : Int32, count : Int32) : UInt32
      return 0_u32 if count == 0
      byte_index = start >> 3
      bit_offset = start & 7
      needed = bit_offset + count
      bytes_needed = (needed + 7) >> 3
      word = 0_u64
      i = 0
      while i < bytes_needed
        idx = byte_index + i
        if idx < @data.size
          word |= @data[idx].to_u64 << (8 * i)
        end
        i += 1
      end
      mask = (1_u64 << count) - 1_u64
      ((word >> bit_offset) & mask).to_u32
    end
  end

  class BitWriter
    @finished : Bytes?

    def initialize
      @bytes = Array(UInt8).new
      @bit_pos = 0
      @finished = nil
    end

    def write_bits(value : UInt64, count : Int32) : Nil
      raise Error.new("bit writer already finished") if @finished
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 64
      remaining = count
      bits = value
      while remaining > 0
        byte_index = @bit_pos >> 3
        while @bytes.size <= byte_index
          @bytes << 0_u8
        end
        bit_offset = @bit_pos & 7
        take = Math.min(8 - bit_offset, remaining)
        mask = (1_u64 << take) - 1_u64
        chunk = (bits & mask).to_u8
        @bytes[byte_index] |= chunk << bit_offset
        bits >>= take
        @bit_pos += take
        remaining -= take
      end
      nil
    end

    def write_bits(value : UInt32, count : Int32) : Nil
      write_bits(value.to_u64, count)
    end

    def write_bits(value : Int32, count : Int32) : Nil
      raise ArgumentError.new("negative bit count") if count < 0
      raise ArgumentError.new("bit count too large") if count > 64
      return if count == 0
      if count == 64
        write_bits(value.to_i64.to_u64, 64)
      else
        masked = value.to_i64 & ((1_i64 << count) - 1_i64)
        write_bits(masked.to_u64, count)
      end
    end

    def write_bit(bit : Bool) : Nil
      write_bits(bit ? 1_u64 : 0_u64, 1)
    end

    def write_bit(bit : Int32) : Nil
      write_bits((bit & 1).to_u64, 1)
    end

    def finish : Bytes
      if finished = @finished
        return finished
      end
      write_bits(1_u64, 1)
      result = Bytes.new(@bytes.size) { |i| @bytes[i] }
      @finished = result
      result
    end

    def bits_written : Int32
      @bit_pos
    end
  end
end
