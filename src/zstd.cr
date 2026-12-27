require "./zstd/errors"
require "./zstd/constants"
require "./zstd/binary"
require "./zstd/xxhash64"
require "./zstd/bitstream"
require "./zstd/fse"
require "./zstd/huffman"
require "./zstd/frame_header"
require "./zstd/decoder"
require "./zstd/streaming_decoder"
require "./zstd/encoder"
require "./zstd/streaming_encoder"
require "./zstd/libzstd_compat"

module Zstd
  VERSION = {{ `shards version "#{__DIR__}"`.chomp.stringify }}

  def self.compress(data : Bytes, level : Int32 = DEFAULT_LEVEL,
                    checksum : Bool = true) : Bytes
    Encoder.new(level: level, checksum: checksum).compress(data)
  end

  def self.compress(data : String, level : Int32 = DEFAULT_LEVEL,
                    checksum : Bool = true) : Bytes
    compress(data.to_slice, level: level, checksum: checksum)
  end

  def self.decompress(data : Bytes, max_size : Int32? = nil,
                      max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                      verify_checksum : Bool = true) : Bytes
    Decoder.new(max_size: max_size, max_window_size: max_window_size,
      verify_checksum: verify_checksum).decompress(data)
  end

  def self.decompress(data : String, max_size : Int32? = nil,
                      max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                      verify_checksum : Bool = true) : Bytes
    decompress(data.to_slice, max_size: max_size,
      max_window_size: max_window_size, verify_checksum: verify_checksum)
  end

  def self.decompress_to_io(data : Bytes, output : IO, max_size : Int32? = nil,
                            max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                            verify_checksum : Bool = true) : UInt64
    Decoder.new(max_size: max_size, max_window_size: max_window_size,
      verify_checksum: verify_checksum).decompress_to_io(data, output)
  end

  def self.frame_info(data : Bytes) : FrameHeader
    FrameHeader.parse(data)
  end

  def self.skippable_frame?(magic : UInt32) : Bool
    FrameHeader.skippable_magic?(magic)
  end
end
