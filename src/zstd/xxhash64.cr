module Zstd::XXH64
  LITTLE_ENDIAN = (Bytes[1_u8, 0_u8, 0_u8, 0_u8].to_unsafe.as(UInt32*))[0] == 1_u32

  PRIME64_1 = 0x9E3779B185EBCA87_u64
  PRIME64_2 = 0xC2B2AE3D27D4EB4F_u64
  PRIME64_3 = 0x165667B19E3779F9_u64
  PRIME64_4 = 0x85EBCA77C2B2AE63_u64
  PRIME64_5 = 0x27D4EB2F165667C5_u64

  # One-shot digest. Unlike `State#update` + `State#digest` this keeps
  # the four accumulators in locals and unrolls the stripe loop four
  # stripes (128 bytes) per iteration, so the accumulators live in
  # registers instead of being written to instance variables every
  # stripe. The endianness check is kept outside the loops (raw
  # little-endian loads inside; the generic path goes through `State`)
  # so no per-load fallback code bloats the hot loop. Results are
  # identical to the incremental path for every input size and seed.
  def self.digest(data : Bytes, seed : UInt64 = 0_u64) : UInt64
    size = data.size
    if size < 32
      return finalize_tail(seed &+ PRIME64_5 &+ size.to_u64, data, 0, size)
    end
    unless LITTLE_ENDIAN
      state = State.new(seed)
      state.update(data)
      return state.digest
    end
    ptr = data.to_unsafe
    v1 = seed &+ PRIME64_1 &+ PRIME64_2
    v2 = seed &+ PRIME64_2
    v3 = seed
    v4 = seed &- PRIME64_1
    offset = 0
    while offset + 128 <= size
      v1 = round(v1, (ptr + offset).as(UInt64*)[0])
      v2 = round(v2, (ptr + offset + 8).as(UInt64*)[0])
      v3 = round(v3, (ptr + offset + 16).as(UInt64*)[0])
      v4 = round(v4, (ptr + offset + 24).as(UInt64*)[0])
      v1 = round(v1, (ptr + offset + 32).as(UInt64*)[0])
      v2 = round(v2, (ptr + offset + 40).as(UInt64*)[0])
      v3 = round(v3, (ptr + offset + 48).as(UInt64*)[0])
      v4 = round(v4, (ptr + offset + 56).as(UInt64*)[0])
      v1 = round(v1, (ptr + offset + 64).as(UInt64*)[0])
      v2 = round(v2, (ptr + offset + 72).as(UInt64*)[0])
      v3 = round(v3, (ptr + offset + 80).as(UInt64*)[0])
      v4 = round(v4, (ptr + offset + 88).as(UInt64*)[0])
      v1 = round(v1, (ptr + offset + 96).as(UInt64*)[0])
      v2 = round(v2, (ptr + offset + 104).as(UInt64*)[0])
      v3 = round(v3, (ptr + offset + 112).as(UInt64*)[0])
      v4 = round(v4, (ptr + offset + 120).as(UInt64*)[0])
      offset += 128
    end
    while offset + 32 <= size
      v1 = round(v1, (ptr + offset).as(UInt64*)[0])
      v2 = round(v2, (ptr + offset + 8).as(UInt64*)[0])
      v3 = round(v3, (ptr + offset + 16).as(UInt64*)[0])
      v4 = round(v4, (ptr + offset + 24).as(UInt64*)[0])
      offset += 32
    end
    h = rotl(v1, 1) &+ rotl(v2, 7) &+ rotl(v3, 12) &+ rotl(v4, 18)
    h = merge_round(h, v1)
    h = merge_round(h, v2)
    h = merge_round(h, v3)
    h = merge_round(h, v4)
    finalize_tail(h &+ size.to_u64, data, offset, size)
  end

  # Tail processing and avalanche: consumes the bytes in [*start*,
  # *size*) exactly like the reference algorithm, then finalizes.
  @[AlwaysInline]
  private def self.finalize_tail(h : UInt64, data : Bytes, start : Int32,
                                 size : Int32) : UInt64
    offset = start
    while size - offset >= 8
      k1 = round(0_u64, read64(data, offset))
      h ^= k1
      h = rotl(h, 27) &* PRIME64_1 &+ PRIME64_4
      offset += 8
    end
    if size - offset >= 4
      h ^= read32(data, offset).to_u64 &* PRIME64_1
      h = rotl(h, 23) &* PRIME64_2 &+ PRIME64_3
      offset += 4
    end
    while offset < size
      h ^= data[offset].to_u64 &* PRIME64_5
      h = rotl(h, 11) &* PRIME64_1
      offset += 1
    end
    h ^= h >> 33
    h = h &* PRIME64_2
    h ^= h >> 29
    h = h &* PRIME64_3
    h ^= h >> 32
    h
  end

  @[AlwaysInline]
  private def self.rotl(value : UInt64, count : Int32) : UInt64
    (value << count) | (value >> (64 - count))
  end

  @[AlwaysInline]
  private def self.round(acc : UInt64, input : UInt64) : UInt64
    acc = acc &+ (input &* PRIME64_2)
    rotl(acc, 31) &* PRIME64_1
  end

  @[AlwaysInline]
  private def self.merge_round(acc : UInt64, val : UInt64) : UInt64
    val = round(0_u64, val)
    acc ^= val
    acc = acc &* PRIME64_1 &+ PRIME64_4
    acc
  end

  @[AlwaysInline]
  private def self.read64(data : Bytes, offset : Int32) : UInt64
    if LITTLE_ENDIAN
      ptr = data.to_unsafe + offset
      ptr.as(UInt64*)[0]
    else
      value = 0_u64
      i = 0
      while i < 8
        value |= data[offset + i].to_u64 << (8 * i)
        i += 1
      end
      value
    end
  end

  @[AlwaysInline]
  private def self.read32(data : Bytes, offset : Int32) : UInt32
    if LITTLE_ENDIAN
      ptr = data.to_unsafe + offset
      ptr.as(UInt32*)[0]
    else
      value = 0_u32
      i = 0
      while i < 4
        value |= data[offset + i].to_u32 << (8 * i)
        i += 1
      end
      value
    end
  end

  class State
    def initialize(seed : UInt64 = 0_u64)
      @seed = seed
      @buffer = Bytes.new(32)
      @buffered = 0
      @total_len = 0_u64
      @v1 = 0_u64
      @v2 = 0_u64
      @v3 = 0_u64
      @v4 = 0_u64
      reset_accumulators(seed)
    end

    def reset(seed : UInt64 = 0_u64) : Nil
      @seed = seed
      @buffered = 0
      @total_len = 0_u64
      reset_accumulators(seed)
    end

    # Incremental update. The bulk loop keeps the four accumulators in
    # locals (written back at the end) and unrolls four stripes per
    # iteration with raw little-endian loads, matching `self.digest`'s
    # throughput for large chunks. The endianness check stays outside
    # the loop: the generic path uses `process_stripe` per stripe.
    def update(data : Bytes) : Nil
      return if data.empty?
      @total_len = @total_len &+ data.size.to_u64
      size = data.size
      offset = 0
      if @buffered > 0
        take = Math.min(size, 32 - @buffered)
        @buffer[@buffered, take].copy_from(data[0, take])
        @buffered += take
        offset += take
        if @buffered < 32
          return
        end
        process_stripe(@buffer, 0)
        @buffered = 0
      end
      if size - offset >= 32
        if LITTLE_ENDIAN
          ptr = data.to_unsafe
          v1 = @v1
          v2 = @v2
          v3 = @v3
          v4 = @v4
          while offset + 128 <= size
            v1 = round(v1, (ptr + offset).as(UInt64*)[0])
            v2 = round(v2, (ptr + offset + 8).as(UInt64*)[0])
            v3 = round(v3, (ptr + offset + 16).as(UInt64*)[0])
            v4 = round(v4, (ptr + offset + 24).as(UInt64*)[0])
            v1 = round(v1, (ptr + offset + 32).as(UInt64*)[0])
            v2 = round(v2, (ptr + offset + 40).as(UInt64*)[0])
            v3 = round(v3, (ptr + offset + 48).as(UInt64*)[0])
            v4 = round(v4, (ptr + offset + 56).as(UInt64*)[0])
            v1 = round(v1, (ptr + offset + 64).as(UInt64*)[0])
            v2 = round(v2, (ptr + offset + 72).as(UInt64*)[0])
            v3 = round(v3, (ptr + offset + 80).as(UInt64*)[0])
            v4 = round(v4, (ptr + offset + 88).as(UInt64*)[0])
            v1 = round(v1, (ptr + offset + 96).as(UInt64*)[0])
            v2 = round(v2, (ptr + offset + 104).as(UInt64*)[0])
            v3 = round(v3, (ptr + offset + 112).as(UInt64*)[0])
            v4 = round(v4, (ptr + offset + 120).as(UInt64*)[0])
            offset += 128
          end
          while offset + 32 <= size
            v1 = round(v1, (ptr + offset).as(UInt64*)[0])
            v2 = round(v2, (ptr + offset + 8).as(UInt64*)[0])
            v3 = round(v3, (ptr + offset + 16).as(UInt64*)[0])
            v4 = round(v4, (ptr + offset + 24).as(UInt64*)[0])
            offset += 32
          end
          @v1 = v1
          @v2 = v2
          @v3 = v3
          @v4 = v4
        else
          while offset + 32 <= size
            process_stripe(data, offset)
            offset += 32
          end
        end
      end
      if offset < size
        rem = size - offset
        @buffer[0, rem].copy_from(data[offset, rem])
        @buffered = rem
      end
      nil
    end

    def digest : UInt64
      if @total_len >= 32
        h = rotl(@v1, 1) &+ rotl(@v2, 7) &+ rotl(@v3, 12) &+ rotl(@v4, 18)
        h = merge_round(h, @v1)
        h = merge_round(h, @v2)
        h = merge_round(h, @v3)
        h = merge_round(h, @v4)
      else
        h = @seed &+ PRIME64_5
      end
      h = h &+ @total_len
      len = @buffered
      offset = 0
      while len - offset >= 8
        k1 = round(0_u64, read64(@buffer, offset))
        h ^= k1
        h = rotl(h, 27) &* PRIME64_1 &+ PRIME64_4
        offset += 8
      end
      if len - offset >= 4
        h ^= read32(@buffer, offset).to_u64 &* PRIME64_1
        h = rotl(h, 23) &* PRIME64_2 &+ PRIME64_3
        offset += 4
      end
      while offset < len
        h ^= @buffer[offset].to_u64 &* PRIME64_5
        h = rotl(h, 11) &* PRIME64_1
        offset += 1
      end
      h ^= h >> 33
      h = h &* PRIME64_2
      h ^= h >> 29
      h = h &* PRIME64_3
      h ^= h >> 32
      h
    end

    @[AlwaysInline]
    private def reset_accumulators(seed : UInt64) : Nil
      @v1 = seed &+ PRIME64_1 &+ PRIME64_2
      @v2 = seed &+ PRIME64_2
      @v3 = seed
      @v4 = seed &- PRIME64_1
    end

    @[AlwaysInline]
    private def process_stripe(data : Bytes, offset : Int32) : Nil
      @v1 = round(@v1, read64(data, offset))
      @v2 = round(@v2, read64(data, offset + 8))
      @v3 = round(@v3, read64(data, offset + 16))
      @v4 = round(@v4, read64(data, offset + 24))
    end

    @[AlwaysInline]
    private def rotl(value : UInt64, count : Int32) : UInt64
      (value << count) | (value >> (64 - count))
    end

    @[AlwaysInline]
    private def round(acc : UInt64, input : UInt64) : UInt64
      acc = acc &+ (input &* PRIME64_2)
      rotl(acc, 31) &* PRIME64_1
    end

    @[AlwaysInline]
    private def merge_round(acc : UInt64, val : UInt64) : UInt64
      val = round(0_u64, val)
      acc ^= val
      acc = acc &* PRIME64_1 &+ PRIME64_4
      acc
    end

    @[AlwaysInline]
    private def read64(data : Bytes, offset : Int32) : UInt64
      if LITTLE_ENDIAN
        ptr = data.to_unsafe + offset
        ptr.as(UInt64*)[0]
      else
        value = 0_u64
        i = 0
        while i < 8
          value |= data[offset + i].to_u64 << (8 * i)
          i += 1
        end
        value
      end
    end

    @[AlwaysInline]
    private def read32(data : Bytes, offset : Int32) : UInt32
      if LITTLE_ENDIAN
        ptr = data.to_unsafe + offset
        ptr.as(UInt32*)[0]
      else
        value = 0_u32
        i = 0
        while i < 4
          value |= data[offset + i].to_u32 << (8 * i)
          i += 1
        end
        value
      end
    end
  end
end
