module Zstd
  struct FrameHeader
    getter window_size : UInt64
    getter dictionary_id : UInt32?
    getter frame_content_size : UInt64?
    getter? single_segment : Bool
    getter? content_checksum : Bool
    getter descriptor : UInt8
    getter header_size : Int32
    getter frame_content_size_flag : UInt8
    getter dictionary_id_flag : UInt8

    def initialize(@window_size, @dictionary_id, @frame_content_size,
                   @single_segment, @content_checksum, @descriptor,
                   @header_size, @frame_content_size_flag, @dictionary_id_flag)
    end

    def checksum? : Bool
      @content_checksum
    end

    def self.skippable_magic?(magic : UInt32) : Bool
      (magic & SKIPPABLE_MAGIC_MASK) == SKIPPABLE_MAGIC_BASE
    end

    def self.parse(data : Bytes, offset : Int32 = 0) : FrameHeader
      data_size = data.size.to_i64
      start = offset.to_i64
      if start < 0 || start + 4 > data_size
        raise CorruptionError.new("truncated zstd frame magic")
      end
      magic = Zstd.read_u32_le(data, offset)
      unless magic == MAGIC
        raise CorruptionError.new("invalid zstd frame magic 0x#{magic.to_s(16)}")
      end

      pos = start + 4
      raise CorruptionError.new("truncated zstd frame header descriptor") if pos >= data_size
      descriptor = data[pos.to_i32]
      pos += 1

      fcs_flag = (descriptor >> 6) & 0x03_u8
      single_segment = (descriptor & 0x20_u8) != 0
      if (descriptor & 0x08_u8) != 0
        raise CorruptionError.new("reserved bit set in zstd frame header")
      end
      content_checksum = (descriptor & 0x04_u8) != 0
      did_flag = descriptor & 0x03_u8

      window_size = 0_u64
      unless single_segment
        raise CorruptionError.new("truncated zstd window descriptor") if pos >= data_size
        window_size = parse_window_descriptor(data[pos.to_i32])
        pos += 1
      end

      did_size = dictionary_id_field_size(did_flag).to_i64
      raise CorruptionError.new("truncated zstd dictionary id") if pos + did_size > data_size
      dictionary_id = read_dictionary_id(data, pos.to_i32, did_size.to_i32)
      pos += did_size

      fcs_size = content_size_field_size(fcs_flag, single_segment).to_i64
      raise CorruptionError.new("truncated zstd frame content size") if pos + fcs_size > data_size
      frame_content_size = read_content_size(data, pos.to_i32, fcs_size.to_i32)
      pos += fcs_size

      if single_segment
        # `content_size_field_size` returns at least 1 for single-segment
        # frames, so `read_content_size` always produced a value above.
        window_size = frame_content_size.as(UInt64)
      end

      FrameHeader.new(window_size, dictionary_id, frame_content_size,
        single_segment, content_checksum, descriptor, (pos - start).to_i32,
        fcs_flag, did_flag)
    end

    private def self.parse_window_descriptor(wd : UInt8) : UInt64
      exponent = (wd >> 3).to_i
      mantissa = (wd & 0x07_u8).to_i
      window_log = 10 + exponent
      window_base = 1_u64 << window_log
      window_base + (window_base >> 3) * mantissa.to_u64
    end

    private def self.dictionary_id_field_size(flag : UInt8) : Int32
      case flag
      when 0_u8 then 0
      when 1_u8 then 1
      when 2_u8 then 2
      else           4
      end
    end

    private def self.read_dictionary_id(data : Bytes, pos : Int32, size : Int32) : UInt32?
      case size
      when 0 then nil
      when 1 then data[pos].to_u32
      when 2 then Zstd.read_u16_le(data, pos).to_u32
      else        Zstd.read_u32_le(data, pos)
      end
    end

    private def self.content_size_field_size(flag : UInt8, single_segment : Bool) : Int32
      return single_segment ? 1 : 0 if flag == 0_u8
      case flag
      when 1_u8 then 2
      when 2_u8 then 4
      else           8
      end
    end

    private def self.read_content_size(data : Bytes, pos : Int32, size : Int32) : UInt64?
      case size
      when 0 then nil
      when 1 then data[pos].to_u64
      when 2 then Zstd.read_u16_le(data, pos).to_u64 + 256_u64
      when 4 then Zstd.read_u32_le(data, pos).to_u64
      else        Zstd.read_u64_le(data, pos)
      end
    end
  end
end
