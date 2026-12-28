require "./spec_helper"

class EncoderPlanCacheProbe < Zstd::Encoder
  def cache_hits : Int32
    plan_cache_hits
  end
end

describe "Zstd::Encoder per-block FSE plan cache (issue 90)" do
  it "reuses cached chain-path plans for identical repeated blocks" do
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x9090_u64)
    io = IO::Memory.new
    while io.pos < 64 * 1024
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 64 * 1024].dup
    encoder = EncoderPlanCacheProbe.new(level: 4, checksum: false)
    first = encoder.compress(data)
    hits_after_first = encoder.cache_hits
    second = encoder.compress(data)
    assert_equal first, second, "cached planning is deterministic"
    assert encoder.cache_hits > hits_after_first,
      "second compress should hit the cached FSE plan (hits #{hits_after_first} -> #{encoder.cache_hits})"
    assert_equal data, Zstd.decompress(second), "cached frame roundtrip"
  end

  it "reuses cached fused-path plans across blocks with a repeat table" do
    pattern = Bytes.new(1024) { |i| ((i * 31 + i // 7) % 23).to_u8 }
    data = Bytes.new(128 * 1024) { |i| pattern[i % pattern.size] }
    encoder = EncoderPlanCacheProbe.new(level: 1, checksum: false)
    first = encoder.compress(data)
    hits_after_first = encoder.cache_hits
    second = encoder.compress(data)
    assert_equal first, second, "cached fused planning is deterministic"
    assert encoder.cache_hits > hits_after_first,
      "second compress should hit the cached fused plan"
    assert_equal data, Zstd.decompress(second), "cached fused frame roundtrip"
  end
end
