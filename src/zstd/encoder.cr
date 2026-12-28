module Zstd
  class Encoder
    getter level : Int32
    getter? checksum : Bool
    # Number of compression workers. `1` (the default) keeps the
    # single-threaded path and byte-identical output. Values above 1
    # split large one-shot inputs into deterministic contiguous chunks
    # (whole 128 KiB blocks) compressed in parallel as independent
    # blocks inside one standard frame.
    getter workers : Int32
    # Raw-content dictionary configured for this encoder, if any
    # (copied at construction; never mutated, never emitted).
    # Match history on the first block is seeded with the dictionary
    # tail bounded by the frame window (single-segment frames:
    # content size; otherwise the declared 8 MiB window), so
    # offsets may reference dictionary bytes; checksum and FCS
    # cover the input only. The dictionary is not emitted. Raw
    # dictionaries write no dictionary id; formatted dictionaries
    # write their ID in the frame header (issue #24) and seed the
    # initial repeat offsets.
    getter dictionary : Bytes?
    # Parsed form of `dictionary` (raw or formatted), or nil. For a
    # formatted dictionary only its content is used as history and
    # its ID is emitted in the frame header; its entropy tables are
    # not reused for emission (frames are self-describing apart from
    # the ID and content matches), and its repeat offsets seed the
    # encoder's repeat state so repeat codes stay in lockstep with
    # a decoder that initialized from the same dictionary.
    getter parsed_dictionary : Dictionary?

    @match_head : Array(Int32)?
    @match_prev : Array(Int32)?
    @seq_ptr : Pointer(Sequence)
    @seq_cap : Int32
    @seq_count : Int32
    @fast_seq_ptr : Pointer(Int32)
    @fast_seq_cap : Int32

    SINGLE_SEGMENT_LIMIT = 8_u64 * 1024_u64 * 1024_u64
    MAX_OFFSET           = 8 * 1024 * 1024
    MAX_MATCH_LENGTH     = 131_074

    # Size thresholds shared with the streaming encoder's effort and
    # incompressibility model (see `spec/encoder_parity_spec.cr`).
    FAST_TIER_MIN_SIZE     =    65_536
    HASH_LOG_SMALL_MAX     =    65_536
    FAST_LARGE_HASH_THRESH = 2_097_152
    INCOMPRESSIBLE_MIN     =    32_768
    HUFFMAN_SINGLE_MAX     =     1_023
    HUFFMAN_FOUR_SMALL_MAX =    16_383
    HUFFMAN_FOUR_LARGE_MAX =   262_143
    SEQUENCE_COUNT_ONE_MAX =       128
    SEQUENCE_COUNT_TWO_MAX =    0x7F00
    INITIAL_SEQ_CAPACITY   =    16_384

    LL_BASE = [
      0, 1, 2, 3, 4, 5, 6, 7,
      8, 9, 10, 11, 12, 13, 14, 15,
      16, 18, 20, 22, 24, 28, 32, 40,
      48, 64, 128, 256, 512, 1024, 2048, 4096,
      8192, 16384, 32768, 65536,
    ] of Int32

    LL_BITS = [
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0,
      1, 1, 1, 1, 2, 2, 3, 3,
      4, 6, 7, 8, 9, 10, 11, 12,
      13, 14, 15, 16,
    ] of Int32

    ML_BASE = [
      3, 4, 5, 6, 7, 8, 9, 10,
      11, 12, 13, 14, 15, 16, 17, 18,
      19, 20, 21, 22, 23, 24, 25, 26,
      27, 28, 29, 30, 31, 32, 33, 34,
      35, 37, 39, 41, 43, 47, 51, 59,
      67, 83, 99, 131, 259, 515, 1027, 2051,
      4099, 8195, 16387, 32771, 65539,
    ] of Int32

    ML_BITS = [
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0,
      1, 1, 1, 1, 2, 2, 3, 3,
      4, 4, 5, 7, 8, 9, 10, 11,
      12, 13, 14, 15, 16,
    ] of Int32

    CODE_SMALL_LIMIT = 256

    LL_PACKED = begin
      table = StaticArray(UInt32, CODE_SMALL_LIMIT).new(0_u32)
      code = 0
      i = 0
      while i < CODE_SMALL_LIMIT
        while code + 1 < LL_BASE.size && LL_BASE[code + 1] <= i
          code += 1
        end
        table[i] = code.to_u32 | (LL_BITS[code].to_u32 << 8) | (LL_BASE[code].to_u32 << 16)
        i += 1
      end
      table
    end

    ML_PACKED = begin
      table = StaticArray(UInt32, CODE_SMALL_LIMIT).new(0_u32)
      code = 0
      i = 0
      while i < CODE_SMALL_LIMIT
        while code + 1 < ML_BASE.size && ML_BASE[code + 1] <= i
          code += 1
        end
        table[i] = code.to_u32 | (ML_BITS[code].to_u32 << 8) | (ML_BASE[code].to_u32 << 16)
        i += 1
      end
      table
    end

    private struct Sequence
      getter literals_length : Int32
      getter offset : Int32
      getter match_length : Int32

      def initialize(@literals_length : Int32, @offset : Int32, @match_length : Int32)
      end
    end

    private class SeqScratch
      property codes : Slice(Int32)
      # Packed per-sequence extra bits (low 24) and bit count (high 8).
      # Extra values fit below 2^23 (offsets are capped at MAX_OFFSET and
      # LL/ML extra bits fit their code's bit width), and bit counts are
      # <= 30, so the pack is lossless.
      property xtra : Slice(Int32)
      property updates : Slice(UInt32)
      property freq : Slice(Int32)

      def initialize
        @codes = Slice(Int32).empty
        @xtra = Slice(Int32).empty
        @updates = Slice(UInt32).empty
        @freq = Slice(Int32).empty
      end

      def ensure(n : Int32, freq_n : Int32) : Nil
        if @codes.size < n
          @codes = Slice(Int32).new(n)
          @xtra = Slice(Int32).new(n)
        end
        @updates = Slice(UInt32).new(n) if @updates.size < n
        @freq = Slice(Int32).new(freq_n, 0) if @freq.size < freq_n
      end
    end

    private class FastFse
      @rows : Pointer(UInt16)
      @row_for : Pointer(Int32)
      @entries : Pointer(FSE::Entry)
      @state_offsets : Pointer(Int32)
      @states : Pointer(Int32)
      @accuracy_log : Int32

      def initialize(table : FSE::DecodeTable)
        codec = FSE::EncodeCodec.for(table)
        @rows = codec.direct_rows.to_unsafe
        @row_for = codec.row_for_array.to_unsafe
        @entries = codec.entries_slice.to_unsafe
        @state_offsets = codec.state_offsets_array.to_unsafe
        @states = codec.states_slice.to_unsafe
        @accuracy_log = table.accuracy_log
      end

      getter accuracy_log : Int32

      @[AlwaysInline]
      def initial(symbol : Int32) : Int32
        @states[@state_offsets[symbol]]
      end

      @[AlwaysInline]
      def step(symbol : Int32, s_next : Int32) : UInt32
        state = @rows[@row_for[symbol] + s_next].to_i32
        entry = @entries[state]
        bits = entry.nb_bits
        value = s_next - entry.baseline
        value.to_u32 | (bits.to_u32 << 10) | (state.to_u32 << 16)
      end
    end

    private struct CachedFsePlan
      getter plan : FSE::PlanChoice
      @freqs : Slice(Int32)
      @previous : FSE::DecodeTable?
      @signature : UInt64?

      def initialize(@plan : FSE::PlanChoice, freqs : Slice(Int32),
                     @previous : FSE::DecodeTable?, @signature : UInt64? = nil)
        @freqs = freqs.dup
      end

      def matches?(freqs : Slice(Int32), previous : FSE::DecodeTable?,
                   signature : UInt64? = nil) : Bool
        return false unless @freqs.size == freqs.size
        mine = @freqs.to_unsafe
        theirs = freqs.to_unsafe
        i = 0
        n = freqs.size
        while i < n
          return false if mine[i] != theirs[i]
          i += 1
        end
        return false unless @signature == signature
        if cached = @previous
          other = previous
          return false unless other && cached.same_as?(other)
        else
          return false unless previous.nil?
        end
        true
      end
    end

    private def codes_signature(codes : Slice(Int32)) : UInt64
      hash = 0xCBF29CE484222325_u64
      ptr = codes.to_unsafe
      i = 0
      while i < codes.size
        hash = (hash ^ ptr[i].to_u32.to_u64) &* 0x100000001B3_u64
        i += 1
      end
      hash ^ codes.size.to_u64
    end

    private def cached_frequency_plan(cache : CachedFsePlan?, n : Int32,
                                      max_symbol : Int32, max_accuracy_log : Int32,
                                      previous : FSE::DecodeTable?, frequencies : Slice(Int32),
                                      predefined : FSE::DecodeTable?) : {FSE::PlanChoice?, CachedFsePlan?}
      if cache && cache.matches?(frequencies, previous)
        @plan_cache_hits += 1
        {cache.plan, cache}
      else
        plan = FSE.plan_for_encoder(n, max_symbol, max_accuracy_log, previous, frequencies, predefined)
        {plan, plan ? CachedFsePlan.new(plan, frequencies, previous) : nil}
      end
    end

    private def cached_exact_plan(cache : CachedFsePlan?, codes : Slice(Int32),
                                  max_symbol : Int32, max_accuracy_log : Int32,
                                  predefined : FSE::DecodeTable, previous : FSE::DecodeTable?,
                                  updates : Slice(UInt32),
                                  frequencies : Slice(Int32)) : {FSE::EncodePlan, CachedFsePlan}
      n = codes.size
      signature = codes_signature(codes)
      if cache && cache.matches?(frequencies, previous, signature)
        choice = cache.plan
        begin
          if choice.mode == FSE::MODE_RLE
            updates.to_unsafe.clear(n - 1) if n > 1
            state = 0
          else
            state, _ = FSE::EncodeCodec.for(choice.table).encode_into(codes, updates)
          end
          plan = FSE::EncodePlan.new(choice.mode, choice.table, choice.description,
            choice.rle_symbol, state, updates[0, n - 1], choice.cost_bits)
          @plan_cache_hits += 1
          return {plan, cache}
        rescue ArgumentError
        end
      end
      plan = FSE.plan_encoding(codes, max_symbol, max_accuracy_log, predefined,
        previous, updates, frequencies)
      choice = FSE::PlanChoice.new(plan.mode, plan.table, plan.description,
        plan.rle_symbol, plan.cost_bits)
      {plan, CachedFsePlan.new(choice, frequencies, previous, signature)}
    end

    PARALLEL_MIN_SIZE = MAX_BLOCK_SIZE * 2

    def initialize(@level : Int32 = DEFAULT_LEVEL, @checksum : Bool = true,
                   dictionary : Bytes? = nil, @workers : Int32 = 1,
                   parsed_dictionary : Dictionary? = nil)
      if @level < MIN_LEVEL || @level > MAX_LEVEL
        raise ArgumentError.new("invalid zstd compression level #{@level}")
      end
      if @workers < 1
        raise ArgumentError.new("invalid worker count #{@workers}: must be >= 1")
      end
      @standalone_blocks = false
      @parsed_dictionary = parsed_dictionary || Dictionary.parse(dictionary)
      @dictionary = @parsed_dictionary.try(&.content)
      @frame_total_input = nil
      @match_head = nil
      @match_prev = nil
      @key_mask = SHORT_KEY_MASK
      @match_start = 5
      @seq_ptr = Pointer(Sequence).null
      @seq_cap = 0
      @seq_count = 0
      @fast_seq_ptr = Pointer(Int32).null
      @fast_seq_cap = 0
      @lit_buf = Bytes.empty
      @lit_size = 0
      @writer = BitWriter.new
      @block_io = IO::Memory.new
      @ll_scratch = SeqScratch.new
      @of_scratch = SeqScratch.new
      @ml_scratch = SeqScratch.new
      @ll_plan_cache = nil.as(CachedFsePlan?)
      @of_plan_cache = nil.as(CachedFsePlan?)
      @ml_plan_cache = nil.as(CachedFsePlan?)
      @plan_cache_hits = 0
    end

    protected def plan_cache_hits : Int32
      @plan_cache_hits
    end

    def compress(data : String) : Bytes
      compress(data.to_slice)
    end

    # Upper-bound output size for a frame of *size* bytes (header +
    # per-block headers + checksum margin). Computed in Int64 so inputs
    # near the 2 GiB `Bytes` ceiling cannot overflow before the capacity
    # clamp; used only as an IO::Memory capacity hint.
    protected def self.output_plan_for(size : Int64) : Int64
      blocks = (size + MAX_BLOCK_SIZE - 1) // MAX_BLOCK_SIZE
      size + 64_i64 + blocks * 3_i64
    end

    protected def self.output_capacity_for(size : Int64) : Int32
      plan = output_plan_for(size)
      plan > Int32::MAX.to_i64 ? Int32::MAX : plan.to_i32
    end

    def compress(data : Bytes) : Bytes
      if @workers > 1 && data.size >= PARALLEL_MIN_SIZE
        return compress_parallel(data)
      end
      output_plan = Encoder.output_capacity_for(data.size.to_i64)
      incompressible = incompressible_output?(data)
      # Start small and let IO::Memory grow geometrically so compressible
      # inputs do not reserve an input-sized output buffer up front. Raw
      # incompressible output is near input size, so size it up front to
      # avoid repeated growth copies.
      io = IO::Memory.new(incompressible ? output_plan : Math.min(output_plan, 1024))
      if data.size >= LONG_KEY_THRESHOLD
        if @level <= 3
          @key_mask = LONG_KEY_MASK
          @match_start = 7
        else
          @key_mask = FULL_KEY_MASK
          @match_start = 8
        end
      else
        @key_mask = SHORT_KEY_MASK
        @match_start = 5
      end
      @frame_total_input = data.size.to_u64
      write_frame_header(io, data.size)
      write_blocks(io, data, true, incompressible)
      if @checksum
        Zstd.write_u32_le(io, (XXH64.digest(data) & 0xFFFF_FFFF_u64).to_u32)
      end
      io.to_slice
    ensure
      @frame_total_input = nil
    end

    # Deterministic block-aligned split compressed by a worker per
    # contiguous chunk. Each chunk is encoded as a sequence of
    # standalone blocks (no repeat-offset codes, no repeat FSE table
    # mode, fresh match history per chunk; the first chunk may seed
    # matches from the dictionary) and its block payloads are
    # concatenated under one frame header/checksum. Output is valid for
    # any decoder and deterministic for a given worker count.
    private def compress_parallel(data : Bytes) : Bytes
      ranges = parallel_chunk_ranges(data)

      results = Array(Bytes?).new(ranges.size, nil)
      errors = Array(Exception?).new(ranges.size, nil)
      threads = [] of Thread
      ranges.each_with_index do |range, idx|
        start, length, is_last = range
        threads << spawn_parallel_job(idx, start, length, is_last, data, results, errors)
      end
      threads.each(&.join)
      errors.each do |ex|
        raise ex if ex
      end

      payload_size = 0_i64
      results.each do |chunk_blocks|
        payload_size += chunk_blocks.size.to_i64 if chunk_blocks
      end
      capacity = payload_size + 64_i64
      io = IO::Memory.new(capacity > Int32::MAX.to_i64 ? Int32::MAX : capacity.to_i32)
      @frame_total_input = data.size.to_u64
      write_frame_header(io, data.size)
      results.each do |chunk_blocks|
        io.write(chunk_blocks) if chunk_blocks
      end
      if @checksum
        Zstd.write_u32_le(io, (XXH64.digest(data) & 0xFFFF_FFFF_u64).to_u32)
      end
      io.to_slice
    ensure
      @frame_total_input = nil
    end

    # Deterministic block-aligned partition of *data* into exactly
    # `min(workers, total_blocks)` contiguous ranges, each spanning
    # whole 128 KiB blocks. Quotient blocks go to every range and the
    # remainder is handed one extra block at a time to the leading
    # ranges, so no job is dropped when `total_blocks` is not divisible
    # by the job count. Returns `{start, length, is_last}` tuples in
    # input order; only the final range ends at the input end.
    protected def self.parallel_chunk_ranges_for(data_size : Int64, workers : Int32) : Array(Tuple(Int32, Int32, Bool))
      if data_size > Int32::MAX.to_i64
        raise LimitError.new("input too large for a single zstd frame: #{data_size} bytes (maximum #{Int32::MAX})")
      end
      total_blocks = (data_size + MAX_BLOCK_SIZE - 1) // MAX_BLOCK_SIZE
      jobs = Math.min(workers.to_i64, total_blocks).to_i32
      return [] of Tuple(Int32, Int32, Bool) if jobs <= 0
      base = total_blocks // jobs
      remainder = total_blocks % jobs
      ranges = [] of Tuple(Int32, Int32, Bool)
      block = 0_i64
      jobs.times do |idx|
        count = base + (idx < remainder ? 1_i64 : 0_i64)
        start = block * MAX_BLOCK_SIZE
        block += count
        stop = Math.min(data_size, block * MAX_BLOCK_SIZE)
        ranges << {start.to_i32, (stop - start).to_i32, stop >= data_size}
      end
      ranges
    end

    protected def parallel_chunk_ranges(data : Bytes) : Array(Tuple(Int32, Int32, Bool))
      Encoder.parallel_chunk_ranges_for(data.size.to_i64, @workers)
    end

    # Worker entrypoint; the helper method gives each thread its own
    # captured start/length/idx values (a loop-local closure would
    # share the mutated loop variables between threads).
    private def spawn_parallel_job(idx : Int32, start : Int32, length : Int32,
                                   is_last : Bool, data : Bytes,
                                   results : Array(Bytes?),
                                   errors : Array(Exception?)) : Thread
      Thread.new do
        parsed = idx == 0 ? @parsed_dictionary : nil
        enc = Encoder.new(level: @level, checksum: false,
          workers: 1, parsed_dictionary: parsed)
        results[idx] = enc.encode_blocks_only(data[start, length], is_last)
      rescue ex
        errors[idx] = ex
      end
    end

    # Encodes *data* into block payloads only (no frame header/checksum)
    # for one parallel chunk, with Last_Block set only when
    # *final_block* is true. Repeat-offset codes and repeat FSE tables
    # are disabled so every emitted block is independent of decoder
    # state carried from earlier chunks.
    protected def encode_blocks_only(data : Bytes, final_block : Bool) : Bytes
      output_plan = Encoder.output_capacity_for(data.size.to_i64)
      incompressible = incompressible_output?(data)
      io = IO::Memory.new(incompressible ? output_plan : Math.min(output_plan, 1024))
      @standalone_blocks = true
      if data.size >= LONG_KEY_THRESHOLD
        if @level <= 3
          @key_mask = LONG_KEY_MASK
          @match_start = 7
        else
          @key_mask = FULL_KEY_MASK
          @match_start = 8
        end
      else
        @key_mask = SHORT_KEY_MASK
        @match_start = 5
      end
      @frame_total_input = data.size.to_u64
      write_blocks(io, data, final_block, incompressible)
      io.to_slice
    ensure
      @frame_total_input = nil
      @standalone_blocks = false
    end

    # Dictionary ID to emit (formatted dictionaries only; 0 = none/raw).
    def dictionary_id : UInt32
      parsed = @parsed_dictionary
      return 0_u32 unless parsed && parsed.formatted?
      parsed.id
    end

    private def initial_repeats : {Int32, Int32, Int32}
      parsed = @parsed_dictionary
      return {1, 4, 8} unless parsed && parsed.formatted?
      r = parsed.repeat_offsets
      {r[0].to_i32, r[1].to_i32, r[2].to_i32}
    end

    private def write_frame_header(io : IO, length : Int32) : Nil
      Zstd.write_u32_le(io, MAGIC)
      size = length.to_u64
      single_segment = size <= SINGLE_SEGMENT_LIMIT
      fcs_flag = if size <= 255_u64
                   0_u8
                 elsif size <= 65_791_u64
                   1_u8
                 elsif size <= 0xFFFF_FFFF_u64
                   2_u8
                 else
                   3_u8
                 end
      did_flag = dictionary_id == 0 ? 0_u32 : 3_u32
      descriptor = ((fcs_flag.to_u32 << 6) |
                    (single_segment ? 0x20_u32 : 0_u32) |
                    (@checksum ? 0x04_u32 : 0_u32) | did_flag).to_u8
      io.write_byte(descriptor)
      io.write_byte(0x68_u8) unless single_segment
      Zstd.write_u32_le(io, dictionary_id) if did_flag != 0
      case fcs_flag
      when 0_u8
        io.write_byte(size.to_u8)
      when 1_u8
        Zstd.write_u16_le(io, (size - 256_u64).to_u16)
      when 2_u8
        Zstd.write_u32_le(io, size.to_u32)
      else
        Zstd.write_u64_le(io, size)
      end
    end

    private def write_blocks(io : IO, data : Bytes, final_block : Bool = true,
                             incompressible : Bool? = nil) : Nil
      if data.empty?
        write_block_header(io, final_block, BlockType::RAW, 0)
        return
      end
      if all_same_byte?(data)
        write_rle_blocks(io, data, final_block)
        return
      end
      # Repeat-offset state is per frame (RFC 8878): it starts at
      # {1, 4, 8} here and persists across the blocks of this frame.
      # Only a compressed block actually emitted advances it (see
      # `write_chunk`); raw/RLE blocks leave the decoder's state
      # untouched, so they must leave ours untouched too.
      #
      # The previous block's FSE sequence tables are likewise kept
      # per symbol type so a later block can emit repeat-table mode
      # (mode 3) when that table is cheapest; they advance only
      # when a compressed block is actually emitted.
      repeats = initial_repeats
      tables = SequencesState.new
      history = dictionary_history
      bias = history.size
      # Dictionary history is addressed virtually before the caller's
      # input instead of joining it with the whole input into a new
      # buffer; `MatchSource` reads the two ranges transparently.
      source = MatchSource.new(data.to_unsafe, history.to_unsafe, bias, data.size)
      if history.empty? && write_special_paths(io, data, repeats, tables, final_block, incompressible)
        return
      end
      hash_log = data.size <= HASH_LOG_SMALL_MAX ? 16 : 17
      hash_shift = 64 - hash_log
      max_offset_u64 = effective_max_offset_for
      max_offset = max_offset_u64 > Int32::MAX.to_u64 ? Int32::MAX : max_offset_u64.to_i32
      ring_size = chain_ring_size(max_offset)
      key_mask = @key_mask
      match_start = @match_start
      head_ptr, prev_ptr, chain_mask = match_buffers(hash_log, ring_size)
      i = 0
      while i < bias
        insert_position(source, i, head_ptr, prev_ptr, hash_shift, chain_mask, key_mask)
        i += 1
      end
      offset = 0
      while offset < data.size
        chunk_size = Math.min(MAX_BLOCK_SIZE, data.size - offset)
        chunk = data[offset, chunk_size]
        last = final_block && offset + chunk_size >= data.size
        repeats, tables = write_chunk(io, chunk, last, repeats, tables,
          source, bias + offset, head_ptr, prev_ptr, hash_shift, chain_mask, key_mask, match_start)
        offset += chunk_size
      end
    end

    private def write_special_paths(io : IO, data : Bytes,
                                    repeats : {Int32, Int32, Int32},
                                    tables : SequencesState,
                                    final_block : Bool = true,
                                    incompressible : Bool? = nil) : Bool
      period = periodic_period(data)
      if period > 0
        write_periodic_blocks(io, data, period, repeats, tables, final_block)
        return true
      end
      if data.size >= FAST_PATH_MIN_SIZE
        raw = incompressible.nil? ? incompressible_large?(data) : incompressible
        if raw
          write_raw_blocks(io, data, final_block)
          return true
        end
      end
      if fast_tier_path?(data)
        write_fast_blocks(io, data, repeats, tables, final_block)
        return true
      end
      false
    end

    protected def fast_tier_path?(data : Bytes) : Bool
      return false if data.size < FAST_TIER_MIN_SIZE
      return true if @level <= 3
      data.size <= MAX_BLOCK_SIZE && high_entropy?(data)
    end

    protected def fast_dense_match_limit : Int32
      case @level
      when 2 then 12
      when 3 then 18
      else        0
      end
    end

    private def write_rle_blocks(io : IO, data : Bytes, final_block : Bool = true) : Nil
      offset = 0
      while offset < data.size
        chunk_size = Math.min(MAX_BLOCK_SIZE, data.size - offset)
        last = final_block && offset + chunk_size >= data.size
        write_block_header(io, last, BlockType::RLE, chunk_size)
        io.write_byte(data[offset])
        offset += chunk_size
      end
    end

    private def write_raw_blocks(io : IO, data : Bytes, final_block : Bool = true) : Nil
      offset = 0
      while offset < data.size
        chunk_size = Math.min(MAX_BLOCK_SIZE, data.size - offset)
        last = final_block && offset + chunk_size >= data.size
        write_block_header(io, last, BlockType::RAW, chunk_size)
        io.write(data[offset, chunk_size])
        offset += chunk_size
      end
    end

    PERIODIC_MIN_SIZE    = 65_536
    PERIODIC_MAX_PERIOD  =    256
    PERIODIC_SAMPLE_SIZE =   1024

    # Smallest period p (2..PERIODIC_MAX_PERIOD) that repeats across the
    # whole input, or 0 if none. Constant data returns 0 so the existing
    # per-block RLE path stays in charge. The sample's minimal period is
    # the only candidate that needs a full verification: any shorter
    # period found globally would also be a period of the prefix.
    private def periodic_period(data : Bytes) : Int32
      size = data.size
      return 0 if size < PERIODIC_MIN_SIZE
      sample = Math.min(size, PERIODIC_SAMPLE_SIZE)
      ptr = data.to_unsafe
      period = 0
      p = 1
      while p <= PERIODIC_MAX_PERIOD && p < sample
        ok = true
        i = p
        while i < sample
          if ptr[i] != ptr[i &- p]
            ok = false
            break
          end
          i &+= 1
        end
        if ok
          period = p
          break
        end
        p &+= 1
      end
      return 0 if period <= 1
      limit = size &- period
      return 0 unless data[period, limit] == data[0, limit]
      period
    end

    private def write_periodic_blocks(io : IO, data : Bytes, period : Int32,
                                      repeats : {Int32, Int32, Int32},
                                      tables : SequencesState,
                                      final_block : Bool = true) : Nil
      offset = 0
      first = true
      while offset < data.size
        chunk_size = Math.min(MAX_BLOCK_SIZE, data.size - offset)
        chunk = data[offset, chunk_size]
        last = final_block && offset + chunk_size >= data.size
        # A 1-2 byte tail after full periodic blocks cannot form a
        # valid zstd match (minimum match length is 3); emit it raw.
        if chunk_size < 3
          write_block_header(io, last, BlockType::RAW, chunk_size)
          io.write(chunk)
          offset += chunk_size
          next
        end
        @lit_size = 0
        @seq_count = 0
        if first
          append_literals(data.to_unsafe, period)
          push_seq(period, period, chunk_size &- period)
          first = false
        else
          push_seq(0, period, chunk_size)
        end
        literals = Slice.new(@lit_buf.to_unsafe, @lit_size)
        sequences = Slice.new(@seq_ptr, @seq_count)
        compressed, new_repeats, new_tables = build_compressed_block(
          literals, sequences, repeats, tables, chunk_size, literals.size <= 16)
        if compressed && compressed.size < chunk_size
          write_block_header(io, last, BlockType::COMPRESSED, compressed.size)
          io.write(compressed)
          repeats = new_repeats
          tables = new_tables
        else
          write_block_header(io, last, BlockType::RAW, chunk_size)
          io.write(chunk)
        end
        offset += chunk_size
      end
    end

    # Per-frame previous-block sequence tables (one per symbol
    # type), used for repeat-table mode emission. A fresh instance
    # marks "no previous compressed block in this frame".
    private struct SequencesState
      getter ll_table : FSE::DecodeTable?
      getter of_table : FSE::DecodeTable?
      getter ml_table : FSE::DecodeTable?

      def initialize(@ll_table : FSE::DecodeTable? = nil,
                     @of_table : FSE::DecodeTable? = nil,
                     @ml_table : FSE::DecodeTable? = nil)
      end

      def with_tables(ll : FSE::DecodeTable, of : FSE::DecodeTable,
                      ml : FSE::DecodeTable) : SequencesState
        SequencesState.new(ll, of, ml)
      end
    end

    # Virtual view over optional dictionary history immediately followed
    # by the caller's input bytes. Positions are indexed on the combined
    # logical timeline (`0...prefix_size` is the dictionary tail,
    # `prefix_size...size` is the input) without materializing a joined
    # whole-input copy. Matches crossing the prefix/input boundary read
    # exactly the bytes a joined buffer would have contained.
    private struct MatchSource
      getter input : Pointer(UInt8)
      getter prefix : Pointer(UInt8)
      getter prefix_size : Int32
      getter size : Int32

      def initialize(@input : Pointer(UInt8), @prefix : Pointer(UInt8),
                     @prefix_size : Int32, data_size : Int32)
        @size = @prefix_size + data_size
      end

      @[AlwaysInline]
      def byte_at(pos : Int32) : UInt8
        if pos < @prefix_size
          @prefix[pos]
        else
          @input[pos - @prefix_size]
        end
      end

      @[AlwaysInline]
      def load_u64(pos : Int32) : UInt64
        if pos >= @prefix_size
          Zstd.load_u64_le(@input + (pos - @prefix_size))
        elsif pos + 8 <= @prefix_size
          Zstd.load_u64_le(@prefix + pos)
        else
          raw = 0_u64
          k = 0
          while k < 8
            raw |= byte_at(pos + k).to_u64 << (8 * k)
            k += 1
          end
          raw
        end
      end

      @[AlwaysInline]
      def input_ptr(pos : Int32) : Pointer(UInt8)
        @input + (pos - @prefix_size)
      end
    end

    FAST_PATH_MIN_SIZE = 524_288
    FAST_MAX_SEQUENCES = (MAX_BLOCK_SIZE // 8) + 2

    private def scan_fast_small(data_ptr : Pointer(UInt8), block_pos : Int32, block_end : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                hash_shift : Int32, head_ptr : Pointer(Int32),
                                max_offset : Int32,
                                repeats : {Int32, Int32, Int32},
                                ll_freq_ptr : Pointer(Int32), of_freq_ptr : Pointer(Int32),
                                ml_freq_ptr : Pointer(Int32),
                                fast_seq_ptr : Pointer(Int32),
                                dense_limit : Int32 = 0) : {Int32, Int32, {Int32, Int32, Int32}}
      r1, r2, r3 = repeats
      ll_packed_ptr = LL_PACKED.to_unsafe
      ml_packed_ptr = ML_PACKED.to_unsafe
      ll_base_ptr = LL_BASE.to_unsafe
      ll_bits_tab = LL_BITS.to_unsafe
      ml_base_ptr = ML_BASE.to_unsafe
      ml_bits_tab = ML_BITS.to_unsafe
      count = 0
      extras_bits = 0
      anchor = block_pos
      pos = block_pos
      fast_limit = block_end - 8
      while pos < fast_limit
        key = Zstd.load_u64_le(data_ptr + pos)
        lh = hash_key(key, hash_shift)
        lv = head_ptr[lh]
        head_ptr[lh] = pos &+ 1
        if lv > 0
          cand = lv &- 1
          if cand < pos && pos &- cand <= max_offset &&
             Zstd.load_u64_le(data_ptr + cand) == key
            remaining = block_end &- pos
            max_len = remaining < MAX_MATCH_LENGTH ? remaining : MAX_MATCH_LENGTH
            match_len = extend_match(data_ptr, cand, pos, 8, max_len)
            limit = pos &- anchor
            limit = cand if cand < limit
            while limit >= 8
              w1 = Zstd.load_u64_le(data_ptr + (pos &- 8))
              w2 = Zstd.load_u64_le(data_ptr + (cand &- 8))
              if w1 == w2
                pos &-= 8
                cand &-= 8
                match_len &+= 8
                limit &-= 8
              else
                k = (w1 ^ w2).leading_zeros_count >> 3
                pos &-= k
                cand &-= k
                match_len &+= k
                limit = 0
              end
            end
            while limit > 0 && data_ptr[cand &- 1] == data_ptr[pos &- 1]
              cand &-= 1
              pos &-= 1
              match_len &+= 1
              limit &-= 1
            end
            lit_len = pos &- anchor
            append_literals(data_ptr + anchor, lit_len) if lit_len > 0
            ml_len = match_len
            if ml_len <= 18
              ml_code = ml_len &- 3
              ml_bits = 0
              ml_extra = 0
            elsif ml_len < CODE_SMALL_LIMIT
              v = ml_packed_ptr[ml_len]
              ml_code = (v & 0xFF).to_i32
              ml_bits = ((v >> 8) & 0xFF).to_i32
              ml_extra = ml_len &- (v >> 16).to_i32
            else
              ml_code = binary_code(ML_BASE, ml_len)
              ml_bits = ml_bits_tab[ml_code]
              ml_extra = ml_len &- ml_base_ptr[ml_code]
            end
            match_offset = pos &- cand
            if lit_len == 0
              ll_code = 0
              ll_bits = 0
              ll_extra = 0
            elsif lit_len <= 15
              ll_code = lit_len
              ll_bits = 0
              ll_extra = 0
            elsif lit_len < CODE_SMALL_LIMIT
              v = ll_packed_ptr[lit_len]
              ll_code = (v & 0xFF).to_i32
              ll_bits = ((v >> 8) & 0xFF).to_i32
              ll_extra = lit_len &- (v >> 16).to_i32
            else
              ll_code = binary_code(LL_BASE, lit_len)
              ll_bits = ll_bits_tab[ll_code]
              ll_extra = lit_len &- ll_base_ptr[ll_code]
            end
            offset_value, r1, r2, r3 = resolve_offset_value(match_offset, lit_len, r1, r2, r3)
            of_code = 31 &- offset_value.leading_zeros_count
            of_bits = of_code
            of_extra = offset_value &- (1_i32.unsafe_shl(of_code))
            extras_bits = extras_bits &+ ll_bits &+ ml_bits &+ of_bits
            ll_freq_ptr[ll_code] = ll_freq_ptr[ll_code] &+ 1
            ml_freq_ptr[ml_code] = ml_freq_ptr[ml_code] &+ 1
            of_freq_ptr[of_code] = of_freq_ptr[of_code] &+ 1
            sp = fast_seq_ptr + count * 4
            sp[0] = ll_code | (of_code << 8) | (ml_code << 16)
            sp[1] = ll_extra | (ll_bits << 24)
            sp[2] = of_extra | (of_bits << 24)
            sp[3] = ml_extra | (ml_bits << 24)
            count &+= 1
            if dense_limit > 0
              match_end = pos &+ match_len
              if match_len <= dense_limit
                ii = pos &+ 1
                while ii < match_end && ii < fast_limit
                  kk = Zstd.load_u64_le(data_ptr + ii)
                  head_ptr[hash_key(kk, hash_shift)] = ii &+ 1
                  ii &+= 1
                end
              else
                i1 = pos &+ 1
                if i1 < fast_limit
                  k1 = Zstd.load_u64_le(data_ptr + i1)
                  head_ptr[hash_key(k1, hash_shift)] = i1 &+ 1
                end
                i2 = pos &+ (match_len >> 1)
                if i2 > pos && i2 < fast_limit
                  k2 = Zstd.load_u64_le(data_ptr + i2)
                  head_ptr[hash_key(k2, hash_shift)] = i2 &+ 1
                end
                i3 = match_end &- 1
                if i3 > pos && i3 < fast_limit
                  k3 = Zstd.load_u64_le(data_ptr + i3)
                  head_ptr[hash_key(k3, hash_shift)] = i3 &+ 1
                end
              end
            else
              i1 = pos &+ 1
              if i1 < fast_limit
                k1 = Zstd.load_u64_le(data_ptr + i1)
                head_ptr[hash_key(k1, hash_shift)] = i1 &+ 1
              end
              i2 = pos &+ (match_len >> 1)
              if i2 > pos && i2 < fast_limit
                k2 = Zstd.load_u64_le(data_ptr + i2)
                head_ptr[hash_key(k2, hash_shift)] = i2 &+ 1
              end
              i3 = pos &+ match_len &- 1
              if i3 > pos && i3 < fast_limit
                k3 = Zstd.load_u64_le(data_ptr + i3)
                head_ptr[hash_key(k3, hash_shift)] = i3 &+ 1
              end
            end
            pos &+= match_len
            anchor = pos
            next
          end
        end
        step = ((pos &- anchor) >> SEARCH_STRENGTH) &+ 1
        pos &+= step
        pos = fast_limit if pos > fast_limit || pos < 0
      end
      if anchor < block_end
        append_literals(data_ptr + anchor, block_end - anchor)
      end
      {count, extras_bits, {r1, r2, r3}}
    end

    private def scan_fast_large(data_ptr : Pointer(UInt8), block_pos : Int32, block_end : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                hash_shift : Int32, head_ptr : Pointer(Int32),
                                max_offset : Int32,
                                repeats : {Int32, Int32, Int32},
                                ll_freq_ptr : Pointer(Int32), of_freq_ptr : Pointer(Int32),
                                ml_freq_ptr : Pointer(Int32),
                                fast_seq_ptr : Pointer(Int32),
                                dense_limit : Int32 = 0) : {Int32, Int32, {Int32, Int32, Int32}}
      r1, r2, r3 = repeats
      ll_packed_ptr = LL_PACKED.to_unsafe
      ml_packed_ptr = ML_PACKED.to_unsafe
      ll_base_ptr = LL_BASE.to_unsafe
      ll_bits_tab = LL_BITS.to_unsafe
      ml_base_ptr = ML_BASE.to_unsafe
      ml_bits_tab = ML_BITS.to_unsafe
      anchor = block_pos
      pos = block_pos
      fast_limit = block_end - 12
      count = 0
      extras_bits = 0
      while pos < fast_limit
        key = Zstd.load_u64_le(data_ptr + pos)
        w2 = Zstd.load_u64_le(data_ptr + pos + 4)
        lh = hash_key(key ^ (w2 &* 0xD6E8FEB86659FD93_u64), hash_shift)
        lv = head_ptr[lh]
        head_ptr[lh] = pos &+ 1
        if lv > 0
          cand = lv &- 1
          if cand < pos && pos &- cand <= max_offset &&
             Zstd.load_u64_le(data_ptr + cand) == key &&
             Zstd.load_u64_le(data_ptr + cand + 4) == w2
            remaining = block_end &- pos
            max_len = remaining < MAX_MATCH_LENGTH ? remaining : MAX_MATCH_LENGTH
            match_len = extend_match(data_ptr, cand, pos, 12, max_len)
            lit_len = pos &- anchor
            append_literals(data_ptr + anchor, lit_len) if lit_len > 0
            ml_len = match_len
            if ml_len <= 18
              ml_code = ml_len &- 3
              ml_bits = 0
              ml_extra = 0
            elsif ml_len < CODE_SMALL_LIMIT
              v = ml_packed_ptr[ml_len]
              ml_code = (v & 0xFF).to_i32
              ml_bits = ((v >> 8) & 0xFF).to_i32
              ml_extra = ml_len &- (v >> 16).to_i32
            else
              ml_code = binary_code(ML_BASE, ml_len)
              ml_bits = ml_bits_tab[ml_code]
              ml_extra = ml_len &- ml_base_ptr[ml_code]
            end
            match_offset = pos &- cand
            if lit_len == 0
              ll_code = 0
              ll_bits = 0
              ll_extra = 0
            elsif lit_len <= 15
              ll_code = lit_len
              ll_bits = 0
              ll_extra = 0
            elsif lit_len < CODE_SMALL_LIMIT
              v = ll_packed_ptr[lit_len]
              ll_code = (v & 0xFF).to_i32
              ll_bits = ((v >> 8) & 0xFF).to_i32
              ll_extra = lit_len &- (v >> 16).to_i32
            else
              ll_code = binary_code(LL_BASE, lit_len)
              ll_bits = ll_bits_tab[ll_code]
              ll_extra = lit_len &- ll_base_ptr[ll_code]
            end
            offset_value, r1, r2, r3 = resolve_offset_value(match_offset, lit_len, r1, r2, r3)
            of_code = 31 &- offset_value.leading_zeros_count
            of_bits = of_code
            of_extra = offset_value &- (1_i32.unsafe_shl(of_code))
            extras_bits = extras_bits &+ ll_bits &+ ml_bits &+ of_bits
            ll_freq_ptr[ll_code] = ll_freq_ptr[ll_code] &+ 1
            ml_freq_ptr[ml_code] = ml_freq_ptr[ml_code] &+ 1
            of_freq_ptr[of_code] = of_freq_ptr[of_code] &+ 1
            sp = fast_seq_ptr + count * 4
            sp[0] = ll_code | (of_code << 8) | (ml_code << 16)
            sp[1] = ll_extra | (ll_bits << 24)
            sp[2] = of_extra | (of_bits << 24)
            sp[3] = ml_extra | (ml_bits << 24)
            count &+= 1
            if dense_limit > 0
              match_end = pos &+ match_len
              if match_len <= dense_limit
                ii = pos &+ 1
                while ii < match_end && ii < fast_limit
                  kk = Zstd.load_u64_le(data_ptr + ii)
                  ww = Zstd.load_u64_le(data_ptr + ii + 4)
                  head_ptr[hash_key(kk ^ (ww &* 0xD6E8FEB86659FD93_u64), hash_shift)] = ii &+ 1
                  ii &+= 1
                end
              else
                i1 = pos &+ 1
                if i1 < fast_limit
                  k1 = Zstd.load_u64_le(data_ptr + i1)
                  w1 = Zstd.load_u64_le(data_ptr + i1 + 4)
                  head_ptr[hash_key(k1 ^ (w1 &* 0xD6E8FEB86659FD93_u64), hash_shift)] = i1 &+ 1
                end
                i2 = pos &+ (match_len >> 1)
                if i2 > pos && i2 < fast_limit
                  k2 = Zstd.load_u64_le(data_ptr + i2)
                  w2h = Zstd.load_u64_le(data_ptr + i2 + 4)
                  head_ptr[hash_key(k2 ^ (w2h &* 0xD6E8FEB86659FD93_u64), hash_shift)] = i2 &+ 1
                end
                i3 = match_end &- 1
                if i3 > pos && i3 < fast_limit
                  k3 = Zstd.load_u64_le(data_ptr + i3)
                  w3 = Zstd.load_u64_le(data_ptr + i3 + 4)
                  head_ptr[hash_key(k3 ^ (w3 &* 0xD6E8FEB86659FD93_u64), hash_shift)] = i3 &+ 1
                end
              end
            end
            pos &+= match_len
            anchor = pos
            next
          end
        end
        step = ((pos &- anchor) >> SEARCH_STRENGTH) &+ 1
        pos &+= step
        pos = fast_limit if pos > fast_limit || pos < 0
      end
      if anchor < block_end
        append_literals(data_ptr + anchor, block_end - anchor)
      end
      {count, extras_bits, {r1, r2, r3}}
    end

    private def write_fast_blocks(io : IO, data : Bytes, # ameba:disable Metrics/CyclomaticComplexity
                                  repeats : {Int32, Int32, Int32},
                                  tables : SequencesState,
                                  final_block : Bool = true) : Nil
      hash_log = data.size <= FAST_LARGE_HASH_THRESH ? 16 : 17
      hash_shift = 64 - hash_log
      head = @match_head
      if head.nil? || head.size != (1 << hash_log)
        head = Array(Int32).new(1 << hash_log, 0)
        @match_head = head
      else
        # Fast-path state is per frame: clear any entries left by a
        # previous frame so reused encoders match fresh output. Entries
        # populated below still persist across blocks within this call.
        head.fill(0)
      end
      head_ptr = head.to_unsafe
      ll_s = @ll_scratch
      of_s = @of_scratch
      ml_s = @ml_scratch
      ll_s.ensure(1, 36)
      of_s.ensure(1, 32)
      ml_s.ensure(1, 53)
      if @fast_seq_cap < FAST_MAX_SEQUENCES
        @fast_seq_ptr = Pointer(Int32).malloc(FAST_MAX_SEQUENCES * 4)
        @fast_seq_cap = FAST_MAX_SEQUENCES
      end
      fast_seq_ptr = @fast_seq_ptr
      ll_freq_ptr = ll_s.freq.to_unsafe
      of_freq_ptr = of_s.freq.to_unsafe
      ml_freq_ptr = ml_s.freq.to_unsafe
      data_ptr = data.to_unsafe
      max_offset_u64 = effective_max_offset_for
      max_offset = max_offset_u64 > Int32::MAX.to_u64 ? Int32::MAX : max_offset_u64.to_i32
      offset = 0
      total_input = data.size
      while offset < total_input
        chunk_size = Math.min(MAX_BLOCK_SIZE, total_input - offset)
        last = final_block && offset + chunk_size >= total_input
        chunk = data[offset, chunk_size]
        if all_same_byte?(chunk)
          write_block_header(io, last, BlockType::RLE, chunk_size)
          io.write_byte(chunk[0])
          offset += chunk_size
          next
        end
        @lit_size = 0
        ll_freq_ptr.clear(36)
        of_freq_ptr.clear(32)
        ml_freq_ptr.clear(53)
        block_pos = offset
        block_end = offset + chunk_size
        scan_dense = fast_dense_match_limit
        if data.size < FAST_PATH_MIN_SIZE
          count, extras_bits, new_repeats = scan_fast_small(data_ptr, block_pos, block_end,
            hash_shift, head_ptr, max_offset, repeats, ll_freq_ptr, of_freq_ptr, ml_freq_ptr,
            fast_seq_ptr, scan_dense)
        else
          count, extras_bits, new_repeats = scan_fast_large(data_ptr, block_pos, block_end,
            hash_shift, head_ptr, max_offset, repeats, ll_freq_ptr, of_freq_ptr, ml_freq_ptr,
            fast_seq_ptr, scan_dense)
        end
        if count == 0
          write_block_header(io, last, BlockType::RAW, chunk_size)
          io.write(chunk)
        else
          literals = Slice.new(@lit_buf.to_unsafe, @lit_size)
          block_tables = @standalone_blocks ? SequencesState.new : tables
          compressed, new_tables = build_from_codes_fused(literals, count, block_tables,
            chunk_size, extras_bits, fast_seq_ptr)
          if compressed && new_tables && compressed.size < chunk_size
            write_block_header(io, last, BlockType::COMPRESSED, compressed.size)
            io.write(compressed)
            unless @standalone_blocks
              tables = new_tables
              repeats = new_repeats
            end
          else
            write_block_header(io, last, BlockType::RAW, chunk_size)
            io.write(chunk)
          end
        end
        offset += chunk_size
      end
    end

    private def write_chunk(io : IO, chunk : Bytes, last : Bool,
                            repeats : {Int32, Int32, Int32},
                            tables : SequencesState, source : MatchSource, block_pos : Int32,
                            head_ptr : Pointer(Int32), prev_ptr : Pointer(Int32),
                            hash_shift : Int32, chain_mask : Int32,
                            key_mask : UInt64, match_start : Int32) : { {Int32, Int32, Int32}, SequencesState }
      if all_same_byte?(chunk)
        write_block_header(io, last, BlockType::RLE, chunk.size)
        io.write_byte(chunk[0])
        return {repeats, tables}
      end
      compressed, new_repeats, new_tables = encode_compressed_block(chunk, source, block_pos,
        repeats, tables, head_ptr, prev_ptr, hash_shift, chain_mask, key_mask, match_start)
      if compressed
        if compressed.size < chunk.size
          write_block_header(io, last, BlockType::COMPRESSED, compressed.size)
          io.write(compressed)
          return {new_repeats, new_tables}
        end
      end
      write_block_header(io, last, BlockType::RAW, chunk.size)
      io.write(chunk)
      {repeats, tables}
    end

    private def write_block_header(io : IO, last : Bool, block_type : UInt8, size : Int32) : Nil
      value = (last ? 1_u32 : 0_u32) |
              (block_type.to_u32 << 1) |
              (size.to_u32 << 3)
      Zstd.write_u24_le(io, value)
    end

    private def all_same_byte?(chunk : Bytes) : Bool
      size = chunk.size
      return true if size <= 1
      first = chunk[0]
      ptr = chunk.to_unsafe
      expected = first.to_u64 * 0x0101010101010101_u64
      i = 1
      while i + 8 <= size
        return false if Zstd.load_u64_le(ptr + i) != expected
        i += 8
      end
      while i < size
        return false if ptr[i] != first
        i += 1
      end
      true
    end

    protected def chain_depth : Int32
      if @level <= 1
        4
      elsif @level == 2
        8
      elsif @level <= 3
        16
      elsif @level <= 9
        32
      else
        64
      end
    end

    # Stop searching for a longer match once one this long is found:
    # deeper chain entries rarely pay for their probes at low levels.
    protected def match_accept_length : Int32
      if @level <= 1
        8
      elsif @level <= 8
        64
      else
        MAX_MATCH_LENGTH
      end
    end

    # Dictionary tail prepended as match-only history, bounded by
    # the effective frame window.
    # Capacity of the persistent chain ring (0 before the chain path is
    # used); exposed to specs to pin effective-window sizing.
    protected def chain_ring_capacity : Int32
      prev = @match_prev
      prev ? prev.size : 0
    end

    private def dictionary_history : Bytes
      dict = @dictionary
      return Bytes.empty unless dict
      return Bytes.empty if dict.empty?
      window = effective_max_offset_for
      tail = window >= dict.size.to_u64 ? dict.size : window.to_i32
      tail > 0 ? dict[dict.size - tail, tail] : Bytes.empty
    end

    # Size the `prev` ring to at least the frame's effective window,
    # rounded to a power of two. A candidate at exactly the ring
    # boundary shares its slot with the current position; `find_match`
    # checks that candidate and then stops before following the aliased
    # link (older positions are out of window anyway), so offset ==
    # window is safely searchable without sizing the ring strictly
    # larger than the window (which would double it at 8 MiB).
    private def chain_ring_size(max_offset : Int32) : Int32
      size = 1
      while size < max_offset
        size <<= 1
      end
      size
    end

    # Ensures the head/prev ring buffers are large enough; returns the
    # pointers plus the actual `prev` mask (a reused larger ring keeps
    # its mask). `head` is cleared per frame; `prev` is deliberately not
    # cleared: every traversed link was written for a candidate inserted
    # in this frame (head was reset, and traversal stops at the ring
    # boundary), so stale slots are unreachable.
    private def match_buffers(hash_log : Int32, chain_size : Int32) : {Pointer(Int32), Pointer(Int32), Int32}
      required = 1 << hash_log
      head = @match_head
      if head.nil? || head.size != required
        head = Array(Int32).new(required, 0)
        @match_head = head
      else
        head.fill(0)
      end
      prev = @match_prev
      if prev.nil? || prev.size < chain_size
        prev = Array(Int32).new(chain_size, 0)
        @match_prev = prev
      end
      {head.to_unsafe, prev.to_unsafe, prev.size - 1}
    end

    private def encode_compressed_block(chunk : Bytes, source : MatchSource, block_pos : Int32,
                                        repeats : {Int32, Int32, Int32},
                                        tables : SequencesState,
                                        head_ptr : Pointer(Int32), prev_ptr : Pointer(Int32),
                                        hash_shift : Int32, chain_mask : Int32,
                                        key_mask : UInt64, match_start : Int32) : {Bytes?, {Int32, Int32, Int32}, SequencesState}
      len = chunk.size
      @lit_size = 0
      @seq_count = 0
      flat = len >= 1024 && high_entropy?(chunk)
      depth = chain_depth
      accept = match_accept_length
      max_offset_u64 = effective_max_offset_for
      max_offset = max_offset_u64 > Int32::MAX.to_u64 ? Int32::MAX : max_offset_u64.to_i32
      fast_limit = block_pos + len - 8
      anchor = block_pos
      if flat
        _, anchor = scan_fast_flat(source, fast_limit, anchor, block_pos,
          head_ptr, hash_shift, max_offset, key_mask, match_start)
      else
        _, anchor = scan_fast_matches(source, fast_limit, anchor, block_pos,
          head_ptr, prev_ptr, hash_shift, chain_mask, depth, max_offset, accept,
          key_mask, match_start)
      end
      block_end = block_pos + len
      return {nil, repeats, tables} if @seq_count == 0
      if anchor < block_end
        append_literals(source.input_ptr(anchor), block_end - anchor)
      end
      build_compressed_block(Slice.new(@lit_buf.to_unsafe, @lit_size),
        Slice.new(@seq_ptr, @seq_count), repeats, tables, len, flat)
    end

    ENTROPY_GATE       =  7.9
    ENTROPY_TABLE_SIZE = 1024
    ENTROPY_TABLE      = StaticArray(Float64, 1025).new do |i|
      i == 0 ? 0.0 : i.to_f64 * Math.log2(i.to_f64)
    end

    private def high_entropy?(data : Bytes) : Bool
      counts = StaticArray(Int32, 256).new(0)
      ptr = data.to_unsafe
      i = 0
      size = data.size
      step = size >= FAST_TIER_MIN_SIZE && size <= MAX_BLOCK_SIZE ? 8 : 4
      stride4 = step * 4
      samples = 0
      while i + step * 3 < size
        counts[ptr[i]] += 1
        counts[ptr[i + step]] += 1
        counts[ptr[i + step * 2]] += 1
        counts[ptr[i + step * 3]] += 1
        samples += 4
        i += stride4
      end
      while i < size
        counts[ptr[i]] += 1
        samples += 1
        i += step
      end
      sum = 0.0
      256.times do |sym|
        f = counts[sym]
        if f > 0
          if f <= ENTROPY_TABLE_SIZE
            sum += ENTROPY_TABLE[f]
          else
            ff = f.to_f64
            sum += ff * Math.log2(ff)
          end
        end
      end
      n = samples.to_f64
      n >= 256 && Math.log2(n) * n - sum >= ENTROPY_GATE * n
    end

    INCOMPRESSIBLE_SAMPLES =  8192
    INCOMPRESSIBLE_STRIDE  = 16384
    # Bound open-addressing displacement so adversarial keys that all
    # hash to one slot cannot make the sample scan quadratic. Exceeding
    # the cap conservatively abandons the fast-raw classification and
    # falls back to the normal compression path.
    INCOMPRESSIBLE_MAX_PROBES = 32

    protected def incompressibility_samples : Int32
      INCOMPRESSIBLE_SAMPLES
    end

    protected def incompressibility_step(size : Int32) : Int32
      size // incompressibility_samples
    end

    # Mirrors the special-path classification so the caller can pick the
    # output buffer capacity before writing (raw output is near input size).
    private def incompressible_output?(data : Bytes) : Bool
      return false if data.size < FAST_PATH_MIN_SIZE
      dict = @dictionary
      return false if dict && !dict.empty?
      incompressible_large?(data)
    end

    # Cheap whole-input incompressibility check for large inputs: a
    # fixed-size sample must have near-maximal byte entropy and share no
    # repeated 8-byte sequence among the samples (which catches
    # repeated-but-high-entropy blocks that byte entropy alone misses).
    protected def incompressible_large?(data : Bytes) : Bool # ameba:disable Metrics/CyclomaticComplexity
      size = data.size
      return false if size < INCOMPRESSIBLE_MIN
      step = incompressibility_step(size)
      return false if step <= 0
      ptr = data.to_unsafe
      counts = StaticArray(Int32, 256).new(0)
      i = 0
      samples = 0
      while i + 8 <= size
        counts[ptr[i]] += 1
        samples += 1
        i += step
      end
      return false if samples < 256
      sum = 0.0
      256.times do |sym|
        f = counts[sym]
        if f > 0
          if f <= ENTROPY_TABLE_SIZE
            sum += ENTROPY_TABLE[f]
          else
            ff = f.to_f64
            sum += ff * Math.log2(ff)
          end
        end
      end
      n = samples.to_f64
      return false if Math.log2(n) * n - sum < ENTROPY_GATE * n
      seen = Array(UInt64).new(INCOMPRESSIBLE_STRIDE, 0_u64)
      table_mask = INCOMPRESSIBLE_STRIDE - 1
      seen_ptr = seen.to_unsafe
      i = 0
      while i + 8 <= size
        key = Zstd.load_u64_le(ptr + i)
        key |= 1_u64 if key == 0_u64
        slot = ((key &* 0x9E37_79B1_85EB_CA87_u64) >> 50).to_i32 & table_mask
        probes = 0
        loop do
          existing = seen_ptr[slot]
          if existing == 0_u64
            seen_ptr[slot] = key
            break
          end
          return false if existing == key
          probes += 1
          return false if probes >= INCOMPRESSIBLE_MAX_PROBES
          slot = (slot + 1) & table_mask
        end
        i += step
      end
      true
    end

    private def scan_fast_flat(source : MatchSource,
                               fast_limit : Int32, anchor : Int32, pos : Int32,
                               head_ptr : Pointer(Int32),
                               hash_shift : Int32, max_offset : Int32,
                               key_mask : UInt64, match_start : Int32) : {Int32, Int32}
      head_limit = pos + FLAT_PROBE_BYTES
      head_limit = fast_limit if head_limit > fast_limit
      tail_start = fast_limit - FLAT_PROBE_BYTES
      tail_start = head_limit if tail_start < head_limit
      size8 = fast_limit &+ 8
      found = 0
      probing_tail = false
      while pos < fast_limit
        if found == 0 && !probing_tail && pos >= head_limit
          probing_tail = true
          pos = tail_start if tail_start > pos
          next
        end
        key = source.load_u64(pos) & key_mask
        h = hash_key(key, hash_shift)
        head_value = head_ptr[h]
        head_ptr[h] = pos &+ 1
        if head_value > 0
          match_len = flat_match_len(source, pos, key, head_value &- 1,
            max_offset, size8, key_mask, match_start)
          if match_len >= 5
            lit_len = pos &- anchor
            append_literals(source.input_ptr(anchor), lit_len) if lit_len > 0
            push_seq(lit_len, pos &- (head_value &- 1), match_len)
            pos &+= match_len
            anchor = pos
            found &+= 1
            next
          end
        end
        pos &+= 1
      end
      {pos, anchor}
    end

    private def flat_match_len(source : MatchSource, pos : Int32, key : UInt64,
                               candidate : Int32, max_offset : Int32,
                               size : Int32, key_mask : UInt64, match_start : Int32) : Int32
      return 0 if candidate >= pos || pos &- candidate > max_offset
      return 0 unless (source.load_u64(candidate) & key_mask) == key
      remaining = size &- pos
      max_len = remaining < MAX_MATCH_LENGTH ? remaining : MAX_MATCH_LENGTH
      extend_match(source, candidate, pos, match_start, max_len)
    end

    SEARCH_STRENGTH    =                         6
    SHORT_KEY_MASK     = 0x0000_00FF_FFFF_FFFF_u64
    LONG_KEY_MASK      = 0x00FF_FFFF_FFFF_FFFF_u64
    FULL_KEY_MASK      = 0xFFFF_FFFF_FFFF_FFFF_u64
    LONG_KEY_THRESHOLD =                    65_536
    FLAT_PROBE_BYTES   =                      8192

    private def scan_fast_matches(source : MatchSource,
                                  fast_limit : Int32, anchor : Int32, pos : Int32,
                                  head_ptr : Pointer(Int32), prev_ptr : Pointer(Int32),
                                  hash_shift : Int32, chain_mask : Int32,
                                  depth : Int32, max_offset : Int32, accept : Int32,
                                  key_mask : UInt64, match_start : Int32) : {Int32, Int32}
      rep = 0
      size8 = fast_limit &+ 8
      while pos < fast_limit
        key = source.load_u64(pos) & key_mask
        if rep > 0 && rep <= pos
          cand = pos &- rep
          if (source.load_u64(cand) & key_mask) == key
            remaining = size8 &- pos
            max_len = remaining < MAX_MATCH_LENGTH ? remaining : MAX_MATCH_LENGTH
            rep_len = extend_match(source, cand, pos, match_start, max_len)
            if rep_len >= 5
              lit_len = pos &- anchor
              append_literals(source.input_ptr(anchor), lit_len) if lit_len > 0
              push_seq(lit_len, rep, rep_len)
              pos &+= rep_len
              anchor = pos
              next
            end
          end
        end
        h = hash_key(key, hash_shift)
        head_value = head_ptr[h]
        candidate = head_value > 0 ? head_value &- 1 : -1
        prev_ptr[pos & chain_mask] = candidate &+ 1
        head_ptr[h] = pos &+ 1
        if candidate >= 0
          match_pos, match_len = find_match(source, pos, key, candidate, prev_ptr, chain_mask,
            depth, max_offset, accept, size8, key_mask, match_start)
          if match_pos >= 0
            pos, rep = store_found_match(source, fast_limit &+ 1, anchor, pos, match_pos,
              match_len, head_ptr, prev_ptr, hash_shift, chain_mask, key_mask)
            anchor = pos
            next
          end
        end
        skip_end = skip_limit(pos, anchor, fast_limit)
        insert_range(source, pos &+ 1, skip_end, head_ptr, prev_ptr, hash_shift, chain_mask, key_mask)
        pos = skip_end
      end
      {pos, anchor}
    end

    # Next position to resume at after a failed probe: one step past
    # `pos`, grown by the search-strength skip policy, clamped to the
    # block. `skip_end < pos` only when the add wrapped (input within a
    # step of Int32::MAX); clamp instead of running off the block.
    @[AlwaysInline]
    private def skip_limit(pos : Int32, anchor : Int32, fast_limit : Int32) : Int32
      step = ((pos &- anchor) >> SEARCH_STRENGTH) &+ 1
      skip_end = pos &+ step
      skip_end > fast_limit || skip_end < pos ? fast_limit : skip_end
    end

    private def store_found_match(source : MatchSource, safe_end : Int32,
                                  anchor : Int32, pos : Int32,
                                  match_pos : Int32, match_len : Int32,
                                  head_ptr : Pointer(Int32), prev_ptr : Pointer(Int32),
                                  hash_shift : Int32, chain_mask : Int32,
                                  key_mask : UInt64) : {Int32, Int32}
      # Backward extension, word-at-a-time while a full 8-byte window
      # fits above the anchor and match start, then a byte tail. Word
      # equality is byte equality and the leading-zero count locates
      # the first mismatching byte from the top, so the extension is
      # identical to the byte-at-a-time loop.
      limit = pos &- anchor
      limit = match_pos if match_pos < limit
      while limit >= 8
        w1 = source.load_u64(pos &- 8)
        w2 = source.load_u64(match_pos &- 8)
        if w1 == w2
          pos &-= 8
          match_pos &-= 8
          match_len &+= 8
          limit &-= 8
        else
          k = (w1 ^ w2).leading_zeros_count >> 3
          pos &-= k
          match_pos &-= k
          match_len &+= k
          limit = 0
        end
      end
      while limit > 0 && source.byte_at(match_pos &- 1) == source.byte_at(pos &- 1)
        match_pos &-= 1
        pos &-= 1
        match_len &+= 1
        limit &-= 1
      end
      lit_len = pos &- anchor
      append_literals(source.input_ptr(anchor), lit_len) if lit_len > 0
      offset = pos &- match_pos
      push_seq(lit_len, offset, match_len)
      insert_end = pos &+ match_len
      insert_range(source, pos &+ 1, insert_end < safe_end ? insert_end : safe_end,
        head_ptr, prev_ptr, hash_shift, chain_mask, key_mask)
      {insert_end, offset}
    end

    private def insert_range(source : MatchSource, first : Int32, limit : Int32,
                             head_ptr : Pointer(Int32), prev_ptr : Pointer(Int32),
                             hash_shift : Int32, chain_mask : Int32,
                             key_mask : UInt64) : Nil
      i = first
      while i < limit
        key = source.load_u64(i) & key_mask
        hash = hash_key(key, hash_shift)
        head_value = head_ptr[hash]
        prev_ptr[i & chain_mask] = head_value
        head_ptr[hash] = i &+ 1
        i &+= 1
      end
    end

    # Chooses the offset value to emit for a match at *offset* with
    # *ll_len* literals, given the decoder's current repeat offsets,
    # and returns the canonical updated repeat state. Mirrors
    # `Decoder#resolve_offset` exactly. Standalone (parallel-block)
    # mode always emits raw offsets so blocks decode independently.
    @[AlwaysInline]
    private def resolve_offset_value(offset : Int32, ll_len : Int32,
                                     r1 : Int32, r2 : Int32, r3 : Int32) : {Int32, Int32, Int32, Int32}
      if @standalone_blocks
        {offset &+ 3, r1, r2, r3}
      elsif ll_len == 0
        if offset == r2
          {1, r2, r1, r3}
        elsif offset == r3
          {2, r3, r1, r2}
        elsif r1 > 1 && offset == r1 - 1
          {3, r1 - 1, r1, r2}
        else
          {offset &+ 3, offset, r1, r2}
        end
      else
        if offset == r1
          {1, r1, r2, r3}
        elsif offset == r2
          {2, r2, r1, r3}
        elsif offset == r3
          {3, r3, r1, r2}
        else
          {offset &+ 3, offset, r1, r2}
        end
      end
    end

    @[AlwaysInline]
    private def push_seq(lit_len : Int32, offset : Int32, match_len : Int32) : Nil
      if match_len < 3
        raise Error.new("internal error: zstd match length #{match_len} < 3")
      end
      count = @seq_count
      if count == @seq_cap
        new_cap = @seq_cap == 0 ? INITIAL_SEQ_CAPACITY : @seq_cap &* 2
        bigger = Pointer(Sequence).malloc(new_cap)
        bigger.copy_from(@seq_ptr, count) if count > 0
        @seq_ptr = bigger
        @seq_cap = new_cap
      end
      (@seq_ptr + count).value = Sequence.new(lit_len, offset, match_len)
      @seq_count = count &+ 1
    end

    @[AlwaysInline]
    private def append_literals(src : Pointer(UInt8), n : Int32) : Nil
      return if n <= 0
      size = @lit_size
      needed = size &+ n
      if needed > @lit_buf.size
        new_size = @lit_buf.size &* 2
        new_size = 4096 if new_size < 4096
        new_size = needed if new_size < needed
        bigger = Bytes.new(new_size)
        bigger.to_unsafe.copy_from(@lit_buf.to_unsafe, size) if size > 0
        @lit_buf = bigger
      end
      dst = @lit_buf.to_unsafe + size
      if n >= 64
        dst.copy_from(src, n)
      else
        i = 0
        while i &+ 8 <= n
          (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
          i &+= 8
        end
        if i &+ 4 <= n
          (dst + i).as(UInt32*)[0] = (src + i).as(UInt32*)[0]
          i &+= 4
        end
        if i &+ 2 <= n
          (dst + i).as(UInt16*)[0] = (src + i).as(UInt16*)[0]
          i &+= 2
        end
        dst[i] = src[i] if i < n
      end
      @lit_size = needed
    end

    @[AlwaysInline]
    private def insert_position(source : MatchSource, pos : Int32,
                                head : Pointer(Int32), prev : Pointer(Int32),
                                hash_shift : Int32, chain_mask : Int32,
                                key_mask : UInt64) : Nil
      return if pos > source.size &- 8
      key = source.load_u64(pos) & key_mask
      h = hash_key(key, hash_shift)
      prev[pos & chain_mask] = head[h]
      head[h] = pos &+ 1
    end

    private def effective_max_offset_for : UInt64
      # `chunk` is one block of a frame whose total size is tracked
      # via `@frame_total_input` (set in `compress` before writing
      # blocks). Falls back to the declared window when unset.
      total = @frame_total_input
      if total.nil?
        MAX_OFFSET.to_u64
      elsif total <= SINGLE_SEGMENT_LIMIT
        total
      else
        MAX_OFFSET.to_u64
      end
    end

    @[AlwaysInline]
    private def find_match(source : MatchSource, pos : Int32, pos_key : UInt64,
                           candidate : Int32, prev : Pointer(Int32), chain_mask : Int32,
                           depth : Int32, max_offset : Int32, accept : Int32,
                           size : Int32, key_mask : UInt64, match_start : Int32) : {Int32, Int32}
      best_pos = -1
      best_len = 4
      remaining = size &- pos
      max_len = remaining < MAX_MATCH_LENGTH ? remaining : MAX_MATCH_LENGTH
      accept_limit = max_len < accept ? max_len : accept
      steps = 0
      pos_best_byte = 0_u8
      # `prev` is a power-of-two ring at least as large as the window,
      # so a slot for a candidate within range is never overwritten by
      # a newer position. At offset == ring_size (possible when the
      # window is an exact power of two) the current position's slot
      # aliases the candidate's, so this position was inserted over the
      # candidate's link: check the candidate, then stop instead of
      # following the aliased/self link (no older position can be in
      # range anyway). Offset == max_offset is allowed and checked by
      # the same predicate as `candidate_viable?`.
      offset_limit = max_offset
      ring_size = chain_mask + 1
      while candidate >= 0 && candidate < pos && steps < depth
        offset = pos &- candidate
        break unless offset_within_window?(offset, offset_limit)
        if candidate_viable?(source, candidate, pos, pos_key, max_offset, best_len, pos_best_byte, key_mask)
          len = extend_match(source, candidate, pos, match_start, max_len)
          if len > best_len
            best_len = len
            best_pos = candidate
            break if best_len >= accept_limit
            pos_best_byte = source.byte_at(pos + best_len)
          end
        end
        break if offset >= ring_size
        link = prev[candidate & chain_mask]
        candidate = link > 0 ? link &- 1 : -1
        steps &+= 1
      end
      {best_pos, best_len}
    end

    @[AlwaysInline]
    protected def offset_within_window?(offset : Int32, max_offset : Int32) : Bool
      offset <= max_offset
    end

    @[AlwaysInline]
    private def candidate_viable?(source : MatchSource, candidate : Int32, pos : Int32,
                                  pos_key : UInt64, max_offset : Int32,
                                  best_len : Int32, pos_best_byte : UInt8,
                                  key_mask : UInt64) : Bool
      return false unless offset_within_window?(pos &- candidate, max_offset)
      (source.load_u64(candidate) & key_mask) == pos_key &&
        (best_len < 5 || source.byte_at(candidate + best_len) == pos_best_byte)
    end

    @[AlwaysInline]
    private def extend_match(data : Pointer(UInt8), candidate : Int32, pos : Int32,
                             start : Int32, max_len : Int32) : Int32
      len = start
      while len + 8 <= max_len
        diff = Zstd.load_u64_le(data + candidate + len) ^ Zstd.load_u64_le(data + pos + len)
        return len + (diff.trailing_zeros_count >> 3) if diff != 0
        len += 8
      end
      while len < max_len && data[candidate + len] == data[pos + len]
        len += 1
      end
      len
    end

    @[AlwaysInline]
    private def extend_match(source : MatchSource, candidate : Int32, pos : Int32,
                             start : Int32, max_len : Int32) : Int32
      len = start
      while len + 8 <= max_len
        diff = source.load_u64(candidate + len) ^ source.load_u64(pos + len)
        return len + (diff.trailing_zeros_count >> 3) if diff != 0
        len += 8
      end
      while len < max_len && source.byte_at(candidate + len) == source.byte_at(pos + len)
        len += 1
      end
      len
    end

    @[AlwaysInline]
    private def hash_key(key : UInt64, hash_shift : Int32) : Int32
      ((key &* 0x9E3779B185EBCA87_u64) >> hash_shift).to_i32
    end

    private def binary_code(base : Array(Int32), length : Int32) : Int32
      lo = 0
      hi = base.size - 1
      while lo < hi
        mid = (lo + hi + 1) >> 1
        if length >= base[mid]
          lo = mid
        else
          hi = mid - 1
        end
      end
      lo
    end

    private def build_compressed_block(literals : Bytes, sequences : Slice(Sequence),
                                       repeats : {Int32, Int32, Int32},
                                       tables : SequencesState,
                                       chunk_size : Int32,
                                       raw_literals_only : Bool = false) : {Bytes?, {Int32, Int32, Int32}, SequencesState}
      n = sequences.size
      return {nil, repeats, tables} if n == 0
      ll_s = @ll_scratch
      of_s = @of_scratch
      ml_s = @ml_scratch
      ll_s.ensure(n, 36)
      of_s.ensure(n, 32)
      ml_s.ensure(n, 53)
      extras_bits, new_repeats = compute_sequence_codes(sequences, n, repeats, ll_s, of_s, ml_s)
      block_tables = @standalone_blocks ? SequencesState.new : tables
      compressed, new_tables = build_from_codes(literals, n, block_tables, chunk_size, extras_bits, raw_literals_only)
      return {nil, repeats, tables} unless compressed
      return {nil, repeats, tables} unless new_tables
      if @standalone_blocks
        {compressed, repeats, SequencesState.new}
      else
        {compressed, new_repeats, new_tables}
      end
    end

    private def build_from_codes(literals : Bytes, n : Int32,
                                 tables : SequencesState, chunk_size : Int32,
                                 extras_bits : Int32,
                                 raw_literals_only : Bool = false) : {Bytes?, SequencesState?}
      ll_s = @ll_scratch
      of_s = @of_scratch
      ml_s = @ml_scratch
      io = @block_io
      io.clear
      write_best_literals_section(io, literals, raw_literals_only)
      # Lower bound on the sequences section: the extra bits written
      # verbatim plus a conservative floor for the FSE state/update
      # bits and headers. When even that floor cannot beat the raw
      # block, skip entropy coding entirely (the caller emits raw).
      floor = io.bytesize + ((extras_bits + 7) >> 3) + (n * 3) // 2 + 32
      return {nil, nil} if floor >= chunk_size
      ll_codes = Slice.new(ll_s.codes.to_unsafe, n)
      of_codes = Slice.new(of_s.codes.to_unsafe, n)
      ml_codes = Slice.new(ml_s.codes.to_unsafe, n)
      ll_result = cached_exact_plan(@ll_plan_cache, ll_codes, 35, 9,
        FSE::DecodeTable.predefined_literals_length, tables.ll_table, ll_s.updates, ll_s.freq)
      ll_plan = ll_result[0]
      @ll_plan_cache = ll_result[1]
      of_result = cached_exact_plan(@of_plan_cache, of_codes, 31, 8,
        FSE::DecodeTable.predefined_offset, tables.of_table, of_s.updates, of_s.freq)
      of_plan = of_result[0]
      @of_plan_cache = of_result[1]
      ml_result = cached_exact_plan(@ml_plan_cache, ml_codes, 52, 9,
        FSE::DecodeTable.predefined_match_length, tables.ml_table, ml_s.updates, ml_s.freq)
      ml_plan = ml_result[0]
      @ml_plan_cache = ml_result[1]
      ll_state = ll_plan.initial_state
      of_state = of_plan.initial_state
      ml_state = ml_plan.initial_state
      writer = @writer
      writer.reset
      writer.reserve(n * 20 + 64)
      write_sequence_stream(writer, n, ll_s, of_s, ml_s, ll_plan, of_plan, ml_plan)
      ml_log = ml_plan.table.accuracy_log
      of_log = of_plan.table.accuracy_log
      ll_log = ll_plan.table.accuracy_log
      writer.write_bits_fast(ml_state.to_u64, ml_log)
      writer.write_bits_fast(of_state.to_u64, of_log)
      writer.write_bits_fast(ll_state.to_u64, ll_log)
      bitstream = writer.finish_slice
      write_sequences_header(io, n)
      write_sequence_tables(io, ll_plan, of_plan, ml_plan)
      io.write(bitstream)
      {io.to_slice, tables.with_tables(ll_plan.table, of_plan.table, ml_plan.table)}
    end

    private def compute_sequence_codes(sequences : Slice(Sequence), n : Int32,
                                       repeats : {Int32, Int32, Int32},
                                       ll_s : SeqScratch, of_s : SeqScratch,
                                       ml_s : SeqScratch) : {Int32, {Int32, Int32, Int32}}
      ll_freq_ptr = ll_s.freq.to_unsafe
      of_freq_ptr = of_s.freq.to_unsafe
      ml_freq_ptr = ml_s.freq.to_unsafe
      ll_freq_ptr.clear(36)
      of_freq_ptr.clear(32)
      ml_freq_ptr.clear(53)
      ll_codes_ptr = ll_s.codes.to_unsafe
      of_codes_ptr = of_s.codes.to_unsafe
      ml_codes_ptr = ml_s.codes.to_unsafe
      ll_xtra_ptr = ll_s.xtra.to_unsafe
      of_xtra_ptr = of_s.xtra.to_unsafe
      ml_xtra_ptr = ml_s.xtra.to_unsafe
      ll_packed_ptr = LL_PACKED.to_unsafe
      ml_packed_ptr = ML_PACKED.to_unsafe
      ll_base_ptr = LL_BASE.to_unsafe
      ll_bits_tab = LL_BITS.to_unsafe
      ml_base_ptr = ML_BASE.to_unsafe
      ml_bits_tab = ML_BITS.to_unsafe
      r1, r2, r3 = repeats
      sequences_ptr = sequences.to_unsafe
      extras_bits = 0
      i = 0
      while i < n
        seq = sequences_ptr[i]
        ll_len = seq.literals_length
        ml_len = seq.match_length
        if ll_len < CODE_SMALL_LIMIT
          v = ll_packed_ptr[ll_len]
          ll_code = (v & 0xFF).to_i32
          ll_bits = ((v >> 8) & 0xFF).to_i32
          ll_extra = ll_len &- (v >> 16).to_i32
        else
          ll_code = binary_code(LL_BASE, ll_len)
          ll_bits = ll_bits_tab[ll_code]
          ll_extra = ll_len &- ll_base_ptr[ll_code]
        end
        if ml_len < CODE_SMALL_LIMIT
          v = ml_packed_ptr[ml_len]
          ml_code = (v & 0xFF).to_i32
          ml_bits = ((v >> 8) & 0xFF).to_i32
          ml_extra = ml_len &- (v >> 16).to_i32
        else
          ml_code = binary_code(ML_BASE, ml_len)
          ml_bits = ml_bits_tab[ml_code]
          ml_extra = ml_len &- ml_base_ptr[ml_code]
        end
        # Repeat-offset resolution and canonical update, shared with
        # the fast scanners (standalone blocks use raw offsets).
        offset_value, r1, r2, r3 = resolve_offset_value(seq.offset, ll_len, r1, r2, r3)
        # offset_value is >= 1 here, so the code is its bit index and
        # the extra bits are everything below the top set bit.
        of_code = 31 &- offset_value.leading_zeros_count
        of_bits = of_code
        of_extra = offset_value &- (1_i32.unsafe_shl(of_code))
        extras_bits = extras_bits &+ ll_bits &+ ml_bits &+ of_bits
        ll_codes_ptr[i] = ll_code
        ll_freq_ptr[ll_code] = ll_freq_ptr[ll_code] &+ 1
        ll_xtra_ptr[i] = ll_extra | (ll_bits << 24)
        ml_codes_ptr[i] = ml_code
        ml_freq_ptr[ml_code] = ml_freq_ptr[ml_code] &+ 1
        ml_xtra_ptr[i] = ml_extra | (ml_bits << 24)
        of_codes_ptr[i] = of_code
        of_freq_ptr[of_code] = of_freq_ptr[of_code] &+ 1
        of_xtra_ptr[i] = of_extra | (of_bits << 24)
        i &+= 1
      end
      {extras_bits, {r1, r2, r3}}
    end

    private def write_sequence_stream(writer : BitWriter, n : Int32,
                                      ll_s : SeqScratch, of_s : SeqScratch,
                                      ml_s : SeqScratch,
                                      ll_plan : FSE::EncodePlan,
                                      of_plan : FSE::EncodePlan,
                                      ml_plan : FSE::EncodePlan) : Nil
      ll_xtra_ptr = ll_s.xtra.to_unsafe
      of_xtra_ptr = of_s.xtra.to_unsafe
      ml_xtra_ptr = ml_s.xtra.to_unsafe
      ll_updates_ptr = ll_plan.packed_updates.to_unsafe
      of_updates_ptr = of_plan.packed_updates.to_unsafe
      ml_updates_ptr = ml_plan.packed_updates.to_unsafe
      i = n - 1
      while i >= 0
        ll_packed = ll_xtra_ptr[i]
        ml_packed = ml_xtra_ptr[i]
        of_packed_bits = of_xtra_ptr[i]
        ll_bits = ll_packed >> 24
        ml_bits = ml_packed >> 24
        of_bits = of_packed_bits >> 24
        writer.write_bits_unchecked((ll_packed & 0xFFFFFF).to_u64, ll_bits) if ll_bits > 0
        writer.write_bits_unchecked((ml_packed & 0xFFFFFF).to_u64, ml_bits) if ml_bits > 0
        writer.write_bits_unchecked((of_packed_bits & 0xFFFFFF).to_u64, of_bits) if of_bits > 0
        if i > 0
          u = i - 1
          of_packed = of_updates_ptr[u]
          ml_packed = ml_updates_ptr[u]
          ll_packed = ll_updates_ptr[u]
          of_nb = ((of_packed >> 16) & 0xF).to_i32
          ml_nb = ((ml_packed >> 16) & 0xF).to_i32
          ll_nb = ((ll_packed >> 16) & 0xF).to_i32
          writer.write_bits_unchecked((of_packed & 0xFFFF).to_u64, of_nb) if of_nb > 0
          writer.write_bits_unchecked((ml_packed & 0xFFFF).to_u64, ml_nb) if ml_nb > 0
          writer.write_bits_unchecked((ll_packed & 0xFFFF).to_u64, ll_nb) if ll_nb > 0
        end
        i -= 1
      end
    end

    @[AlwaysInline]
    private def store_fused_word(ptr : Pointer(UInt8), pos : Int32, bit_buf : UInt64) : Nil
      if BitReader::LITTLE_ENDIAN
        (ptr + pos).as(UInt32*)[0] = (bit_buf & 0xFFFF_FFFF_u64).to_u32
      else
        tmp = bit_buf
        j = 0
        while j < 4
          ptr[pos + j] = (tmp & 0xFF_u64).to_u8
          tmp >>= 8
          j += 1
        end
      end
      nil
    end

    private def write_sequence_stream_fused(writer : BitWriter, n : Int32, # ameba:disable Metrics/CyclomaticComplexity
                                            seq_ptr : Pointer(Int32),
                                            ll_fast : FastFse, of_fast : FastFse,
                                            ml_fast : FastFse,
                                            ll_rle : Bool, of_rle : Bool, ml_rle : Bool) : Nil
      ptr = writer.unsafe_buffer_ptr
      pos, bit_buf, bit_count = writer.take_state
      last = seq_ptr + (n - 1) * 4
      last_codes = last[0]
      s_ll = ll_rle ? 0 : ll_fast.initial(last_codes & 0xFF)
      s_of = of_rle ? 0 : of_fast.initial((last_codes >> 8) & 0xFF)
      s_ml = ml_rle ? 0 : ml_fast.initial((last_codes >> 16) & 0xFF)
      cur = seq_ptr + (n - 1) * 4
      loop do
        ll_packed = cur[1]
        of_packed_bits = cur[2]
        ml_packed = cur[3]
        ll_bits = ll_packed >> 24
        ml_bits = ml_packed >> 24
        of_bits = of_packed_bits >> 24
        if ll_bits > 0
          bit_buf |= (ll_packed & 0xFFFFFF).to_u64 << bit_count
          bit_count += ll_bits
        end
        if ml_bits > 0
          bit_buf |= (ml_packed & 0xFFFFFF).to_u64 << bit_count
          bit_count += ml_bits
        end
        if bit_count >= 32
          store_fused_word(ptr, pos, bit_buf)
          pos += 4
          bit_buf >>= 32
          bit_count -= 32
        end
        if of_bits > 0
          bit_buf |= (of_packed_bits & 0xFFFFFF).to_u64 << bit_count
          bit_count += of_bits
          if bit_count >= 32
            store_fused_word(ptr, pos, bit_buf)
            pos += 4
            bit_buf >>= 32
            bit_count -= 32
          end
        end
        break if cur == seq_ptr
        prev = cur - 4
        cur_codes = prev[0]
        if !of_rle
          p = of_fast.step((cur_codes >> 8) & 0xFF, s_of)
          nb = ((p >> 10) & 0xF).to_i32
          if nb > 0
            bit_buf |= (p & 0x3FF).to_u64 << bit_count
            bit_count += nb
          end
          s_of = (p >> 16).to_i32
        end
        if !ml_rle
          p = ml_fast.step((cur_codes >> 16) & 0xFF, s_ml)
          nb = ((p >> 10) & 0xF).to_i32
          if nb > 0
            bit_buf |= (p & 0x3FF).to_u64 << bit_count
            bit_count += nb
          end
          s_ml = (p >> 16).to_i32
        end
        if !ll_rle
          p = ll_fast.step(cur_codes & 0xFF, s_ll)
          nb = ((p >> 10) & 0xF).to_i32
          if nb > 0
            bit_buf |= (p & 0x3FF).to_u64 << bit_count
            bit_count += nb
          end
          s_ll = (p >> 16).to_i32
        end
        if bit_count >= 32
          store_fused_word(ptr, pos, bit_buf)
          pos += 4
          bit_buf >>= 32
          bit_count -= 32
        end
        cur = prev
      end
      writer.restore_state(pos, bit_buf, bit_count)
      writer.write_bits_fast(s_ml.to_u64, ml_fast.accuracy_log)
      writer.write_bits_fast(s_of.to_u64, of_fast.accuracy_log)
      writer.write_bits_fast(s_ll.to_u64, ll_fast.accuracy_log)
    end

    private def build_from_codes_fused(literals : Bytes, n : Int32,
                                       tables : SequencesState, chunk_size : Int32,
                                       extras_bits : Int32,
                                       seq_ptr : Pointer(Int32)) : {Bytes?, SequencesState?}
      ll_s = @ll_scratch
      of_s = @of_scratch
      ml_s = @ml_scratch
      io = @block_io
      io.clear
      # Run the full raw/RLE/Huffman comparison for every literal count:
      # small skewed blocks previously forced raw literals (RLE alone
      # shrinks an all-same run to ~4 bytes).
      write_best_literals_section(io, literals)
      floor = io.bytesize + ((extras_bits + 7) >> 3) + (n * 3) // 2 + 32
      return {nil, nil} if floor >= chunk_size
      ll_result = cached_frequency_plan(@ll_plan_cache, n, 35, 9,
        tables.ll_table, ll_s.freq, FSE::DecodeTable.predefined_literals_length)
      ll_plan = ll_result[0]
      @ll_plan_cache = ll_result[1]
      of_result = cached_frequency_plan(@of_plan_cache, n, 31, 8,
        tables.of_table, of_s.freq, FSE::DecodeTable.predefined_offset)
      of_plan = of_result[0]
      @of_plan_cache = of_result[1]
      ml_result = cached_frequency_plan(@ml_plan_cache, n, 52, 9,
        tables.ml_table, ml_s.freq, FSE::DecodeTable.predefined_match_length)
      ml_plan = ml_result[0]
      @ml_plan_cache = ml_result[1]
      if ll_plan && of_plan && ml_plan
        ll_codec = FSE::EncodeCodec.for(ll_plan.table)
        of_codec = FSE::EncodeCodec.for(of_plan.table)
        ml_codec = FSE::EncodeCodec.for(ml_plan.table)
        if ll_codec.direct? && of_codec.direct? && ml_codec.direct?
          ll_fast = FastFse.new(ll_plan.table)
          of_fast = FastFse.new(of_plan.table)
          ml_fast = FastFse.new(ml_plan.table)
          writer = @writer
          writer.reset
          writer.reserve(n * 20 + 64)
          write_sequence_stream_fused(writer, n, seq_ptr, ll_fast, of_fast, ml_fast,
            ll_plan.mode == FSE::MODE_RLE, of_plan.mode == FSE::MODE_RLE, ml_plan.mode == FSE::MODE_RLE)
          bitstream = writer.finish_slice
          write_sequences_header(io, n)
          write_sequence_tables(io, ll_plan, of_plan, ml_plan)
          io.write(bitstream)
          return {io.to_slice, tables.with_tables(ll_plan.table, of_plan.table, ml_plan.table)}
        end
      end
      ll_s.ensure(n, 36)
      of_s.ensure(n, 32)
      ml_s.ensure(n, 53)
      fi = 0
      while fi < n
        sq = seq_ptr + fi * 4
        sq_codes = sq[0]
        ll_s.codes[fi] = sq_codes & 0xFF
        of_s.codes[fi] = (sq_codes >> 8) & 0xFF
        ml_s.codes[fi] = (sq_codes >> 16) & 0xFF
        ll_s.xtra[fi] = sq[1]
        of_s.xtra[fi] = sq[2]
        ml_s.xtra[fi] = sq[3]
        fi += 1
      end
      ll_old = FSE.plan_encoding(Slice.new(ll_s.codes.to_unsafe, n), 35, 9,
        FSE::DecodeTable.predefined_literals_length, tables.ll_table, ll_s.updates, ll_s.freq)
      of_old = FSE.plan_encoding(Slice.new(of_s.codes.to_unsafe, n), 31, 8,
        FSE::DecodeTable.predefined_offset, tables.of_table, of_s.updates, of_s.freq)
      ml_old = FSE.plan_encoding(Slice.new(ml_s.codes.to_unsafe, n), 52, 9,
        FSE::DecodeTable.predefined_match_length, tables.ml_table, ml_s.updates, ml_s.freq)
      writer = @writer
      writer.reset
      writer.reserve(n * 20 + 64)
      write_sequence_stream(writer, n, ll_s, of_s, ml_s, ll_old, of_old, ml_old)
      writer.write_bits_fast(ml_old.initial_state.to_u64, ml_old.table.accuracy_log)
      writer.write_bits_fast(of_old.initial_state.to_u64, of_old.table.accuracy_log)
      writer.write_bits_fast(ll_old.initial_state.to_u64, ll_old.table.accuracy_log)
      bitstream = writer.finish_slice
      write_sequences_header(io, n)
      write_sequence_tables(io, ll_old, of_old, ml_old)
      io.write(bitstream)
      {io.to_slice, tables.with_tables(ll_old.table, of_old.table, ml_old.table)}
    end

    # Sequences section header byte: LL mode bits [7:6], offset
    # mode [5:4], match-length mode [3:2], reserved [1:0] = 0;
    # then per type, in LL/OF/ML order: the FSE table description
    # (mode 2) or single RLE symbol byte (mode 1).
    private def write_sequence_tables(io : IO,
                                      ll_plan : FSE::EncodePlan | FSE::PlanChoice,
                                      of_plan : FSE::EncodePlan | FSE::PlanChoice,
                                      ml_plan : FSE::EncodePlan | FSE::PlanChoice) : Nil
      modes = ((ll_plan.mode & 3) << 6) | ((of_plan.mode & 3) << 4) |
              ((ml_plan.mode & 3) << 2)
      io.write_byte(modes.to_u8)
      {ll_plan, of_plan, ml_plan}.each do |plan|
        if description = plan.description
          io.write(description)
        elsif symbol = plan.rle_symbol
          io.write_byte(symbol.to_u8)
        end
      end
      nil
    end

    private def write_best_literals_section(io : IO, literals : Bytes,
                                            raw_only : Bool = false) : Nil
      if raw_only
        write_raw_rle_literals_header(io, 0_u8, literals.size)
        io.write(literals) unless literals.empty?
        return
      end
      raw_size = literals.size + raw_rle_header_size(literals.size)
      rle = rle_literals_section(literals)
      best_size = raw_size
      best_size = rle.size if rle && rle.size < best_size
      huffman = huffman_literals_section(literals, best_size)
      if huffman && huffman.size < best_size
        io.write(huffman)
      elsif rle && rle.size < raw_size
        io.write(rle)
      else
        write_raw_rle_literals_header(io, 0_u8, literals.size)
        io.write(literals) unless literals.empty?
      end
    end

    private def raw_rle_header_size(regen : Int32) : Int32
      if regen <= 31
        1
      elsif regen <= 4095
        2
      else
        3
      end
    end

    private def rle_literals_section(literals : Bytes) : Bytes?
      return if literals.empty?
      return unless all_same_byte?(literals)
      io = IO::Memory.new
      write_raw_rle_literals_header(io, 1_u8, literals.size)
      io.write_byte(literals[0])
      io.to_slice.dup
    end

    private def write_raw_rle_literals_header(io : IO, block_type : UInt8,
                                              regen : Int32) : Nil
      if regen <= 31
        io.write_byte(((regen << 3).to_u8) | block_type)
      elsif regen <= 4095
        b0 = block_type | (1_u8 << 2) | (((regen & 0x0F) << 4).to_u8)
        b1 = ((regen >> 4) & 0xFF).to_u8
        io.write_byte(b0)
        io.write_byte(b1)
      else
        b0 = block_type | (3_u8 << 2) | (((regen & 0x0F) << 4).to_u8)
        b1 = ((regen >> 4) & 0xFF).to_u8
        b2 = ((regen >> 12) & 0xFF).to_u8
        io.write_byte(b0)
        io.write_byte(b1)
        io.write_byte(b2)
      end
    end

    private def huffman_literals_section(literals : Bytes, best_size : Int32) : Bytes?
      table = Huffman::EncodeTable.build(literals, best_size)
      return unless table
      tree = table.tree_description
      if literals.size <= HUFFMAN_SINGLE_MAX
        huffman_single_literals_section(literals, table, tree, best_size)
      else
        huffman_four_stream_literals_section(literals, table, tree, best_size)
      end
    end

    private def huffman_single_literals_section(literals : Bytes, table : Huffman::EncodeTable,
                                                tree : Bytes, best_size : Int32) : Bytes?
      regen = literals.size
      stream_size = table.stream_size(literals)
      comp = tree.size + stream_size
      return if comp > HUFFMAN_SINGLE_MAX
      return if 3 + comp >= best_size
      stream = table.encode_stream(literals, stream_size)
      value = 2_u32 | (regen.to_u32 << 4) | (comp.to_u32 << 14)
      io = IO::Memory.new
      Zstd.write_u24_le(io, value)
      io.write(tree)
      io.write(stream)
      io.to_slice.dup
    end

    private def huffman_four_stream_literals_section(literals : Bytes, table : Huffman::EncodeTable,
                                                     tree : Bytes, best_size : Int32) : Bytes?
      regen = literals.size
      segment = (regen + 3) // 4
      last_segment = regen - 3 * segment
      size0 = table.stream_size(literals[0, segment])
      size1 = table.stream_size(literals[segment, segment])
      size2 = table.stream_size(literals[2 * segment, segment])
      size3 = table.stream_size(literals[3 * segment, last_segment])
      largest = Math.max(Math.max(size0, size1), Math.max(size2, size3))
      return if largest > 0xFFFF
      comp = tree.size + 6 + size0 + size1 + size2 + size3
      header_size = huffman_four_stream_header_size(regen, comp)
      return if header_size.nil?
      return if header_size + comp >= best_size
      streams = [
        table.encode_stream(literals[0, segment], size0),
        table.encode_stream(literals[segment, segment], size1),
        table.encode_stream(literals[2 * segment, segment], size2),
        table.encode_stream(literals[3 * segment, last_segment], size3),
      ]
      huffman_four_stream_section(regen, tree, streams, comp, header_size)
    end

    private def huffman_four_stream_header_size(regen : Int32, comp : Int32) : Int32?
      if regen <= HUFFMAN_FOUR_SMALL_MAX && comp <= HUFFMAN_FOUR_SMALL_MAX
        4
      elsif regen <= HUFFMAN_FOUR_LARGE_MAX && comp <= HUFFMAN_FOUR_LARGE_MAX
        5
      end
    end

    private def huffman_four_stream_section(regen : Int32, tree : Bytes, streams : Array(Bytes),
                                            comp : Int32, header_size : Int32) : Bytes
      io = IO::Memory.new
      if header_size == 4
        value = 2_u32 | (2_u32 << 2) | (regen.to_u32 << 4) | (comp.to_u32 << 18)
        Zstd.write_u32_le(io, value)
      else
        value = 2_u64 | (3_u64 << 2) | (regen.to_u64 << 4) | (comp.to_u64 << 22)
        Zstd.write_u32_le(io, (value & 0xFFFF_FFFF_u64).to_u32)
        io.write_byte(((value >> 32) & 0xFF_u64).to_u8)
      end
      write_four_stream_literals(io, tree, streams)
    end

    private def write_four_stream_literals(io : IO, tree : Bytes,
                                           streams : Array(Bytes)) : Bytes
      io.write(tree)
      3.times { |i| Zstd.write_u16_le(io, streams[i].size.to_u16) }
      streams.each { |stream| io.write(stream) }
      io.to_slice.dup
    end

    private def write_sequences_header(io : IO, count : Int32) : Nil
      if count < SEQUENCE_COUNT_ONE_MAX
        io.write_byte(count.to_u8)
      elsif count < SEQUENCE_COUNT_TWO_MAX
        io.write_byte((SEQUENCE_COUNT_ONE_MAX + (count >> 8)).to_u8)
        io.write_byte((count & 0xFF).to_u8)
      else
        remaining = count - SEQUENCE_COUNT_TWO_MAX
        io.write_byte(0xFF_u8)
        io.write_byte((remaining & 0xFF).to_u8)
        io.write_byte(((remaining >> 8) & 0xFF).to_u8)
      end
    end
  end
end
