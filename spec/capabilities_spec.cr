require "./spec_helper"

describe "Zstd capability negotiation helpers" do
  it "reports available unconditionally for the pure-Crystal library" do
    assert(Zstd.available?, "pure-Crystal library is always available")
    assert_equal(true, Zstd.available?, "available? is true")
    assert(Zstd::SUPPORTS_STREAMING, "streaming is always compiled in")
    assert(Zstd::SUPPORTS_LIBZSTD_COMPAT, "libzstd-shaped adapter is always compiled in")
  end

  it "reports min and max levels matching the shared constants" do
    assert_equal(-131_072, Zstd.min_level, "min level value")
    assert_equal(22, Zstd.max_level, "max level value")
    assert_equal(Zstd::MIN_LEVEL, Zstd.min_level, "min level mirrors MIN_LEVEL")
    assert_equal(Zstd::MAX_LEVEL, Zstd.max_level, "max level mirrors MAX_LEVEL")
    assert(Zstd.min_level < Zstd.default_level, "default above min")
    assert(Zstd.default_level < Zstd.max_level, "default below max")
  end

  it "agrees with LibZstd min_clevel and max_clevel" do
    assert_equal(Zstd::LibZstd.min_clevel, Zstd.min_level, "min matches LibZstd")
    assert_equal(Zstd::LibZstd.max_clevel, Zstd.max_level, "max matches LibZstd")
  end

  it "reports the default level matching DEFAULT_LEVEL" do
    assert_equal(3, Zstd.default_level, "default level value")
    assert_equal(Zstd::DEFAULT_LEVEL, Zstd.default_level, "default mirrors constant")
  end

  it "reports a version matching the VERSION constant" do
    assert_equal(Zstd::VERSION, Zstd.version, "version method mirrors VERSION")
    assert(!Zstd.version.empty?, "version is non-empty")
    assert(Zstd.version.is_a?(String), "version is a String")
  end

  it "accepts encoders constructed at the min and max levels" do
    assert_equal(Zstd.min_level, Zstd::Encoder.new(level: Zstd.min_level).level,
      "encoder accepts min level")
    assert_equal(Zstd.max_level, Zstd::Encoder.new(level: Zstd.max_level).level,
      "encoder accepts max level")
    assert_equal(Zstd.min_level,
      Zstd::StreamingEncoder.new(level: Zstd.min_level).level,
      "streaming encoder accepts min level")
    assert_equal(Zstd.max_level,
      Zstd::StreamingEncoder.new(level: Zstd.max_level).level,
      "streaming encoder accepts max level")
  end

  it "rejects levels just outside the reported range" do
    assert_raises(ArgumentError) { Zstd::Encoder.new(level: Zstd.min_level - 1) }
    assert_raises(ArgumentError) { Zstd::Encoder.new(level: Zstd.max_level + 1) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(level: Zstd.min_level - 1) }
    assert_raises(ArgumentError) { Zstd::StreamingEncoder.new(level: Zstd.max_level + 1) }
  end

  it "clamps-or-rejects consistently through the public compress entry point" do
    assert_raises(ArgumentError) { Zstd.compress("x", level: Zstd.max_level + 1) }
    assert_raises(ArgumentError) { Zstd.compress("x", level: Zstd.min_level - 1) }
    assert_equal(Zstd.min_level,
      -1_000_000.clamp(Zstd.min_level, Zstd.max_level), "clamp below min")
    assert_equal(Zstd.max_level,
      1_000_000.clamp(Zstd.min_level, Zstd.max_level), "clamp above max")
  end

  it "compresses and roundtrips at both boundary levels" do
    data = bytes_of("boundary level payload " * 20)
    low = Zstd.compress(data, level: Zstd.min_level)
    high = Zstd.compress(data, level: Zstd.max_level)
    assert_equal(data, Zstd.decompress(low), "min-level frame roundtrips")
    assert_equal(data, Zstd.decompress(high), "max-level frame roundtrips")
  end
end
