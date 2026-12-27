require "./zstd/errors"
require "./zstd/constants"
require "./zstd/binary"
require "./zstd/xxhash64"
require "./zstd/bitstream"
require "./zstd/fse"
require "./zstd/huffman"
require "./zstd/frame_header"
require "./zstd/dictionary"
require "./zstd/streaming_status"
require "./zstd/decoder"
require "./zstd/streaming_decoder"
require "./zstd/encoder"
require "./zstd/streaming_encoder"
require "./zstd/libzstd_compat"

module Zstd
  # Shard version of this library (from `shard.yml`, via the `shards`
  # version macro at compile time). Note this is the version of this
  # pure-Crystal library, not of any libzstd build — there is none.
  VERSION = {{ `shards version "#{__DIR__}"`.chomp.stringify }}

  # Whether this library can compress/decompress.
  #
  # Always `true`: this is a pure-Crystal implementation with no C
  # bindings, no dynamic loading, and no runtime dependency on
  # libzstd, so there is no "library not found" failure mode. It
  # exists for consumer-negotiation parity with code that loads
  # libzstd dynamically (e.g. openrsync-crystal-core's loader), which
  # can gate on `Zstd.available?` instead of a load-probe result and
  # drop libzstd-missing skip conditions entirely. See the
  # "Levels and capabilities" and "libzstd-shaped streaming adapter"
  # sections of the README.
  def self.available? : Bool
    true
  end

  # Lowest compression level `Encoder`/`StreamingEncoder` accept
  # (inclusive). Derived from the shared `MIN_LEVEL` constant in
  # `constants.cr`, which is the single source of truth also used by
  # encoder validation and `LibZstd.min_clevel`.
  def self.min_level : Int32
    MIN_LEVEL
  end

  # Highest compression level `Encoder`/`StreamingEncoder` accept
  # (inclusive), mirroring `MAX_LEVEL` (see `min_level`).
  def self.max_level : Int32
    MAX_LEVEL
  end

  # Default compression level (`DEFAULT_LEVEL`, currently `3`).
  def self.default_level : Int32
    DEFAULT_LEVEL
  end

  # This library's version string; identical to the `VERSION`
  # constant. (libzstd's `ZSTD_versionString()` equivalent for
  # negotiation/logging; again, a pure-Crystal shard version, not a
  # libzstd version.)
  def self.version : String
    VERSION
  end

  # Capability constants for compile-time-style negotiation; see the
  # README's "Levels and capabilities" section. These are `true` by construction:
  # streaming encoding/decoding are part of this library itself, not
  # optional add-ons that could be missing at runtime.
  SUPPORTS_STREAMING = true

  # The `Zstd::LibZstd` adapter is always compiled in alongside the
  # engine (there is no feature flag that could exclude it).
  SUPPORTS_LIBZSTD_COMPAT = true

  # *dictionary* (optional raw or formatted dictionary) seeds match
  # history with its content bytes preceding the input; dictionary
  # bytes are never emitted and the checksum/FCS cover only `data`.
  # See `Encoder`.
  def self.compress(data : Bytes, level : Int32 = DEFAULT_LEVEL,
                    checksum : Bool = true, dictionary : Bytes? = nil,
                    workers : Int32 = 1) : Bytes
    Encoder.new(level: level, checksum: checksum,
      dictionary: dictionary, workers: workers).compress(data)
  end

  def self.compress(data : String, level : Int32 = DEFAULT_LEVEL,
                    checksum : Bool = true, dictionary : Bytes? = nil,
                    workers : Int32 = 1) : Bytes
    compress(data.to_slice, level: level, checksum: checksum,
      dictionary: dictionary, workers: workers)
  end

  # *dictionary* (optional raw or formatted dictionary) seeds match
  # history with its content bytes preceding every frame's output;
  # dictionary bytes are not counted in the output, `max_size`, FCS,
  # or checksum. See `Decoder`/`StreamingDecoder` for window semantics
  # and errors.
  def self.decompress(data : Bytes, max_size : Int32? = nil,
                      max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                      verify_checksum : Bool = true,
                      dictionary : Bytes? = nil) : Bytes
    Decoder.new(max_size: max_size, max_window_size: max_window_size,
      verify_checksum: verify_checksum, dictionary: dictionary).decompress(data)
  end

  def self.decompress(data : String, max_size : Int32? = nil,
                      max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                      verify_checksum : Bool = true,
                      dictionary : Bytes? = nil) : Bytes
    decompress(data.to_slice, max_size: max_size,
      max_window_size: max_window_size, verify_checksum: verify_checksum,
      dictionary: dictionary)
  end

  # Decode all frames in *data* into *output*, returning the total bytes
  # written. Note this is not bounded-memory streaming: each standard
  # frame is decoded and validated (checksum/FCS) as a whole before being
  # written, so peak memory is O(frame size) and a corrupt or truncated
  # frame produces no partial writes (earlier complete frames may already
  # have been written). Use `Zstd::StreamingDecoder` for bounded memory.
  def self.decompress_to_io(data : Bytes, output : IO, max_size : Int32? = nil,
                            max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                            verify_checksum : Bool = true,
                            dictionary : Bytes? = nil) : UInt64
    Decoder.new(max_size: max_size, max_window_size: max_window_size,
      verify_checksum: verify_checksum, dictionary: dictionary).decompress_to_io(data, output)
  end

  # Parse *data* (if any) as a raw or formatted dictionary; see
  # `Dictionary`. Returns nil for nil/empty input and raises
  # `CorruptionError` for a malformed formatted dictionary.
  def self.parsed_dictionary(data : Bytes?) : Dictionary?
    Dictionary.parse(data)
  end

  def self.frame_info(data : Bytes) : FrameHeader
    FrameHeader.parse(data)
  end

  def self.skippable_frame?(magic : UInt32) : Bool
    FrameHeader.skippable_magic?(magic)
  end
end
