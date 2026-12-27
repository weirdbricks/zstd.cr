module Zstd
  # Host byte order, detected once. Used only to select fast native
  # word loads; the value semantics of the helpers below are always
  # little-endian regardless of host order.
  LITTLE_ENDIAN = (Bytes[1_u8, 0_u8, 0_u8, 0_u8].to_unsafe.as(UInt32*))[0] == 1_u32

  # Loads 8 bytes at *ptr* as a `UInt64` whose least-significant byte is
  # `ptr[0]` (explicit little-endian), independent of host byte order.
  # On little-endian hosts this is a single unaligned native load.
  @[AlwaysInline]
  def self.load_u64_le(ptr : Pointer(UInt8)) : UInt64
    if LITTLE_ENDIAN
      ptr.as(UInt64*)[0]
    else
      load_u64_le_bytes(ptr)
    end
  end

  # Byte-oriented little-endian 64-bit load. This is the big-endian
  # fallback for `load_u64_le` and is also directly exercised by specs
  # on little-endian hosts.
  @[AlwaysInline]
  def self.load_u64_le_bytes(ptr : Pointer(UInt8)) : UInt64
    ptr[0].to_u64 | (ptr[1].to_u64 << 8) | (ptr[2].to_u64 << 16) |
      (ptr[3].to_u64 << 24) | (ptr[4].to_u64 << 32) |
      (ptr[5].to_u64 << 40) | (ptr[6].to_u64 << 48) |
      (ptr[7].to_u64 << 56)
  end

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
