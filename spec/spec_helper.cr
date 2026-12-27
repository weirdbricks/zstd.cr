require "minitest/autorun"
require "../src/zstd"

# Shared spec helpers. minitest assertion methods live on test classes,
# so helpers that assert must be instance methods of the test classes
# rather than top-level defs.
module SpecHelpers
  def bytes_of(source : String) : Bytes
    source.to_slice.dup
  end

  def random_bytes(size : Int32, seed : UInt64 = 42_u64) : Bytes
    rng = Random.new(seed)
    Bytes.new(size) { rng.rand(256).to_u8 }
  end

  # Returns the path to the `zstd` CLI, or nil when it is not installed or
  # CLI-dependent specs are disabled with `ZSTD_SKIP_CLI=1`.
  def zstd_cli : String?
    return if ENV["ZSTD_SKIP_CLI"]? == "1"
    Process.find_executable("zstd")
  end

  def zstd_cli_compress(data : Bytes, args : Array(String) = [] of String) : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    input = IO::Memory.new(data)
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(exe, ["-q", "-c"] + args, input: input,
      output: output, error: error)
    unless status.success?
      raise "zstd failed (#{status.exit_code}): #{error}"
    end
    output.to_slice.dup
  end

  def zstd_cli_decompress(data : Bytes) : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    input = IO::Memory.new(data)
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(exe, ["-q", "-d", "-c"], input: input,
      output: output, error: error)
    unless status.success?
      raise "zstd -d failed (#{status.exit_code}): #{error}"
    end
    output.to_slice.dup
  end
end

class Minitest::Spec
  include SpecHelpers
end
