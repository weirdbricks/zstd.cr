require "./spec_helper"

describe "zstd decoder decompress_to_io frame atomicity" do
  def atomicity_good_frame : {Bytes, Bytes}
    data = ("first complete frame payload " * 40).to_slice.dup
    {Zstd.compress(data), data}
  end

  def atomicity_bad_checksum_frame : Bytes
    frame = Zstd.compress(("second frame with bad checksum " * 40).to_slice.dup)
    bad = frame.dup
    bad[bad.size - 1] ^= 0xFF_u8
    bad
  end

  it "writes only the earlier good frame when the next frame has a bad checksum" do
    good, good_data = atomicity_good_frame
    input = good + atomicity_bad_checksum_frame

    io = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress_to_io(input, io)
    end
    assert_equal good_data, io.to_slice.dup,
      "failed frame must not write any bytes after the earlier good frame"

    io2 = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress_to_io(input, io2)
    end
    assert_equal good_data, io2.to_slice.dup,
      "module decompress_to_io preserves the same atomicity"
  end

  it "writes only the earlier good frame when the next frame is truncated" do
    good, good_data = atomicity_good_frame
    bad = Zstd.compress(random_bytes(300_000, 99_u64))
    truncated = bad[0, bad.size - 5]
    input = good + truncated

    io = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress_to_io(input, io)
    end
    assert_equal good_data, io.to_slice.dup,
      "truncated multi-block frame must not write partial bytes"

    io2 = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress_to_io(input, io2)
    end
    assert_equal good_data, io2.to_slice.dup,
      "module decompress_to_io preserves truncated-frame atomicity"
  end

  it "leaves the IO empty for a single corrupted or truncated frame" do
    bad = atomicity_good_frame[0]
    corrupt = bad.dup
    corrupt[corrupt.size - 1] ^= 0xFF_u8
    io = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress_to_io(corrupt, io)
    end
    assert_equal Bytes.empty, io.to_slice.dup,
      "corrupted single frame leaves IO empty"

    truncated = bad[0, bad.size - 3]
    io2 = IO::Memory.new
    assert_raises(Zstd::CorruptionError) do
      Zstd::Decoder.new.decompress_to_io(truncated, io2)
    end
    assert_equal Bytes.empty, io2.to_slice.dup,
      "truncated single frame leaves IO empty"
  end
end
