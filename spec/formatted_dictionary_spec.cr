require "./spec_helper"

# Formatted-dictionary specs (issue #24): magic 0xEC30A437, dictionary
# ID, Huffman/FSE entropy tables, repeat offsets, and content.
# Decoders seed per-frame state from the parsed dictionary; encoders
# use the content as history and emit the dictionary ID.
class FormattedDictionaryTrainCache
  @@mutex = Mutex.new
  @@dict = nil.as(Bytes?)

  def self.fetch(& : -> Bytes) : Bytes
    @@mutex.synchronize do
      if existing = @@dict
        return existing
      end
      trained = yield
      @@dict = trained
      trained
    end
  end
end

module FormattedDictionarySpecHelpers
  # Deterministic sample set for `zstd --train` (CLI) inputs.
  def fd_samples : Array(Bytes)
    words = ["alpha", "beta", "gamma", "delta", "epsilon", "zebra",
             "the quick brown fox", "hello world", "compression",
             "dictionary", "entropy", "huffman", "lorem ipsum",
             "structured data record"]
    rng = Random.new(1234_u64)
    Array.new(60) do |i|
      lines = Array.new(200) do |j|
        "#{Array.new(12) { words[rng.rand(words.size)] }.join(" ")} #{i}-#{j}"
      end
      lines.join("\n").to_slice.dup
    end
  end

  # Trains the CLI dictionary once per process and shares it across the
  # CLI train/decode specs (which run in parallel).
  def fd_train_dict : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    FormattedDictionaryTrainCache.fetch do
      dir = Dir.tempdir + "/zstd_fd_spec_#{Random.new.rand(1_000_000_000)}"
      Dir.mkdir(dir)
      begin
        paths = [] of String
        fd_samples.each_with_index do |sample, i|
          path = "#{dir}/s#{i}.txt"
          File.write(path, String.new(sample))
          paths << path
        end
        dict_path = "#{dir}/dict.bin"
        error = IO::Memory.new
        status = Process.run(exe, ["--train"] + paths +
                                  ["-o", dict_path, "-q", "--maxdict=4096"], error: error)
        raise "zstd --train failed (#{status.exit_code}): #{error}" unless status.success?
        File.read(dict_path).to_slice.dup
      ensure
        begin
          Dir.children(dir).each { |child| File.delete("#{dir}/#{child}") }
          Dir.delete(dir)
        rescue
          nil
        end
      end
    end
  end

  # Compresses `input` with the CLI using `-D dictfile` (+args).
  def fd_cli_compress(dict : Bytes, input : Bytes,
                      args : Array(String) = [] of String) : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    dict_path = File.tempname("zstd_fd_dict", ".bin")
    begin
      File.write(dict_path, String.new(dict))
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(exe, ["-q", "-c", "-D", dict_path] + args,
        input: IO::Memory.new(input), output: output, error: error)
      raise "zstd CLI failed (#{status.exit_code}): #{error}" unless status.success?
      output.to_slice.dup
    ensure
      File.delete(dict_path) if File.exists?(dict_path)
    end
  end

  # Runs the CLI decompressor with `-D dictfile` on `input`.
  def fd_cli_decompress(dict : Bytes, input : Bytes) : Bytes
    exe = zstd_cli || raise "zstd CLI is not installed"
    dict_path = File.tempname("zstd_fd_dict", ".bin")
    begin
      File.write(dict_path, String.new(dict))
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(exe, ["-q", "-d", "-c", "-D", dict_path],
        input: IO::Memory.new(input), output: output, error: error)
      raise "zstd CLI failed (#{status.exit_code}): #{error}" unless status.success?
      output.to_slice.dup
    ensure
      File.delete(dict_path) if File.exists?(dict_path)
    end
  end

  # Feeds `compressed` through a fresh StreamingDecoder configured
  # with `dictionary`, in fixed chunks into fixed output buffers.
  def fd_streaming_decode(compressed : Bytes, dictionary : Bytes?,
                          input_chunk : Int32 = 5,
                          output_size : Int32 = 7,
                          max_size : Int32? = nil) : Bytes
    decoder = Zstd::StreamingDecoder.new(dictionary: dictionary,
      max_size: max_size)
    fd_complete_stream(decoder, compressed, input_chunk, output_size)
  end

  # Feeds all of `compressed` to an existing decoder and drains
  # pending output without ending the stream.
  def fd_feed_all(decoder : Zstd::StreamingDecoder, compressed : Bytes,
                  input_chunk : Int32 = 5, output_size : Int32 = 7) : Bytes
    collected = IO::Memory.new
    offset = 0
    while offset < compressed.size
      end_pos = Math.min(offset + input_chunk, compressed.size)
      chunk = compressed[offset, end_pos - offset]
      in_chunk = 0
      while in_chunk < chunk.size
        buffer = Bytes.new(output_size)
        result = decoder.feed(chunk[in_chunk, chunk.size - in_chunk], buffer)
        collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
        in_chunk += result.input_consumed
        if result.input_consumed == 0 && result.output_produced == 0
          flunk "streaming decoder made no progress"
        end
      end
      offset = end_pos
    end
    while decoder.pending_output_size > 0
      buffer = Bytes.new(output_size)
      result = decoder.next_output(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      flunk "streaming decoder made no progress draining" if result.output_produced == 0
    end
    collected.to_slice.dup
  end

  # Feeds and finishes a complete frame stream on `decoder`.
  def fd_complete_stream(decoder : Zstd::StreamingDecoder, compressed : Bytes,
                         input_chunk : Int32 = 5,
                         output_size : Int32 = 7) : Bytes
    collected = IO::Memory.new
    collected.write(fd_feed_all(decoder, compressed, input_chunk, output_size))
    loop do
      buffer = Bytes.new(output_size)
      result = decoder.finish(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      if result.output_produced == 0 && decoder.pending_output_size == 0
        flunk "streaming decoder did not finish"
      end
    end
    collected.to_slice.dup
  end

  # Drains `decoder` through end_input/close in tiny buffers until the
  # terminal status is reached, returning produced bytes.
  def fd_end_input_collect(decoder : Zstd::StreamingDecoder,
                           output_size : Int32 = 7,
                           use_close : Bool = false) : Bytes
    collected = IO::Memory.new
    loop do
      buffer = Bytes.new(output_size)
      result = use_close ? decoder.close(buffer) : decoder.end_input(buffer)
      collected.write(buffer[0, result.output_produced]) if result.output_produced > 0
      break if decoder.finished?
      if result.needs_input? && result.output_produced == 0 &&
         decoder.pending_output_size == 0
        flunk "streaming decoder made no progress ending input"
      end
    end
    collected.to_slice.dup
  end

  # Streams `data` through a fresh StreamingEncoder with `dictionary`
  # in fixed input/output chunks, finishing the frame.
  def fd_streaming_encode(data : Bytes, dictionary : Bytes?,
                          input_chunk : Int32 = 4096,
                          output_size : Int32 = 4096) : Bytes
    encoder = Zstd::StreamingEncoder.new(dictionary: dictionary)
    collected = IO::Memory.new
    offset = 0
    while offset < data.size
      end_pos = Math.min(offset + input_chunk, data.size)
      chunk = data[offset, end_pos - offset]
      in_chunk = 0
      while in_chunk < chunk.size
        buffer = Bytes.new(output_size)
        result = encoder.feed(chunk[in_chunk, chunk.size - in_chunk], buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        in_chunk += result.input_consumed
        flunk "streaming encoder made no progress" if result.input_consumed == 0 && result.output_written == 0
      end
      offset = end_pos
    end
    loop do
      buffer = Bytes.new(output_size)
      result = encoder.finish(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.frame_complete?
      flunk "streaming encoder did not finish" if result.output_written == 0
    end
    collected.to_slice.dup
  end

  # Block type bytes (0 raw, 1 RLE, 2 compressed) of a single frame.
  def fd_block_types(frame : Bytes) : Array(UInt8)
    types = [] of UInt8
    pos = Zstd.frame_info(frame).header_size
    loop do
      value = Zstd.read_u24_le(frame, pos)
      pos += 3
      btype = ((value >> 1) & 3_u32).to_u8
      size = (value >> 3).to_i32
      types << btype
      pos += btype == 1_u8 ? 1 : size
      break if (value & 1_u32) != 0
    end
    types
  end

  # Builds a hand-made formatted dictionary: content history plus
  # entropy tables taken from the predefined FSE tables and a
  # Huffman table built over *huff_sample*. Repeat offsets and ID
  # are parameters so tests can force repeat-offset/tables behavior.
  def fd_hand_dict(content : Bytes, id : UInt32 = 0x1234_5678_u32,
                   repeats : {UInt32, UInt32, UInt32} = {1_u32, 4_u32, 8_u32},
                   huff_sample : Bytes = "abcabcabcabd".to_slice) : Bytes
    io = IO::Memory.new
    Zstd.write_u32_le(io, Zstd::Dictionary::MAGIC)
    Zstd.write_u32_le(io, id)
    enc = Zstd::Huffman::EncodeTable.build(huff_sample)
    raise "cannot build Huffman table for hand dictionary" if enc.nil?
    io.write(enc.tree_description)
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_offset.normalized_counts || abort("no of counts"), 5))
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_match_length.normalized_counts || abort("no ml counts"), 6))
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_literals_length.normalized_counts || abort("no ll counts"), 6))
    Zstd.write_u32_le(io, repeats[0])
    Zstd.write_u32_le(io, repeats[1])
    Zstd.write_u32_le(io, repeats[2])
    io.write(content)
    io.to_slice.dup
  end

  # Hand-builds one compressed block frame (single-segment, checksum
  # off, dictionary-id field `did_flag`/`did`) whose sequences use
  # mode 3 (repeat) for all three FSE types -- seeding the tables
  # from the supplied formatted dictionary -- and Huffman type 3
  # (treeless) when `treeless` is true. `literal_runs` are literal
  # strings emitted before each match; `matches` are {offset_value,
  # match_length} pairs (offset_value > 3 encodes offset-3; 1..3 are
  # repeat-offset codes resolved against the dictionary-seeded
  # repeat slots and any earlier sequences). The decoded output is
  # whatever this construction produces; tests compare against an
  # independently computed expectation.
  # Builds the compressed block payload used by hand frames: order-3
  # repeat-mode sequence tables (so the dictionary/previous block must
  # provide the tables) and raw or treeless literals.
  def fd_hand_block_payload(literals : Bytes, treeless : Bool,
                            sequences : Array({Int32, Int32, Int32})) : Bytes
    # Sequences are {ll_len, ml_len, offset_value}.
    ll_codes = sequences.map { |seq| fd_ll_code(seq[0]) }
    ml_codes = sequences.map { |seq| fd_ml_code(seq[1]) }
    of_codes = sequences.map { |seq| fd_of_code(seq[2]) }
    ll_plan = Zstd::FSE::EncodeCodec.new(
      Zstd::FSE::DecodeTable.predefined_literals_length)
    of_plan = Zstd::FSE::EncodeCodec.new(
      Zstd::FSE::DecodeTable.predefined_offset)
    ml_plan = Zstd::FSE::EncodeCodec.new(
      Zstd::FSE::DecodeTable.predefined_match_length)
    n = sequences.size
    ll_init, ll_updates = ll_plan.encode(ll_codes)
    of_init, of_updates = of_plan.encode(of_codes)
    ml_init, ml_updates = ml_plan.encode(ml_codes)
    ops = [] of {UInt64, Int32}
    ops << {ll_init.to_u64, 6}
    ops << {of_init.to_u64, 5}
    ops << {ml_init.to_u64, 6}
    sequences.each_with_index do |seq, i|
      ll_len, ml_len, offset_value = seq
      fd_ops_extra(ops, :of, offset_value)
      fd_ops_extra(ops, :ml, ml_len)
      fd_ops_extra(ops, :ll, ll_len)
      if i < n - 1
        ops << {ll_updates[i][0].to_u64, ll_updates[i][1]} if ll_updates[i][1] > 0
        ops << {ml_updates[i][0].to_u64, ml_updates[i][1]} if ml_updates[i][1] > 0
        ops << {of_updates[i][0].to_u64, of_updates[i][1]} if of_updates[i][1] > 0
      end
    end
    writer = Zstd::BitWriter.new
    j = ops.size - 1
    while j >= 0
      value, bits = ops[j]
      writer.write_bits(value, bits) if bits > 0
      j -= 1
    end
    bitstream = writer.finish

    block = IO::Memory.new
    fd_write_literals(block, literals, treeless)
    # Sequences header: count byte then modes byte (all mode 3).
    if n < 128
      block.write_byte(n.to_u8)
    else
      raise "too many hand sequences"
    end
    block.write_byte(0xFC_u8) # LL/OF/ML modes all 3 (repeat), reserved bits 0
    block.write(bitstream)
    block.to_slice.dup
  end

  def fd_block_header(last : Bool, block_type : UInt8, size : Int32) : Bytes
    value = (last ? 1_u32 : 0_u32) | (block_type.to_u32 << 1) |
            (size.to_u32 << 3)
    Bytes[(value & 0xFF).to_u8, ((value >> 8) & 0xFF).to_u8,
      ((value >> 16) & 0xFF).to_u8]
  end

  def fd_hand_frame(dict_content_ignored : Bytes?, did_flag : UInt8, did : UInt32,
                    literals : Bytes, treeless : Bool,
                    sequences : Array({Int32, Int32, Int32}),
                    trailing : Bytes) : Bytes
    _ = dict_content_ignored
    payload = fd_hand_block_payload(literals, treeless, sequences)
    io = IO::Memory.new
    Zstd.write_u32_le(io, Zstd::MAGIC)
    # Non-single-segment (window descriptor 0x00 = 1 KiB window), no
    # FCS field, so `block_max` is the window -- not a tiny FCS --
    # and small hand frames need no FCS range juggling.
    descriptor = did_flag.to_u8
    io.write_byte(descriptor)
    io.write_byte(0x00_u8)
    case did_flag
    when 1_u8 then io.write_byte(did.to_u8)
    when 2_u8 then Zstd.write_u16_le(io, did.to_u16)
    when 3_u8 then Zstd.write_u32_le(io, did)
    end
    io.write(fd_block_header(true, 2_u8, payload.size))
    io.write(payload)
    io.to_slice.dup
  end

  # Builds a multi-block hand frame with 4-byte dictionary id `did`,
  # 1 KiB window, no FCS/checksum, and caller-supplied blocks as
  # {block_type, declared_size, payload, last} tuples.
  def fd_hand_multi_frame(did : UInt32,
                          blocks : Array({UInt8, Int32, Bytes, Bool})) : Bytes
    io = IO::Memory.new
    Zstd.write_u32_le(io, Zstd::MAGIC)
    io.write_byte(3_u8)    # dictionary-id flag 3: 4-byte id follows
    io.write_byte(0x00_u8) # window descriptor: 1 KiB
    Zstd.write_u32_le(io, did)
    blocks.each do |block_type, size, payload, last|
      io.write(fd_block_header(last, block_type, size))
      io.write(payload)
    end
    io.to_slice.dup
  end

  # Applies one compressed block's literals and repeat-offset sequences
  # to shared history/output/repeat state (the same independent model as
  # fd_expected_output) and returns the updated repeats.
  def fd_apply_compressed(history : Array(UInt8), output : Array(UInt8),
                          literals : Bytes,
                          sequences : Array({Int32, Int32, Int32}),
                          repeats : {Int64, Int64, Int64}) : {Int64, Int64, Int64}
    lit_cursor = 0
    r1, r2, r3 = repeats
    sequences.each do |ll_len, ml_len, offset_value|
      ll_len.times do
        byte = literals[lit_cursor]
        lit_cursor += 1
        output << byte
        history << byte
      end
      nr = fd_resolve_repeat(offset_value, ll_len == 0, {r1, r2, r3})
      offset = nr[0]
      r1, r2, r3 = nr[1], nr[2], nr[3]
      ml_len.times do
        byte = history[history.size - offset.to_i32]
        output << byte
        history << byte
      end
    end
    while lit_cursor < literals.size
      byte = literals[lit_cursor]
      lit_cursor += 1
      output << byte
      history << byte
    end
    {r1, r2, r3}
  end

  def fd_ll_code(len : Int32) : Int32
    base = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18,
            20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048,
            4096, 8192, 16384, 32768, 65536]
    code = 0
    base.each_with_index { |b, i| code = i if len >= b }
    code
  end

  def fd_ml_code(len : Int32) : Int32
    base = [] of Int32
    (3..34).each { |i| base << i }
    base += [35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515,
             1027, 2051, 4099, 8195, 16387, 32771, 65539]
    code = 0
    base.each_with_index { |b, i| code = i if len >= b }
    code
  end

  def fd_of_code(offset_value : Int32) : Int32
    offset_value.bit_length - 1
  end

  def fd_ops_extra(ops : Array({UInt64, Int32}), kind : Symbol, value : Int32) : Nil
    case kind
    when :of
      code = fd_of_code(value)
      ops << {(value - (1 << code)).to_u64, code} if code > 0
    when :ll
      base = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18,
              20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048,
              4096, 8192, 16384, 32768, 65536]
      bits = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1,
              2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
      code = fd_ll_code(value)
      ops << {(value - base[code]).to_u64, bits[code]} if bits[code] > 0
    else
      base = [] of Int32
      (3..34).each { |i| base << i }
      base += [35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515,
               1027, 2051, 4099, 8195, 16387, 32771, 65539]
      bits = [] of Int32
      32.times { bits << 0 }
      bits += [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
      code = fd_ml_code(value)
      ops << {(value - base[code]).to_u64, bits[code]} if bits[code] > 0
    end
    nil
  end

  # Writes the literals section for the hand frame: raw (type 0) or
  # treeless Huffman single-stream (type 3, size_format 1) using the
  # {"a","b","c","d"} uniform Huffman table that `fd_hand_dict`
  # builds from its default sample. Only valid for literals over
  # a/b/c/d when treeless is true.
  def fd_write_literals(io : IO, literals : Bytes, treeless : Bool) : Nil
    if treeless
      enc = Zstd::Huffman::EncodeTable.build("abcabcabcabd".to_slice) || abort("no huff enc")
      stream = enc.encode_stream(literals)
      # size_format 1 (4 streams) is invalid for tiny regen; use
      # size_format 0: 1 stream, 3-byte header.
      value = 3_u32 | ((literals.size.to_u32 & 0x3FF) << 4) |
              ((stream.size.to_u32 & 0x3FF) << 14)
      io.write_byte((value & 0xFF).to_u8)
      io.write_byte(((value >> 8) & 0xFF).to_u8)
      io.write_byte(((value >> 16) & 0xFF).to_u8)
      io.write(stream)
    else
      # Raw literals, size_format 1 (2-byte header) when it fits.
      if literals.size <= 0xFFF
        # layout: 2 bits type(0), 2 bits size_format(1), regen << 4
        value = (literals.size.to_u32 << 4) | (1_u32 << 2)
        io.write_byte((value & 0xFF).to_u8)
        io.write_byte(((value >> 8) & 0xFF).to_u8)
      else
        raise "hand literals too large"
      end
      io.write(literals)
    end
    nil
  end

  # Computes the expected decoded output for a hand frame from its
  # content history (dictionary content + literals consumed by
  # sequences + matches, with repeat-offset resolution seeded by
  # *repeats*), excluding the trailing literals appended at the end
  # (caller appends them). Sequences: {ll_len, ml_len, offset_value}.
  def fd_expected_output(history_seed : Bytes, literals : Bytes,
                         sequences : Array({Int32, Int32, Int32}),
                         repeats : {UInt32, UInt32, UInt32}) : Bytes
    history = history_seed.dup.to_a
    output = [] of UInt8
    lit_cursor = 0
    r1 = repeats[0].to_i64
    r2 = repeats[1].to_i64
    r3 = repeats[2].to_i64
    sequences.each do |ll_len, ml_len, offset_value|
      ll_len.times do
        byte = literals[lit_cursor]
        lit_cursor += 1
        output << byte
        history << byte
      end
      nr = fd_resolve_repeat(offset_value, ll_len == 0, {r1, r2, r3})
      offset = nr[0]
      r1, r2, r3 = nr[1], nr[2], nr[3]
      ml_len.times do
        byte = history[history.size - offset.to_i32]
        output << byte
        history << byte
      end
    end
    while lit_cursor < literals.size
      output << literals[lit_cursor]
      lit_cursor += 1
    end
    output.to_unsafe.to_slice(output.size).dup
  end

  def fd_resolve_repeat(offset_value : Int32, ll_zero : Bool,
                        repeats : {Int64, Int64, Int64}) : {Int64, Int64, Int64, Int64}
    r1, r2, r3 = repeats
    if offset_value > 3
      offset = (offset_value - 3).to_i64
      return {offset, offset, r1, r2}
    end
    case offset_value
    when 1
      ll_zero ? {r2, r2, r1, r3} : {r1, r1, r2, r3}
    when 2
      ll_zero ? {r3, r3, r1, r2} : {r2, r2, r1, r3}
    else
      if ll_zero
        {(r1 - 1), (r1 - 1), r1, r2}
      else
        {r3, r3, r1, r2}
      end
    end
  end

  def fd_concat(*parts : Bytes) : Bytes
    io = IO::Memory.new
    parts.each { |part| io.write(part) }
    io.to_slice.dup
  end
end

class Minitest::Spec
  include FormattedDictionarySpecHelpers
end

describe "zstd formatted dictionary parsing" do
  it "parses a hand-built formatted dictionary metadata" do
    content = "history-content-here".to_slice.dup
    dict = fd_hand_dict(content, id: 0x42_u32,
      repeats: {7_u32, 9_u32, 11_u32})
    parsed = Zstd::Dictionary.parse(dict) || abort("dict failed to parse")
    assert(parsed.formatted?, "hand dict is formatted")
    refute(parsed.raw?, "hand dict is not raw")
    assert_equal(0x42_u32, parsed.id, "dictionary id parsed")
    assert_equal(content, parsed.content, "dictionary content parsed")
    assert_equal(dict, parsed.bytes, "original bytes retained")
    assert_equal({7_u32, 9_u32, 11_u32}, parsed.repeat_offsets,
      "repeat offsets parsed")
    assert(!parsed.huffman_table.nil?, "huffman table present")
    assert_equal(6, parsed.ll_table.try(&.accuracy_log), "ll accuracy log")
    assert_equal(5, parsed.of_table.try(&.accuracy_log), "of accuracy log")
    assert_equal(6, parsed.ml_table.try(&.accuracy_log), "ml accuracy log")
    assert(Zstd::Dictionary.formatted?(dict), "magic sniff true")
  end

  it "accepts formatted dictionaries with 12-bit Huffman trees" do
    # Direct tree description: listed weights 12,11,10,9,8,7,6,5,4,3,2,1
    # (the last weight is implied as 1), producing table_log 12 with a
    # 12-bit code length -- valid in dictionaries, rejected in frames.
    tree = Bytes[0x8B_u8, 0xCB_u8, 0xA9_u8, 0x87_u8, 0x65_u8, 0x43_u8, 0x21_u8]
    content = "dictionary content payload".to_slice.dup
    io = IO::Memory.new
    Zstd.write_u32_le(io, Zstd::Dictionary::MAGIC)
    Zstd.write_u32_le(io, 0x1234_u32)
    io.write(tree)
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_offset.normalized_counts || abort("no of counts"), 5))
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_match_length.normalized_counts || abort("no ml counts"), 6))
    io.write(Zstd::FSE.write_table_description(
      Zstd::FSE::DecodeTable.predefined_literals_length.normalized_counts || abort("no ll counts"), 6))
    Zstd.write_u32_le(io, 1_u32)
    Zstd.write_u32_le(io, 4_u32)
    Zstd.write_u32_le(io, 8_u32)
    io.write(content)
    dict = io.to_slice.dup
    parsed = Zstd::Dictionary.parse(dict) || abort("12-bit dictionary failed to parse")
    table = parsed.huffman_table || flunk("expected a Huffman table")
    assert_equal 12, table.max_bits, "dictionary Huffman table log is 12"
    assert_equal 1 << 12, table.entries.size, "12-bit decode table entries"
    assert_equal content, parsed.content, "content after 12-bit tree"
  end

  it "treats non-magic bytes as a raw dictionary" do
    raw = "just raw history bytes".to_slice.dup
    parsed = Zstd::Dictionary.parse(raw) || abort("raw dict failed to parse")
    assert(parsed.raw?, "raw dict detected")
    refute(parsed.formatted?, "raw dict not formatted")
    assert_equal(0_u32, parsed.id, "raw id is zero")
    assert_equal(raw, parsed.content, "raw content is the bytes")
    assert_equal({1_u32, 4_u32, 8_u32}, parsed.repeat_offsets,
      "raw repeats are the RFC defaults")
    assert_nil(parsed.huffman_table, "raw has no huffman table")
    assert_nil(Zstd::Dictionary.parse(nil), "nil parses to nil")
    assert_nil(Zstd::Dictionary.parse(Bytes.empty), "empty parses to nil")
  end

  it "raises CorruptionError for malformed formatted dictionaries" do
    good = fd_hand_dict("some content bytes here".to_slice.dup)
    magic = Zstd::Dictionary::MAGIC
    le = ->(v : UInt32) { Bytes[(v & 0xFF).to_u8, ((v >> 8) & 0xFF).to_u8,
      ((v >> 16) & 0xFF).to_u8, ((v >> 24) & 0xFF).to_u8] }
    cases = [] of Bytes
    cases << le.call(magic)                            # truncated id
    cases << fd_concat(le.call(magic), le.call(7_u32)) # truncated huffman
    cases << good[0, 12]                               # truncated huffman body
    # Truncated inside the FSE tables / repeat offsets: find the
    # offset section by cutting at several points after byte 20.
    [24, 40, 60].each do |cut|
      cases << good[0, cut] if cut < good.size
    end
    # Repeat offsets truncated: keep everything but drop 5 bytes of
    # the 12-byte repeat block (content starts after it; removing
    # bytes from the middle corrupts offsets/content boundary, so
    # instead truncate the dictionary right before content end is
    # still valid content -- use a dict whose content length is >0
    # and cut into the repeat block by locating it via parse length):
    parsed = Zstd::Dictionary.parse(good) || abort("hand dict failed to parse")
    content_start = good.size - parsed.content.size
    cases << good[0, content_start - 5]  # mid repeat-offsets
    cases << good[0, content_start - 12] # no repeat offsets at all
    cases.each_with_index do |bad, i|
      assert_raises(Zstd::CorruptionError) do
        Zstd::Dictionary.parse(bad)
      end
      # Decoders surface the same CorruptionError at construction.
      assert_raises(Zstd::CorruptionError) do
        Zstd::Decoder.new(dictionary: bad)
      end
      _ = i
    end
    # Corrupt an FSE accuracy-log nibble in the offset table: byte
    # right after the Huffman description. Huffman description for
    # the hand dict: first byte 0x?? -- locate via read_table.
    _table, huff_consumed = Zstd::Huffman.read_table(good, 8)
    corrupt = good.dup
    corrupt[8 + huff_consumed] = 0xFF_u8
    assert_raises(Zstd::CorruptionError) { Zstd::Dictionary.parse(corrupt) }
  end

  it "exposes parsed dictionary and id on decoder and encoder" do
    dict = fd_hand_dict("expose me".to_slice.dup, id: 0x99_u32)
    decoder = Zstd::Decoder.new(dictionary: dict)
    assert_equal(0x99_u32, decoder.dictionary_id, "decoder id")
    assert(decoder.parsed_dictionary.try(&.formatted?) == true, "decoder parsed")
    assert_equal("expose me".to_slice, decoder.dictionary,
      "decoder dictionary getter returns content")
    encoder = Zstd::Encoder.new(dictionary: dict)
    assert_equal(0x99_u32, encoder.dictionary_id, "encoder id")
    assert_equal(dict, Zstd.parsed_dictionary(dict).try(&.bytes),
      "module helper roundtrips bytes")
    sdecoder = Zstd::StreamingDecoder.new(dictionary: dict)
    assert_equal(0x99_u32, sdecoder.dictionary_id, "streaming decoder id")
    lib_dctx = Zstd::LibZstd.create_dctx(dictionary: dict)
    assert_equal(0x99_u32, lib_dctx.dictionary_id, "LibZstd Dctx id")
    assert_equal("expose me".to_slice, lib_dctx.dictionary, "LibZstd content")
    lib_dctx.free
  end
end

describe "zstd formatted dictionary CLI train and decode" do
  it "decodes CLI -D frames produced with a trained dictionary" do
    skip "zstd CLI not installed" unless zstd_cli
    dict = fd_train_dict
    parsed = Zstd::Dictionary.parse(dict) || abort("dict failed to parse")
    assert(parsed.formatted?, "trained dict is formatted")
    assert(parsed.id != 0, "trained dict has nonzero id #{parsed.id}")
    assert(!parsed.content.empty?, "trained dict has content")
    assert(!parsed.huffman_table.nil?, "trained dict has huffman table")
    assert(!parsed.ll_table.nil? && !parsed.ml_table.nil? &&
           !parsed.of_table.nil?, "trained dict has FSE tables")
    data = ("structured data record alpha hello world " * 20).to_slice.dup
    [1, 3, 19].each do |level|
      frame = fd_cli_compress(dict, data, ["-#{level}"])
      header = Zstd.frame_info(frame)
      assert_equal(parsed.id, header.dictionary_id,
        "level #{level}: frame carries dictionary id")
      decoded = Zstd.decompress(frame, dictionary: dict)
      assert_equal(data, decoded, "level #{level}: complete decode")
      assert_equal(data, fd_streaming_decode(frame, dict),
        "level #{level}: streaming decode")
    end
  end

  it "decodes larger multi-block CLI frames with a trained dictionary" do
    skip "zstd CLI not installed" unless zstd_cli
    dict = fd_train_dict
    data = (fd_samples[0] + fd_samples[1] + fd_samples[2])
    frame = fd_cli_compress(dict, data, ["-19"])
    assert_equal(data.size, Zstd.decompress(frame, dictionary: dict).size,
      "multi-sample frame size")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "multi-sample CLI frame decodes")
    assert_equal(data, fd_streaming_decode(frame, dict, input_chunk: 3,
      output_size: 5), "multi-sample streaming decode with tiny buffers")
  end

  it "roundtrips our encoder with a trained formatted dictionary through the CLI" do
    skip "zstd CLI not installed" unless zstd_cli
    dict = fd_train_dict
    parsed = Zstd::Dictionary.parse(dict) || abort("dict failed to parse")
    data = ("alpha beta gamma the quick brown fox hello world " * 30).to_slice.dup
    frame = Zstd.compress(data, dictionary: dict)
    header = Zstd.frame_info(frame)
    assert_equal(parsed.id, header.dictionary_id,
      "our frame emits the formatted dictionary id")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "our decoder roundtrips our formatted-dict frame")
    assert_equal(data, fd_cli_decompress(dict, frame),
      "CLI -D decodes our formatted-dict frame")
    # Streaming encoder emits the id too.
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    sout = IO::Memory.new
    encoder.compress_to_io(IO::Memory.new(data), sout)
    sframe = sout.to_slice.dup
    assert_equal(parsed.id, Zstd.frame_info(sframe).dictionary_id,
      "streaming frame emits the formatted dictionary id")
    assert_equal(data, fd_cli_decompress(dict, sframe),
      "CLI decodes our streaming formatted-dict frame")
  end

  it "rejects trained-dict frames with wrong or missing dictionaries" do
    skip "zstd CLI not installed" unless zstd_cli
    dict = fd_train_dict
    parsed = Zstd::Dictionary.parse(dict) || abort("dict failed to parse")
    data = ("structured data " * 40).to_slice.dup
    frame = fd_cli_compress(dict, data)
    # No dictionary at all: UnsupportedError (pre-#24 behavior).
    assert_raises(Zstd::UnsupportedError) { Zstd.decompress(frame) }
    # Raw content only (same history, id 0): CorruptionError.
    error = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: parsed.content)
    end
    assert(error.message.to_s.includes?("dictionary ID mismatch"),
      "raw-content mismatch message: #{error.message}")
    # A different hand-built formatted dictionary (different id).
    other = fd_hand_dict(parsed.content, id: parsed.id + 1)
    error2 = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: other)
    end
    assert(error2.message.to_s.includes?("dictionary ID mismatch"),
      "wrong-id mismatch message: #{error2.message}")
    error3 = assert_raises(Zstd::CorruptionError) do
      fd_streaming_decode(frame, parsed.content)
    end
    assert(error3.message.to_s.includes?("dictionary"),
      "streaming mismatch message: #{error3.message}")
  end
end

describe "zstd formatted dictionary repeat tables and offsets" do
  it "decodes repeat-mode FSE tables seeded from the dictionary" do
    content = "abcdefghijklmnopqrstuvwxyz0123456789".to_slice.dup
    repeats = {1_u32, 4_u32, 8_u32}
    dict = fd_hand_dict(content, repeats: repeats)
    literals = "XYZ".to_slice.dup
    # seq1: 3 literals, match len 5 at offset_value 10 (offset 7)
    # seq2: 0 literals, match len 4 at offset_value 1 (repeat r2 -> 1)
    sequences = [{3, 5, 10}, {0, 4, 1}]
    frame = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, literals, false,
      sequences, Bytes.empty)
    expected = fd_expected_output(content, literals, sequences, repeats)
    assert_equal(expected, Zstd.decompress(frame, dictionary: dict),
      "repeat-mode tables from dictionary decode (complete)")
    assert_equal(expected, fd_streaming_decode(frame, dict),
      "repeat-mode tables from dictionary decode (streaming)")
    # Without the dictionary the frame id must be rejected.
    assert_raises(Zstd::UnsupportedError) { Zstd.decompress(frame) }
  end

  it "decodes treeless Huffman literals using the dictionary table" do
    content = "dictionary history for treeless literals test".to_slice.dup
    dict = fd_hand_dict(content)
    # Literals over a/b/c/d encoded with the dict's Huffman table:
    # seq1 emits literals "abcab" then matches len 6 at offset 5
    # (offset_value 8); trailing literals "dad" finish the block.
    literals = "abcabdad".to_slice.dup
    sequences = [{5, 6, 8}]
    frame = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, literals, true,
      sequences, Bytes.empty)
    expected = fd_expected_output(content, literals, sequences,
      {1_u32, 4_u32, 8_u32})
    assert_equal(expected, Zstd.decompress(frame, dictionary: dict),
      "treeless Huffman literals from dictionary table")
    assert_equal(expected, fd_streaming_decode(frame, dict),
      "treeless Huffman literals (streaming)")
  end

  it "seeds initial repeat offsets from the dictionary" do
    content = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".to_slice.dup
    # r1=10, r2=20, r3=30; seq1 (ll=0) offset_value 1 -> r2 (20),
    # seq2 (ll=2) offset_value 1 -> new r1 (20), seq3 (ll=0)
    # offset_value 2 -> r3 (10).
    repeats = {10_u32, 20_u32, 30_u32}
    dict = fd_hand_dict(content, repeats: repeats)
    literals = "ab".to_slice.dup
    sequences = [{0, 4, 1}, {2, 3, 1}, {0, 3, 2}]
    frame = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, literals, false,
      sequences, Bytes.empty)
    expected = fd_expected_output(content, literals, sequences, repeats)
    assert_equal(expected, Zstd.decompress(frame, dictionary: dict),
      "repeat offsets seeded from dictionary")
    assert_equal(expected, fd_streaming_decode(frame, dict),
      "repeat offsets seeded from dictionary (streaming)")
    # The same frame bytes with the same content but default repeat
    # offsets {1,4,8} in the dictionary must NOT decode to the same
    # output (proves the seeded offsets drive decoding).
    plain_dict = fd_hand_dict(content, repeats: {1_u32, 4_u32, 8_u32})
    wrong = Zstd.decompress(frame, dictionary: plain_dict)
    refute(wrong == expected,
      "default-repeat dictionary decodes differently than seeded repeats")
  end

  it "allows absent and zero frame dictionary ids with a formatted dictionary" do
    content = "absent and zero id history content".to_slice.dup
    dict = fd_hand_dict(content)
    literals = "hi".to_slice.dup
    sequences = [{2, 4, 8}]
    expected = fd_expected_output(content, literals, sequences,
      {1_u32, 4_u32, 8_u32})
    no_id = fd_hand_frame(content, 0_u8, 0_u32, literals, false, sequences,
      Bytes.empty)
    assert_equal(expected, Zstd.decompress(no_id, dictionary: dict),
      "absent frame id accepts formatted dictionary")
    zero_id = fd_hand_frame(content, 1_u8, 0_u32, literals, false, sequences,
      Bytes.empty)
    assert_equal(expected, Zstd.decompress(zero_id, dictionary: dict),
      "zero frame id accepts formatted dictionary")
    assert_equal(expected, fd_streaming_decode(no_id, dict),
      "absent frame id accepts formatted dictionary (streaming)")
  end

  it "reinitializes dictionary state for concatenated frames" do
    content = "concatenated frames dictionary content".to_slice.dup
    repeats = {10_u32, 20_u32, 30_u32}
    dict = fd_hand_dict(content, repeats: repeats)
    literals = "ab".to_slice.dup
    sequences = [{0, 4, 1}, {2, 3, 1}]
    single = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, literals, false,
      sequences, Bytes.empty)
    expected = fd_expected_output(content, literals, sequences, repeats)
    joined = fd_concat(single, single)
    assert_equal(fd_concat(expected, expected),
      Zstd.decompress(joined, dictionary: dict),
      "concatenated frames re-seed repeat offsets and tables")
    assert_equal(fd_concat(expected, expected),
      fd_streaming_decode(joined, dict),
      "concatenated frames re-seed (streaming)")
  end

  it "never emits dictionary content in decoded output" do
    content = "SECRETDICTCONTENT-never-emitted".to_slice.dup
    dict = fd_hand_dict(content)
    data = ("visible output only " * 10).to_slice.dup
    frame = Zstd.compress(data, dictionary: dict)
    decoded = Zstd.decompress(frame, dictionary: dict)
    assert_equal(data, decoded, "only frame output is emitted")
    refute(String.new(decoded).includes?("SECRETDICTCONTENT"),
      "dictionary bytes absent from output")
    # Hand frame: first sequence matches into the dictionary, but
    # the dictionary prefix itself is not emitted.
    literals = "zz".to_slice.dup
    sequences = [{2, 6, 10}]
    hand = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, literals, false,
      sequences, Bytes.empty)
    hout = Zstd.decompress(hand, dictionary: dict)
    assert_equal(2 + 6, hout.size, "hand frame emits only its own output")
    refute(String.new(hout).starts_with?("SECRETDICTCONTENT"),
      "hand frame does not prepend dictionary content")
  end
end

describe "zstd formatted dictionary errors and id validation" do
  it "raises UnsupportedError for nonzero frame id with no dictionary" do
    content = "some history content".to_slice.dup
    dict = fd_hand_dict(content)
    frame = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, "hi".to_slice.dup,
      false, [{2, 3, 6}], Bytes.empty)
    assert_raises(Zstd::UnsupportedError) { Zstd.decompress(frame) }
    assert_raises(Zstd::UnsupportedError) do
      fd_streaming_decode(frame, nil)
    end
    _ = dict
  end

  it "raises CorruptionError for a supplied dictionary with wrong id" do
    content = "some history content".to_slice.dup
    frame = fd_hand_frame(content, 3_u8, 0x1234_5678_u32, "hi".to_slice.dup,
      false, [{2, 3, 6}], Bytes.empty)
    wrong = fd_hand_dict(content, id: 0x8765_4321_u32)
    error = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: wrong)
    end
    assert(error.message.to_s.includes?("dictionary ID mismatch"),
      "wrong id message: #{error.message}")
    error2 = assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: content)
    end
    assert(error2.message.to_s.includes?("raw-content"),
      "raw dict mismatch message: #{error2.message}")
  end

  it "accepts a matching formatted dictionary id" do
    content = "matching id history content".to_slice.dup
    dict = fd_hand_dict(content, id: 0xABCD_u32)
    frame = fd_hand_frame(content, 3_u8, 0xABCD_u32, "hi".to_slice.dup,
      false, [{2, 3, 6}], Bytes.empty)
    expected = fd_expected_output(content, "hi".to_slice.dup, [{2, 3, 6}],
      {1_u32, 4_u32, 8_u32})
    assert_equal(expected, Zstd.decompress(frame, dictionary: dict),
      "matching id decodes")
  end

  it "rejects a frame whose 1-byte dictionary id does not match" do
    content = "one byte id history".to_slice.dup
    dict = fd_hand_dict(content, id: 0x1234_5678_u32)
    frame = fd_hand_frame(content, 1_u8, 0x42_u8.to_u32, "hi".to_slice.dup,
      false, [{2, 3, 6}], Bytes.empty)
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: dict)
    end
    assert_raises(Zstd::UnsupportedError) { Zstd.decompress(frame) }
    _ = content
  end

  it "rejects formatted dictionaries with zero repeat offsets" do
    content = "zero repeat history".to_slice.dup
    [{0_u32, 4_u32, 8_u32},
     {1_u32, 0_u32, 8_u32},
     {1_u32, 4_u32, 0_u32}].each do |repeats|
      dict = fd_hand_dict(content, repeats: repeats)
      assert_raises(Zstd::CorruptionError) do
        Zstd::Dictionary.parse(dict)
      end
    end
  end

  it "rejects repeat offsets above dictionary content size or UInt32 range" do
    content = "0123456789".to_slice.dup
    size_plus_one = (content.size + 1).to_u32
    bad_repeats = [
      {size_plus_one, 1_u32, 1_u32},
      {1_u32, size_plus_one, 1_u32},
      {1_u32, 1_u32, size_plus_one},
      {0xFFFF_FFFF_u32, 1_u32, 1_u32},
      {1_u32, 0xFFFF_FFFF_u32, 1_u32},
      {1_u32, 1_u32, 0xFFFF_FFFF_u32},
      {0x8000_0000_u32, 1_u32, 1_u32},
      {1_u32, 0x8000_0000_u32, 1_u32},
      {1_u32, 1_u32, 0x8000_0000_u32},
    ]
    bad_repeats.each do |repeats|
      dict = fd_hand_dict(content, repeats: repeats)
      assert_raises(Zstd::CorruptionError) do
        Zstd::Dictionary.parse(dict)
      end
      assert_raises(Zstd::CorruptionError) do
        Zstd::Encoder.new(dictionary: dict)
      end
      assert_raises(Zstd::CorruptionError) do
        Zstd::StreamingEncoder.new(dictionary: dict)
      end
      assert_raises(Zstd::CorruptionError) do
        Zstd.compress("payload".to_slice, dictionary: dict)
      end
    end
    # Empty content cannot host any nonzero repeat offset.
    empty_dict = fd_hand_dict(Bytes.empty, repeats: {1_u32, 4_u32, 8_u32})
    assert_raises(Zstd::CorruptionError) do
      Zstd::Dictionary.parse(empty_dict)
    end
  end

  it "accepts repeat offsets equal to dictionary content size" do
    content = "0123456789".to_slice.dup
    repeats = {content.size.to_u32, 1_u32, content.size.to_u32}
    dict = fd_hand_dict(content, repeats: repeats)
    parsed = Zstd::Dictionary.parse(dict) || abort("dict failed to parse")
    assert_equal(repeats, parsed.repeat_offsets, "content-size repeats accepted")
  end
end

describe "zstd formatted dictionary encoder and LibZstd" do
  it "emits the dictionary id and roundtrips through LibZstd" do
    content = "encoder dictionary history content here".to_slice.dup
    id = 0x0BAD_F00D_u32
    dict = fd_hand_dict(content, id: id)
    data = ("encoder dictionary history content here " * 20).to_slice.dup
    frame = Zstd.compress(data, dictionary: dict)
    assert_equal(id, Zstd.frame_info(frame).dictionary_id,
      "complete encoder emits formatted id")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "complete encoder frame roundtrips")
    # LibZstd CCtx -> Dctx roundtrip with the formatted dictionary.
    cctx = Zstd::LibZstd.create_cctx(dictionary: dict)
    assert_equal(id, cctx.dictionary_id, "CCtx reports formatted id")
    assert_equal(content, cctx.dictionary, "CCtx dictionary is content")
    out_data = Bytes.new(8192)
    out_buf = Zstd::LibZstd::OutBuffer.new(out_data)
    inn = Zstd::LibZstd::InBuffer.new(data)
    remaining = 1
    guard = 0
    while remaining != 0
      out_buf.reset
      remaining = cctx.compress_stream2(out_buf, inn,
        Zstd::LibZstd::EndDirective::End)
      guard += 1
      flunk "CCtx end loop did not terminate" if guard > 10_000
    end
    lib_frame = out_data[0, out_buf.pos].dup
    cctx.free
    assert_equal(id, Zstd.frame_info(lib_frame).dictionary_id,
      "LibZstd CCtx frame emits formatted id")
    dctx = Zstd::LibZstd.create_dctx(dictionary: dict)
    dout_data = Bytes.new(8192)
    dout_buf = Zstd::LibZstd::OutBuffer.new(dout_data)
    dinn = Zstd::LibZstd::InBuffer.new(lib_frame)
    result = dctx.decompress_stream(dout_buf, dinn)
    assert(result.frame_complete?, "Dctx frame complete with formatted dict")
    assert_equal(data, dout_data[0, dout_buf.pos], "Dctx formatted decode")
    dctx.free
  end

  it "keeps raw dictionary behavior unchanged" do
    dict = "raw history only".to_slice.dup
    data = ("raw history only appears here repeatedly raw history" * 4).to_slice.dup
    frame = Zstd.compress(data, dictionary: dict)
    header = Zstd.frame_info(frame)
    assert_nil(header.dictionary_id, "raw frames carry no dictionary id")
    assert_equal(0_u8, header.dictionary_id_flag & 0x03_u8,
      "raw frames have absent id flag")
    assert_equal(data, Zstd.decompress(frame, dictionary: dict),
      "raw dictionary roundtrip unchanged")
    assert_raises(Zstd::CorruptionError) { Zstd.decompress(frame) }
  end

  it "uses the full worker count with a formatted dictionary on non-divisible inputs" do
    content = bytes_of("the quick brown fox zstandard compression dictionary " * 40)
    id = 0x5A5A_1234_u32
    dict = fd_hand_dict(content, id: id)
    words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy",
             "dog", "zstandard", "compression", "frame", "sequence"]
    rng = Random.new(0x1234_u64)
    io = IO::Memory.new
    while io.pos < 1_179_648
      io << words[rng.rand(words.size)]
      io << ' '
    end
    data = io.to_slice[0, 1_179_648].dup
    [{655_360, 4}, {1_179_648, 8}].each do |size, workers|
      input = data[0, size]
      compressed = Zstd.compress(input, level: 1, checksum: true,
        dictionary: dict, workers: workers)
      header = Zstd.frame_info(compressed)
      assert_equal(id, header.dictionary_id,
        "size=#{size} workers=#{workers} emits formatted dictionary id")
      assert_equal(size.to_u64, header.frame_content_size,
        "size=#{size} workers=#{workers} frame content size")
      assert(header.content_checksum?,
        "size=#{size} workers=#{workers} checksum flag")
      assert_equal(input, Zstd.decompress(compressed, dictionary: dict),
        "size=#{size} workers=#{workers} formatted dictionary roundtrip")
      assert_equal(compressed,
        Zstd.compress(input, level: 1, checksum: true,
          dictionary: dict, workers: workers),
        "size=#{size} workers=#{workers} deterministic parallel output")
    end
    with_dict = Zstd.compress(data, level: 1, dictionary: dict, workers: 8)
    without = Zstd.compress(data, level: 1, workers: 8)
    assert(with_dict.size < without.size,
      "formatted dictionary helps parallel compression: #{with_dict.size} < #{without.size}")
  end
end

describe "zstd formatted dictionary streaming multi-block lifecycle" do
  it "streams multi-block formatted dictionary encode and decode with tiny buffers" do
    content = bytes_of("formatted dictionary content alpha beta gamma delta epsilon zeta eta theta " * 10)
    repeats = {37_u32, 120_u32, 400_u32}
    id = 0x7440_0001_u32
    dict = fd_hand_dict(content, id: id, repeats: repeats)
    builder = IO::Memory.new
    index = 0
    while builder.size < 300_000
      builder.write(content)
      builder.write_byte((97 + (index * 7) % 26).to_u8)
      index += 1
    end
    data = builder.to_slice[0, 300_000].dup
    frame = fd_streaming_encode(data, dict, input_chunk: 4099,
      output_size: 113)
    info = Zstd.frame_info(frame)
    assert_equal id, info.dictionary_id, "streaming frame emits formatted dictionary id"
    assert_nil info.frame_content_size, "streaming frame has unknown content size"
    types = fd_block_types(frame)
    assert types.size >= 3, "expected multi-block frame, got #{types.size} blocks"
    assert types.includes?(Zstd::BlockType::COMPRESSED),
      "expected compressed blocks under formatted dictionary: #{types.inspect}"
    assert_equal data, Zstd.decompress(frame, dictionary: dict),
      "one-shot decode of multi-block streaming formatted dictionary frame"
    assert_equal data, fd_streaming_decode(frame, dict, input_chunk: 5,
      output_size: 7), "multi-block formatted dictionary streaming decode"
    assert_raises(Zstd::UnsupportedError) { Zstd.decompress(frame) }
    wrong = fd_hand_dict(content, id: id + 1, repeats: repeats)
    assert_raises(Zstd::CorruptionError) do
      Zstd.decompress(frame, dictionary: wrong)
    end
  end

  it "decoder reset re-seeds formatted dictionary entropy and repeat state" do
    content = bytes_of("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    repeats = {10_u32, 20_u32, 30_u32}
    id = 0x7440_0002_u32
    dict = fd_hand_dict(content, id: id, repeats: repeats)
    literals = bytes_of("ab")
    sequences = [{0, 4, 1}, {2, 3, 1}, {0, 3, 2}]
    frame = fd_hand_frame(content, 3_u8, id, literals, false, sequences,
      Bytes.empty)
    expected = fd_expected_output(content, literals, sequences, repeats)
    decoder = Zstd::StreamingDecoder.new(dictionary: dict)
    assert_equal expected, fd_complete_stream(decoder, frame, 3, 5),
      "formatted dictionary repeat tables/offsets decode before reset"
    assert decoder.finished?, "first frame finished"
    decoder.reset
    refute decoder.finished?, "reset clears finished"
    assert_equal 0, decoder.history_size, "reset clears retained history"
    assert_equal 0, decoder.frames_completed, "reset clears frame count"
    assert_equal id, decoder.dictionary_id, "formatted dictionary id retained"
    assert_equal content, decoder.dictionary,
      "formatted dictionary content retained across reset"
    assert_equal expected, fd_complete_stream(decoder, frame, 5, 7),
      "reset re-seeds formatted dictionary tables and repeat offsets"
    # Reset mid-frame also discards partial state and re-seeds from the
    # retained formatted dictionary.
    mid = Zstd::StreamingDecoder.new(dictionary: dict)
    part = frame[0, frame.size // 2]
    mid.feed(part, Bytes.new(3))
    mid.reset
    assert_equal 0, mid.history_size, "mid-frame reset clears history"
    assert_equal expected, fd_complete_stream(mid, frame, 3, 5),
      "mid-frame reset re-seeds formatted dictionary state"
  end

  it "accepts open-ended formatted dictionary streams via end_input and close" do
    content = bytes_of("formatted open stream dictionary content alpha beta gamma " * 8)
    repeats = {100_u32, 200_u32, 300_u32}
    id = 0x7440_0003_u32
    dict = fd_hand_dict(content, id: id, repeats: repeats)
    first = bytes_of("formatted open stream dictionary content alpha beta gamma " * 20)
    second = bytes_of("second flushed formatted dictionary open part " * 15)
    expected = first + second
    encoder = Zstd::StreamingEncoder.new(dictionary: dict)
    collected = IO::Memory.new
    buffer = Bytes.new(128)
    [first, second].each do |part|
      offset = 0
      while offset < part.size
        result = encoder.feed(part[offset, part.size - offset], buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        offset += result.input_consumed
        flunk "formatted open feed stalled" if result.input_consumed == 0 && result.output_written == 0
      end
      loop do
        result = encoder.flush(buffer)
        collected.write(buffer[0, result.output_written]) if result.output_written > 0
        break unless result.needs_more_output?
        flunk "formatted open flush stalled" if result.output_written == 0
      end
    end
    loop do
      result = encoder.close(buffer)
      collected.write(buffer[0, result.output_written]) if result.output_written > 0
      break if result.closed? || result.frame_complete?
      flunk "formatted open close stalled" if result.output_written == 0
    end
    open_frame = collected.to_slice.dup
    assert_equal id, Zstd.frame_info(open_frame).dictionary_id,
      "open formatted dictionary frame carries its id"
    strict = Zstd::StreamingDecoder.new(dictionary: dict)
    assert_equal expected, fd_feed_all(strict, open_frame, 3, 5),
      "open formatted dictionary prefix decodes incrementally"
    assert_raises(Zstd::CorruptionError) { strict.finish(Bytes.new(16)) }
    refute strict.finished?, "rejected strict finish stays unfinished"
    [false, true].each do |use_close|
      decoder = Zstd::StreamingDecoder.new(dictionary: dict)
      opened = IO::Memory.new
      opened.write(fd_feed_all(decoder, open_frame, 5, 7))
      opened.write(fd_end_input_collect(decoder, 7, use_close: use_close))
      assert_equal expected, opened.to_slice.dup,
        "open formatted dictionary stream decodes via #{use_close ? "close" : "end_input"}"
      assert decoder.open_ended?, "open formatted dictionary stream is open-ended"
      decoder.reset
      refute decoder.open_ended?, "reset clears open-ended"
      complete = Zstd.compress(expected, dictionary: dict)
      assert_equal expected, fd_complete_stream(decoder, complete, 5, 7),
        "reset after open end re-seeds formatted dictionary for a complete frame"
    end
  end

  it "enforces streaming max_size output budgets with a formatted dictionary" do
    content = bytes_of("formatted budget dictionary content alpha beta gamma delta " * 8)
    repeats = {64_u32, 180_u32, 320_u32}
    dict = fd_hand_dict(content, id: 0x7440_0004_u32, repeats: repeats)
    data = bytes_of("formatted budget dictionary content alpha beta gamma delta " * 20)
    frame = Zstd.compress(data, dictionary: dict)
    assert_equal data, fd_streaming_decode(frame, dict, input_chunk: 3,
      output_size: 5, max_size: data.size),
      "max_size equal to actual output succeeds with formatted dictionary"
    assert_raises(Zstd::LimitError) do
      fd_streaming_decode(frame, dict, input_chunk: 3, output_size: 5,
        max_size: data.size - 1)
    end
    joined = fd_concat(frame, frame)
    expected = fd_concat(data, data)
    assert_equal expected, fd_streaming_decode(joined, dict, input_chunk: 7,
      output_size: 3, max_size: data.size * 2),
      "concatenated formatted dictionary frames share an output-only budget"
    assert_raises(Zstd::LimitError) do
      fd_streaming_decode(joined, dict, max_size: data.size * 2 - 1)
    end
  end

  it "interleaves raw and RLE blocks with compressed blocks under a formatted dictionary" do
    content = bytes_of("abcdefghijklmnopqrstuvwxyz0123456789")
    repeats = {10_u32, 20_u32, 30_u32}
    id = 0x1234_5678_u32
    dict = fd_hand_dict(content, id: id, repeats: repeats)
    lit1 = bytes_of("ab")
    seq1 = [{0, 4, 1}, {2, 3, 1}, {0, 3, 2}]
    block1 = fd_hand_block_payload(lit1, false, seq1)
    rle_count = 4
    rle_byte = 'Q'.ord.to_u8
    raw = bytes_of("RAW!")
    lit4 = bytes_of("cd")
    seq4 = [{2, 4, 1}, {0, 3, 2}]
    block4 = fd_hand_block_payload(lit4, false, seq4)
    frame = fd_hand_multi_frame(id, [
      {2_u8, block1.size, block1, false},
      {1_u8, rle_count, Bytes[rle_byte], false},
      {0_u8, raw.size, raw, false},
      {2_u8, block4.size, block4, true},
    ])
    history = content.to_a
    output = [] of UInt8
    rep = {10_i64, 20_i64, 30_i64}
    rep = fd_apply_compressed(history, output, lit1, seq1, rep)
    rle_count.times do
      output << rle_byte
      history << rle_byte
    end
    raw.each do |byte|
      output << byte
      history << byte
    end
    fd_apply_compressed(history, output, lit4, seq4, rep)
    expected = output.to_unsafe.to_slice(output.size).dup
    assert_equal [Zstd::BlockType::COMPRESSED, Zstd::BlockType::RLE,
                  Zstd::BlockType::RAW, Zstd::BlockType::COMPRESSED],
      fd_block_types(frame), "hand frame block types"
    assert_equal expected, Zstd.decompress(frame, dictionary: dict),
      "mixed block formatted dictionary frame decodes one-shot"
    assert_equal expected, fd_streaming_decode(frame, dict, input_chunk: 7,
      output_size: 5), "mixed block formatted dictionary frame decodes streaming"
  end
end

describe "zstd formatted dictionary LibZstd lifecycle" do
  it "decodes open-ended and reset frames through Dctx with a formatted dictionary" do
    content = bytes_of("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    repeats = {10_u32, 20_u32, 30_u32}
    id = 0x7440_0006_u32
    dict = fd_hand_dict(content, id: id, repeats: repeats)
    literals = bytes_of("ab")
    sequences = [{0, 4, 1}, {2, 3, 1}, {0, 3, 2}]
    payload = fd_hand_block_payload(literals, false, sequences)
    expected = fd_expected_output(content, literals, sequences, repeats)
    dctx = Zstd::LibZstd.create_dctx(dictionary: dict)
    open_frame = fd_hand_multi_frame(id, [{2_u8, payload.size, payload, false}])
    open_out = Bytes.new(4096)
    open_buf = Zstd::LibZstd::OutBuffer.new(open_out)
    open_in = Zstd::LibZstd::InBuffer.new(open_frame)
    open_result = dctx.decompress_stream(open_buf, open_in)
    refute open_result.frame_complete?, "unterminated hand frame is not complete"
    end_result = dctx.end_input(open_buf)
    assert end_result.open_ended?, "Dctx end_input accepts open dictionary frame"
    assert_equal expected, open_out[0, open_buf.pos],
      "Dctx decodes open formatted dictionary frame"
    dctx.reset
    complete_frame = fd_hand_multi_frame(id, [{2_u8, payload.size, payload, true}])
    complete_out = Bytes.new(4096)
    complete_buf = Zstd::LibZstd::OutBuffer.new(complete_out)
    complete_in = Zstd::LibZstd::InBuffer.new(complete_frame)
    complete_result = dctx.decompress_stream(complete_buf, complete_in)
    assert complete_result.frame_complete?,
      "Dctx completes formatted dictionary frame after reset"
    assert_equal expected, complete_out[0, complete_buf.pos],
      "Dctx reset re-seeds formatted dictionary tables and repeats"
    dctx.free
  end
end
