require "./spec_helper"

class EncoderFastTierProbe < Zstd::Encoder
  def fast_path?(data : Bytes) : Bool
    fast_tier_path?(data)
  end

  def fast_dense_limit : Int32
    fast_dense_match_limit
  end
end

module EncoderFastTierSpecHelpers
  def eft_text_like(size : Int32, seed : UInt64) : Bytes
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(seed)
    io = IO::Memory.new
    while io.pos < size
      io << words[rng.rand(words.size)]
      io << ' '
    end
    io.to_slice[0, size].dup
  end
end

class Minitest::Spec
  include EncoderFastTierSpecHelpers
end

describe "Zstd::Encoder fast tier levels 2-3 (issue 105)" do
  it "routes levels 1 through 3 through the fast scanner with distinct tuning" do
    data = eft_text_like(65_536, 0x1234_u64)
    [1, 2, 3].each do |level|
      assert EncoderFastTierProbe.new(level: level).fast_path?(data),
        "level #{level} uses the fast tier"
    end
    refute EncoderFastTierProbe.new(level: 4).fast_path?(data),
      "level 4 uses the chain matcher"
    assert_equal 0, EncoderFastTierProbe.new(level: 1).fast_dense_limit
    assert_equal 12, EncoderFastTierProbe.new(level: 2).fast_dense_limit
    assert_equal 18, EncoderFastTierProbe.new(level: 3).fast_dense_limit
    assert_equal 0, EncoderFastTierProbe.new(level: 4).fast_dense_limit
  end

  it "keeps levels 2 and 3 distinct and at least 5 percent smaller than level 1" do
    data = eft_text_like(1_048_576, 0x1234_u64)
    level1 = Zstd::Encoder.new(level: 1, checksum: true).compress(data)
    level2 = Zstd::Encoder.new(level: 2, checksum: true).compress(data)
    level3 = Zstd::Encoder.new(level: 3, checksum: true).compress(data)
    [level1, level2, level3].each_with_index do |frame, index|
      assert_equal data, Zstd.decompress(frame), "level #{index + 1} roundtrip"
    end
    refute_equal level1, level2, "levels 1 and 2 are distinct"
    refute_equal level2, level3, "levels 2 and 3 are distinct"
    assert level3.size <= level2.size
    assert level2.size <= level1.size
    assert level3.size < level1.size * 95 // 100,
      "level 3 shrinks at least 5 percent versus level 1: #{level3.size} vs #{level1.size}"
  end

  it "matches a fresh encoder when reused at level 3" do
    first = eft_text_like(65_536, 0x1111_u64)
    second = eft_text_like(65_536, 0x2222_u64)
    second[16_384, 4096].copy_from(first[0, 4096])
    encoder = Zstd::Encoder.new(level: 3, checksum: true)
    encoder.compress(first)
    reused = encoder.compress(second)
    again = encoder.compress(second)
    fresh = Zstd::Encoder.new(level: 3, checksum: true).compress(second)
    assert_equal fresh, reused
    assert_equal fresh, again
    assert_equal second, Zstd.decompress(reused)
  end
end
