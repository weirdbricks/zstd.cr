require "./spec_helper"

describe "Zstd::XXH64 digest" do
  it "computes the standard empty vector" do
    assert_equal 0xEF46DB3751D8E999_u64, Zstd::XXH64.digest(Bytes.empty)
  end

  it "computes known short vectors" do
    assert_equal 0xD24EC4F1A98C6E5B_u64, Zstd::XXH64.digest(bytes_of("a"))
    assert_equal 0x44BC2CF5AD770999_u64, Zstd::XXH64.digest(bytes_of("abc"))
    assert_equal 0x26C7827D889F6DA3_u64, Zstd::XXH64.digest(bytes_of("hello"))
    assert_equal 0x8CB841DB40E6AE83_u64, Zstd::XXH64.digest(bytes_of("123456789"))
  end

  it "supports a nonzero seed" do
    data = bytes_of("hello world, this is a longer message for xxhash64")
    seeded = Zstd::XXH64.digest(data, 0x1234_u64)
    refute_equal Zstd::XXH64.digest(data), seeded
    state = Zstd::XXH64::State.new(0x1234_u64)
    state.update(data)
    assert_equal seeded, state.digest
  end

  it "matches the low 32 bits of the zstd checksum for hello" do
    data = bytes_of("hello")
    assert_equal 0x889F6DA3_u32, (Zstd::XXH64.digest(data) & 0xFFFFFFFF_u64).to_u32
  end

  it "matches zstd frame checksums for longer data" do
    skip "zstd CLI not installed" unless zstd_cli
    data = random_bytes(517, 99_u64)
    frame = zstd_cli_compress(data)
    expected = Zstd.read_u32_le(frame, frame.size - 4)
    actual = (Zstd::XXH64.digest(data) & 0xFFFFFFFF_u64).to_u32
    assert_equal expected, actual
  end
end

describe "Zstd::XXH64 State" do
  it "matches one-shot digest across chunk boundaries" do
    sizes = [0, 1, 3, 7, 8, 15, 16, 31, 32, 33, 63, 64, 65, 127, 128, 129, 300]
    chunks = [1, 2, 7, 8, 15, 16, 31, 32, 33, 64, 100]
    sizes.each do |size|
      data = random_bytes(size, (size + 7).to_u64)
      expected = Zstd::XXH64.digest(data, 0xABCD_u64)
      chunks.each do |chunk|
        state = Zstd::XXH64::State.new(0xABCD_u64)
        offset = 0
        while offset < data.size
          take = Math.min(chunk, data.size - offset)
          state.update(data[offset, take])
          offset += take
        end
        assert_equal expected, state.digest, "size=#{size} chunk=#{chunk}"
      end
    end
  end

  it "keeps the digest non-destructive" do
    data = random_bytes(100, 11_u64)
    state = Zstd::XXH64::State.new
    state.update(data[0, 40])
    first = state.digest
    second = state.digest
    assert_equal first, second
    state.update(data[40, 60])
    assert_equal Zstd::XXH64.digest(data), state.digest
  end

  it "resets to the initial state" do
    first = random_bytes(70, 5_u64)
    second = random_bytes(90, 6_u64)
    state = Zstd::XXH64::State.new(77_u64)
    state.update(first)
    state.digest
    state.reset(0_u64)
    state.update(second)
    assert_equal Zstd::XXH64.digest(second), state.digest
  end
end
