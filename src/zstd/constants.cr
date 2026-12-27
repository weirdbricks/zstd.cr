module Zstd
  MAGIC                = 0xFD2FB528_u32
  SKIPPABLE_MAGIC_BASE = 0x184D2A50_u32
  SKIPPABLE_MAGIC_MASK = 0xFFFFFFF0_u32
  # Formatted-dictionary magic (RFC 8878 section 5); also on `Dictionary`.
  DICTIONARY_MAGIC = 0xEC30A437_u32

  MAX_BLOCK_SIZE          = 131_072
  DEFAULT_MAX_WINDOW_SIZE = 128_u64 * 1024 * 1024
  # Compression-level bounds: the single source of truth for the
  # accepted range. `Encoder`/`StreamingEncoder` validate against
  # these, `Zstd.min_level`/`max_level` (and
  # `Zstd::LibZstd.min_clevel`/`max_clevel`) report them, and
  # `spec/capabilities_spec.cr` pins the boundary behavior.
  DEFAULT_LEVEL =        3
  MIN_LEVEL     = -131_072
  MAX_LEVEL     =       22

  module BlockType
    RAW        = 0_u8
    RLE        = 1_u8
    COMPRESSED = 2_u8
    RESERVED   = 3_u8
  end
end
