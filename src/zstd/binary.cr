module Zstd
  @[AlwaysInline]
  def self.read_u16_le(data : Bytes, offset : Int32) : UInt16
    data[offset].to_u16 | (data[offset + 1].to_u16 << 8)
  end

  @[AlwaysInline]
  def self.read_u24_le(data : Bytes, offset : Int32) : UInt32
    data[offset].to_u32 | (data[offset + 1].to_u32 << 8) |
      (data[offset + 2].to_u32 << 16)
  end

  @[AlwaysInline]
  def self.read_u32_le(data : Bytes, offset : Int32) : UInt32
    data[offset].to_u32 | (data[offset + 1].to_u32 << 8) |
      (data[offset + 2].to_u32 << 16) | (data[offset + 3].to_u32 << 24)
  end

  @[AlwaysInline]
  def self.read_u64_le(data : Bytes, offset : Int32) : UInt64
    read_u32_le(data, offset).to_u64 | (read_u32_le(data, offset + 4).to_u64 << 32)
  end

  @[AlwaysInline]
  def self.write_u16_le(io : IO, value : UInt16) : Nil
    io.write_byte((value & 0xFF).to_u8)
    io.write_byte(((value >> 8) & 0xFF).to_u8)
  end

  @[AlwaysInline]
  def self.write_u24_le(io : IO, value : UInt32) : Nil
    io.write_byte((value & 0xFF).to_u8)
    io.write_byte(((value >> 8) & 0xFF).to_u8)
    io.write_byte(((value >> 16) & 0xFF).to_u8)
  end

  @[AlwaysInline]
  def self.write_u32_le(io : IO, value : UInt32) : Nil
    io.write_byte((value & 0xFF).to_u8)
    io.write_byte(((value >> 8) & 0xFF).to_u8)
    io.write_byte(((value >> 16) & 0xFF).to_u8)
    io.write_byte(((value >> 24) & 0xFF).to_u8)
  end

  @[AlwaysInline]
  def self.write_u64_le(io : IO, value : UInt64) : Nil
    write_u32_le(io, (value & 0xFFFFFFFF).to_u32)
    write_u32_le(io, ((value >> 32) & 0xFFFFFFFF).to_u32)
  end
end
