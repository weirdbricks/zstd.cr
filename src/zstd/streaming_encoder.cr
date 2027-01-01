require "./errors"
require "./streaming_status"
require "./constants"
require "./binary"
require "./xxhash64"
require "./bitstream"
require "./fse"
require "./huffman"

module Zstd
  # Bounded-output streaming compressor for a single zstd frame at a time.
  #
  # A `StreamingEncoder` keeps long-lived state across calls: the LZ77
  # match history (a circular window spanning block boundaries with
  # persistent absolute-position hash chains), repeat offset history,
  # the incremental xxHash64 checksum state, and the frame header state.
  # Only newly appended positions are inserted into the chains; retained
  # history is logically trimmed to the last `window_size` bytes (at most
  # the declared window, 8 MiB by default), so memory stays bounded by the
  # window and matches can reference earlier blocks and earlier `feed`
  # calls, while emitted offsets never exceed the declared window.
  # Offset == window is legal and searchable: chain-ring capacities are
  # power-of-two values at least the window, and a match at the ring
  # boundary is checked and then traversal stops before reading the
  # aliased link slot (older positions are out of window). History is per
  # frame: `reset` (and sealing via `close`/`abandon`) clears it.
  # The byte ring is sized lazily to the next power of two covering the
  # retained window plus one block: the logical requirement is
  # `window_size + effective_block_size` (~8.25 MiB at the defaults), and
  # the power-of-two rounding makes the actual allocation up to 2x that
  # (16 MiB for the default 8 MiB window + 128 KiB block). `history_size`
  # itself never exceeds the declared window.
  # Blocks that are incompressible (even against retained history) or
  # whose conservative compressed-size floor cannot beat a raw block skip
  # compression and fall back to raw blocks like the one-shot encoder.
  # Input can be fed in arbitrary-sized chunks and output is
  # written into caller-provided buffers (or an `IO`) under a bounded cap:
  # a call never produces more output than the supplied buffer holds, and
  # it reports how much input it consumed and output it produced.
  #
  # ## Output cap and resume cursor
  #
  # Every `feed`/`flush`/`finish`/`close` call takes an output cap: the
  # size of the caller-owned `Bytes` slice given as `output` (or, for the
  # convenience overloads, an explicit `max_output` that must not exceed
  # that slice's size). A call only fills that prefix; it never writes at
  # or past the cap, and the bytes it writes are always a prefix of the
  # byte stream an unlimited-cap call (same input chunking, same
  # flush/finish boundaries) would produce. If the cap fills while output
  # is pending, the call returns `Status::NeedMoreOutput` and the caller
  # resumes with `Result#resume_input_offset`:
  #
  # ```
  # # `input` is the slice offered to the call that returned `result`.
  # resume_at = result.resume_input_offset                # == result.input_consumed
  # next_input = input[resume_at, input.size - resume_at] # Bytes.empty at EOF
  # ```
  #
  # While `pending_output_size > 0` at entry (i.e. the previous `feed`
  # returned `NeedMoreOutput`), `feed` first drains pending output and
  # consumes no input until that draining completes. If the new buffer
  # still cannot hold all pending output, `feed` reports a consumed
  # count of zero relative to the slice it was offered and `next_input`
  # must be re-offered unchanged until the drain completes. If the
  # pending output drains fully within the call, `feed` continues in
  # the same call, consuming input (and possibly encoding and emitting
  # new blocks) within the remaining output cap. `flush`, `finish`, and
  # `close` never consume input, so their resume offset is always zero
  # (see `Result#resume_input_offset`); their `Status` (plus
  # `pending_output_size`) tells the caller to call the same operation
  # again with a fresh buffer.
  #
  # Allocation: `feed`/`flush`/`finish`/`close` into a caller `Bytes`
  # slice write output directly into that slice (no output copy); the
  # encoder's only retained output is the not-yet-delivered pending
  # block, held in an internal `IO::Memory` that grows to one block
  # (at most `effective_block_size` bytes plus frame overhead) and is
  # reused across drains until it empties. With `workers > 1` the
  # pending output can instead hold one parallel batch (up to
  # `max(workers, threshold blocks)` blocks). Input is taken by slice
  # reference but copied into the reusable pending-input buffer as it is
  # consumed; the buffer is cleared (not reallocated) after each encoded
  # block (or parallel batch), and sequence/entropy scratch buffers and
  # the block-build IO are reused across blocks, so callers may reuse or
  # mutate their input slice as soon as a call returns. The `max_output`
  # overloads and the `IO` overloads keep the same contract; the `IO`
  # overloads additionally use a bounded internal scratch buffer.
  #
  # With `workers > 1` (see `#workers`) the encoder buffers until the
  # parallel threshold (`PARALLEL_MIN_SIZE` bytes, scaled to whole
  # blocks for a smaller configured window) is reached, then compresses
  # deterministic block-aligned chunks on a reusable pool of Crystal
  # `Thread` workers persisted across `feed` calls within a frame and
  # stopped on `finish`/`close`/`abandon`/`reset`. Parallel chunks are
  # standalone blocks (fresh LZ77 history per chunk, raw offsets, fresh
  # sequence FSE tables per block, no repeat offsets across chunk
  # boundaries) inside the same standard frame. Below the threshold
  # output stays byte-identical to `workers: 1`.
  #
  # ## IO overload failure semantics
  #
  # The `IO` overloads (`feed`/`flush`/`finish`/`close` with an `IO` and
  # `compress_to_io`) are all-or-raise: if `output.write` raises partway
  # through a call, the encoder is marked failed and every subsequent
  # operation other than `reset` raises `Error` until `reset` is called.
  # Already-consumed input is never re-fed on retry; the caller should
  # treat the frame as lost and reset (or start a new encoder).
  #
  # The three operations mirror the usual streaming state machine:
  #
  # * `feed` ("continue") absorbs input, encoding a block whenever a full
  #   128 KiB block has accumulated (with `workers > 1`, a deterministic
  #   batch of whole blocks once the parallel threshold is buffered).
  #   Input that does not fit (because the
  #   output buffer filled) is not consumed; the caller re-offers the
  #   unconsumed remainder, starting at `result.resume_input_offset`.
  # * `flush` ends the current block at a partial boundary
  #   (`Last_Block = 0`) so a streaming decoder can emit the data so far,
  #   without ending the frame. Flushing with no pending input is a no-op.
  # * `close` ends the session *without* a final block: it flushes any
  #   buffered input as a non-final block, drains any pending output into
  #   the caller's buffer, and then seals the encoder. Once fully drained
  #   (`closed?`, `Status::Closed`) the emitted bytes are a decodable
  #   open-frame prefix for `StreamingDecoder`; a capped call that returns
  #   `NeedMoreOutput` has not finished delivering its flushed block yet.
  #   No `Last_Block = 1` block and no content checksum are ever written
  #   by `close`; buffered input is flushed, never discarded (only
  #   `abandon` discards it). Use `abandon` instead to cancel
  #   immediately, discarding buffered input and any undrained pending
  #   output without emitting anything further.
  #   `abandon` is not prefix-preserving: previously delivered bytes may
  #   end mid-header, mid-block, or mid-checksum and need not decode.
  #   If finalization has already started (a capped `finish` emitted the
  #   final block and left its output pending), `close` drains that
  #   finish and reports `FrameComplete` instead of open-sealing an
  #   already-finalized frame.
  # * `finish` ends the frame with a final block (`Last_Block = 1`) plus
  #   the optional content checksum. After `finish` completes, call
  #   `reset` to reuse the encoder for another frame. `close`/`abandon`
  #   also require a `reset` before reuse. Once the final block has been
  #   emitted, even if its output is still draining (`NeedMoreOutput`),
  #   finalization is latched: `feed`, `flush`, and `compress_to_io`
  #   raise `Error` until `reset`, so no new block can be appended to an
  #   already-finalized frame.
  #
  # Frame headers are emitted lazily with an unknown content size
  # (Frame_Content_Size flag 0, no Frame_Content_Size field;
  # single-segment flag off), because the total size is not known up
  # front in streaming mode. The window descriptor advertises the
  # configured window (8 MiB by default, byte 0x68); see `window_size`.
  #
  # Example (buffer to buffer, with backpressure):
  #
  # ```
  # encoder = Zstd::StreamingEncoder.new
  # out = Bytes.new(16 * 1024)
  # result = encoder.feed(input, out)
  # result.status            # => Zstd::StreamingEncoder::Status
  # result.input_consumed    # => bytes taken from `input`
  # result.resume_input_offset # => input_consumed (see Result docs)
  # result.output_written    # => bytes written into `out`
  # result.needs_more_output? # => true if `out` filled with output pending
  # ```
  #
  # Example (IO to IO):
  #
  # ```
  # encoder = Zstd::StreamingEncoder.new
  # encoder.compress_to_io(File.open("in.bin"), File.open("out.zst", "w"))
  # ```
  class StreamingEncoder
    # Outcome of a single `feed` / `flush` / `finish` / `close` call.
    #
    # See `Zstd::StreamingResult` for the unified predicate vocabulary
    # shared with `StreamingDecoder::Result`; every status below is
    # paired with counts on `Result` (`input_consumed`, `output_written`,
    # `resume_input_offset`), and errors raise `Zstd::Error` subclasses
    # instead of returning a status.
    enum Status
      # All offered input was consumed and no output is pending; more
      # input may follow. This is the drained/rest state. (`flush`
      # no longer returns this; see `FlushComplete`.)
      NeedMoreInput
      # `NeedsInput` alias (the `StreamingDecoder::Status` name), so the
      # two status enums share one vocabulary. `NeedsInput == NeedMoreInput`.
      NeedsInput = NeedMoreInput
      # The output reached its cap while encoded output is still pending
      # internally (`pending_output_size > 0`). Call the same operation
      # again with a fresh output buffer (and, for `feed`, the unconsumed
      # input tail starting at `Result#resume_input_offset`). `feed`
      # consumes no input until the pending output drains; if it drains
      # within the call, input may be consumed later in that same call.
      NeedMoreOutput
      # `OutputFull` alias (the `StreamingDecoder::Status` name).
      # `OutputFull == NeedMoreOutput`.
      OutputFull = NeedMoreOutput
      # A `flush` call (or the draining tail of one) has fully written out
      # its partial block: no output is pending and no input remains
      # unflushed. `flush_complete?` is true, `output_full?` /
      # `need_more_output?` are false, and `operation_complete?` stays true.
      # Only `flush`/`flush_into` (and their `IO` overload) return this.
      FlushComplete
      # `finish` has written the final block and any frame tail; the
      # frame is complete and the encoder can be `reset` for reuse.
      FrameComplete
      # `close` has drained the flushed (non-final) output and sealed the
      # encoder without a final block or checksum; the frame is an open
      # prefix that a streaming decoder can still consume incrementally.
      # `abandon` also returns `Closed`, but it is cancellation and may
      # leave previously delivered bytes truncated mid-header/block/checksum.
      # Call `reset` before reusing the encoder.
      Closed
    end

    # Result of one streaming call. Includes `Zstd::StreamingResult`:
    # `need_more_input?`, `output_full?`/`need_more_output?`,
    # `flush_complete?`, `frame_complete?`, `closed?`,
    # `operation_complete?`/`drained?`, `terminal?`, and count aliases
    # `bytes_consumed`/`bytes_produced` are available alongside the
    # historical `needs_more_input?`/`needs_more_output?` names.
    struct Result
      include Zstd::StreamingResult
      # How the call ended; see `Status`.
      getter status : Status
      # Bytes consumed from the input slice offered to this call. This is
      # zero whenever pending output remains undrained at return (the
      # call only drained output) and for `flush`/`finish`/`close`, which
      # take no input. If pending output present at entry drains fully
      # during the call, `feed` then consumes input normally in the same
      # call and reports it here.
      getter input_consumed : Int32
      # Bytes written into the output buffer supplied to this call; never
      # more than the call's output cap (the buffer's size, or the
      # `max_output` of the capped overloads).
      getter output_written : Int32
      # Resume cursor into the input slice offered to this call: re-offer
      # `input[resume_input_offset, input.size - resume_input_offset]`
      # next. Always equals `input_consumed` for calls this encoder
      # returns today; it is spelled out so resume logic does not have to
      # guess whether an unconsumed tail exists when the output cap
      # filled. Zero for `flush`/`finish`/`close`/`abandon` results,
      # which consume no input.
      getter resume_input_offset : Int32

      def initialize(@status : Status, @input_consumed : Int32,
                     @output_written : Int32, @resume_input_offset : Int32 = 0)
      end

      # Bytes written into the output buffer supplied to this call
      # (uniform `StreamingResult` name; equals `output_written`).
      def bytes_produced : Int32
        @output_written
      end

      # True when all offered input was consumed, nothing is pending,
      # and more input may follow (the drained/rest state).
      def need_more_input? : Bool
        @status == Status::NeedMoreInput
      end

      # True when the output cap filled while output is still pending
      # internally; call again with a fresh output buffer (and the
      # unconsumed input tail) to drain.
      def output_full? : Bool
        @status == Status::NeedMoreOutput
      end

      # True when a `flush` call drained its partial block completely.
      def flush_complete? : Bool
        @status == Status::FlushComplete
      end

      # True when a `finish` call has completed the frame.
      def frame_complete? : Bool
        @status == Status::FrameComplete
      end

      # True when a `close` call has sealed the encoder with an open
      # (unfinalized) frame: no final block and no checksum were written.
      def closed? : Bool
        @status == Status::Closed
      end

      # The encoder has no open-ended decoder outcome; always false.
      # Present so generic `StreamingResult` code driving both
      # directions can call it unconditionally.
      def open_ended? : Bool
        false
      end
    end

    getter level : Int32
    getter? checksum : Bool
    # Dictionary content bytes configured for this encoder, if any
    # (raw content for formatted dictionaries; copied at construction;
    # never mutated, never emitted).
    getter dictionary : Bytes?
    # Parsed form of `dictionary` (raw or formatted), or nil; see
    # `Encoder#parsed_dictionary` for the encoder policy.
    getter parsed_dictionary : Dictionary?
    # Effective window size advertised in the frame header (UInt64
    # bytes), after rounding any requested `window_size`/`window_log`
    # up to the nearest representable window descriptor value.
    getter window_size : UInt64
    # Number of compression workers. `1` (the default) keeps the
    # single-threaded path and byte-identical output. Values above 1
    # encode whole blocks in parallel once at least two 128 KiB blocks
    # (`PARALLEL_MIN_SIZE`) are buffered, using a reusable worker pool
    # and deterministic block-aligned chunks in input order. Parallel
    # chunks are encoded as standalone blocks (fresh LZ77 history per
    # chunk, raw offset encodings, no repeat FSE table modes) inside the
    # same standard frame.
    getter workers : Int32

    @parallel_active : Bool
    @parallel_first_batch : Bool
    @parallel_pool : ParallelWorkerPool?
    @frame_emitted_input : UInt64
    @standalone_blocks : Bool
    @incomp_seen : Array(UInt64)?
    @dictionary_seed : Bytes
    @data_ring : Bytes
    @data_mask : Int32
    @prev : Array(Int32)
    @chain_mask : Int32
    @head : Array(Int32)
    @inserted_pos : Int32
    @abs_end : Int32
    @history_size : Int32
    @literal_io : IO::Memory
    @sequences : Array(Sequence)
    @block_build_io : IO::Memory
    @io_scratch : Bytes
    @io_input_scratch : Bytes

    HASH_LOG          = 16
    HASH_SIZE         = 1 << HASH_LOG
    WINDOW_SIZE       = 8 * 1024 * 1024
    MAX_MATCH_LENGTH  = 131_074
    IO_CHUNK_SIZE     =    8192
    DEFAULT_IO_CHUNK  =   16384
    PARALLEL_MIN_SIZE = MAX_BLOCK_SIZE * 2
    # Smallest window the RFC 8878 window descriptor can represent
    # (exponent 0, mantissa 0).
    MIN_WINDOW_SIZE = 1024_u64
    # Largest window this encoder will declare. The pure-Crystal match
    # finder keeps its history in memory, so declarations above the
    # default 8 MiB cap are rejected rather than silently rounded.
    MAX_WINDOW_SIZE = WINDOW_SIZE.to_u64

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

    CODE_SMALL_LIMIT       =     256
    HUFFMAN_SINGLE_MAX     =   1_023
    HUFFMAN_FOUR_SMALL_MAX =  16_383
    HUFFMAN_FOUR_LARGE_MAX = 262_143
    SEQUENCE_COUNT_ONE_MAX =     128
    SEQUENCE_COUNT_TWO_MAX =  0x7F00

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

    # Persistent per-symbol-type sequence scratch buffers reused across
    # blocks: codes, packed extras/bits, FSE updates and frequency counts.
    private class SeqScratch
      property codes : Slice(Int32)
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
          cap = Math.max(n, @codes.size * 2)
          @codes = Slice(Int32).new(cap)
          @xtra = Slice(Int32).new(cap)
        end
        @updates = Slice(UInt32).new(n) if @updates.size < n
        @freq = Slice(Int32).new(freq_n, 0) if @freq.size < freq_n
      end
    end

    private struct ParallelChunk
      getter index : Int32
      getter data : Bytes
      getter? final_block : Bool
      getter dictionary_seed : Bytes?

      def initialize(@index : Int32, @data : Bytes, @final_block : Bool,
                     @dictionary_seed : Bytes?)
      end
    end

    private class ParallelSpinLock
      def initialize
        @locked = Atomic(Int32).new(0)
      end

      def synchronize(&)
        while @locked.swap(1) != 0
          Thread.yield
        end
        begin
          yield
        ensure
          @locked.set(0)
        end
      end
    end

    private class ParallelWorkerPool
      @lock = ParallelSpinLock.new
      @jobs = Array(ParallelChunk).new
      @results = Array(Bytes?).new(0, nil)
      @errors = Array(Exception?).new(0, nil)
      @next_job = 0
      @completed = 0
      @shutdown = false
      @threads : Array(Thread)

      def initialize(level : Int32, window_size : UInt64, worker_count : Int32)
        @threads = [] of Thread
        encoders = Array(StreamingEncoder).new(worker_count) do
          StreamingEncoder.new(level: level, checksum: false, window_size: window_size)
        end
        encoders.each do |encoder|
          @threads << Thread.new { worker_loop(encoder) }
        end
      end

      private def worker_loop(encoder : StreamingEncoder) : Nil
        loop do
          job : ParallelChunk? = nil
          stop = false
          @lock.synchronize do
            stop = @shutdown
            if @next_job < @jobs.size
              job = @jobs[@next_job]
              @next_job += 1
            end
          end
          if current = job
            result : Bytes? = nil
            error : Exception? = nil
            begin
              result = encoder.encode_parallel_chunk(current.data,
                current.final_block?, current.dictionary_seed)
            rescue ex
              error = ex
            end
            @lock.synchronize do
              @results[current.index] = result
              @errors[current.index] = error
              @completed += 1
            end
          elsif stop
            break
          else
            Thread.sleep(0.0002.seconds)
          end
        end
      end

      def run(chunks : Array(ParallelChunk)) : Array(Bytes)
        return [] of Bytes if chunks.empty?
        @lock.synchronize do
          @jobs = chunks
          @results = Array(Bytes?).new(chunks.size, nil)
          @errors = Array(Exception?).new(chunks.size, nil)
          @next_job = 0
          @completed = 0
        end
        loop do
          done = false
          @lock.synchronize { done = @completed >= chunks.size }
          break if done
          Thread.sleep(0.0001.seconds)
        end
        outputs = Array(Bytes).new(chunks.size)
        first_error : Exception? = nil
        @lock.synchronize do
          chunks.size.times do |i|
            if ex = @errors[i]
              first_error ||= ex
            else
              outputs << (@results[i] || Bytes.empty)
            end
          end
        end
        raise first_error if first_error
        outputs
      end

      def stop : Nil
        @lock.synchronize { @shutdown = true }
        @threads.each(&.join)
        @threads.clear
      end
    end

    # Deterministic partition of *block_count* whole/partial blocks
    # across worker jobs. Up to two blocks use `min(workers,
    # block_count)` one-block chunks; larger batches keep one job in
    # reserve so at least one chunk spans blocks, making chunk
    # boundaries depend on the worker count while staying within
    # `workers` blocks per batch.
    protected def self.parallel_chunk_ranges_for_blocks(block_count : Int32,
                                                        workers : Int32) : Array(Tuple(Int32, Int32))
      return [] of Tuple(Int32, Int32) if block_count <= 0
      jobs = if workers <= 2 || block_count <= 2
               Math.min(workers, block_count)
             else
               Math.min(workers - 1, block_count)
             end
      jobs = 1 if jobs < 1
      base = block_count // jobs
      remainder = block_count % jobs
      ranges = [] of Tuple(Int32, Int32)
      block = 0
      jobs.times do |idx|
        count = base + (idx < remainder ? 1 : 0)
        ranges << {block, count}
        block += count
      end
      ranges
    end

    # Creates an encoder for a new frame.
    #
    # *level* selects match-search effort (same range as `Encoder`:
    # `-131072..22`, default `3`). *checksum* controls whether the frame
    # carries the low 32 bits of the incremental xxHash64 digest of the
    # content (default `true`, consistent with `Encoder`).
    #
    # *window_size*/*window_log* configure the window declared in the
    # frame header (the frame is always non-single-segment with no
    # Frame_Content_Size field). Exactly one may be given; giving both
    # raises `ArgumentError`. The default (neither given) declares the
    # maximum supported window, 8 MiB (window descriptor `0x68`), as
    # before. `window_size` is a byte count (UInt64) and `window_log`
    # a base-2 exponent; the requested window is rounded up to the
    # nearest value representable by a zstd window descriptor (see
    # #window_size), and `ArgumentError` is raised unless the result
    # lies in `MIN_WINDOW_SIZE..MAX_WINDOW_SIZE` (1 KiB..8 MiB). The
    # match finder never emits offsets beyond the declared window:
    # its history is trimmed to the effective window size.
    #
    # *dictionary* (raw or formatted) seeds match history with its
    # content bytes preceding the frame's input (copied at
    # construction, never mutated or emitted; checksums/FCS cover
    # input only). Only the last `window_size` bytes are usable.
    # `reset` re-seeds it for the next frame; `close`/`abandon` clear
    # the live history until `reset`.
    #
    # *workers* (default `1`) keeps the single-threaded path and output
    # byte-identical. With `workers > 1`, once at least two whole
    # blocks (`PARALLEL_MIN_SIZE`, 262,144 bytes at the default block
    # size) are buffered, blocks are compressed across a reusable pool
    # of Crystal `Thread` workers using deterministic block-aligned
    # chunks in input order; batched blocks are a bounded multiple of
    # `workers` blocks. A dictionary seeds only the first chunk when it
    # starts the frame (the same policy as one-shot parallel mode).
    # `workers < 1` raises `ArgumentError`.
    def initialize(@level : Int32 = DEFAULT_LEVEL, @checksum : Bool = true,
                   window_size : UInt64? = nil, window_log : Int32? = nil,
                   dictionary : Bytes? = nil,
                   parsed_dictionary : Dictionary? = nil,
                   @workers : Int32 = 1)
      @parsed_dictionary = parsed_dictionary || Dictionary.parse(dictionary)
      @dictionary = @parsed_dictionary.try(&.content)
      if @level < MIN_LEVEL || @level > MAX_LEVEL
        raise ArgumentError.new("invalid zstd compression level #{@level}")
      end
      if @workers < 1
        raise ArgumentError.new("invalid worker count #{@workers}: must be >= 1")
      end
      if window_size && window_log
        raise ArgumentError.new("window_size and window_log are mutually exclusive")
      end
      requested = if wl = window_log
                    raise ArgumentError.new("window_log out of supported range") if wl < 0 || wl > 63
                    1_u64 << wl
                  elsif ws = window_size
                    ws
                  else
                    MAX_WINDOW_SIZE
                  end
      @window_size = self.class.effective_window_size(requested)
      @window_descriptor = self.class.window_descriptor_for(@window_size)
      @pending_input = IO::Memory.new
      @pending_output = IO::Memory.new
      @pending_output_pos = 0
      @dictionary_seed = seeded_dictionary_history
      @data_ring = Bytes.empty
      @data_mask = 0
      @prev = Array(Int32).new(0, 0)
      @chain_mask = 0
      @head = Array(Int32).new(HASH_SIZE, 0)
      @inserted_pos = 0
      @abs_end = 0
      @history_size = 0
      @incomp_seen = nil
      @literal_io = IO::Memory.new
      @sequences = Array(Sequence).new
      @block_build_io = IO::Memory.new
      @writer = BitWriter.new
      @ll_scratch = SeqScratch.new
      @of_scratch = SeqScratch.new
      @ml_scratch = SeqScratch.new
      @io_scratch = Bytes.empty
      @io_input_scratch = Bytes.empty
      @parallel_active = false
      @parallel_first_batch = true
      @parallel_pool = nil
      @frame_emitted_input = 0_u64
      @standalone_blocks = false
      reset_frame_history
      @repeat_offsets = initial_repeats
      @sequence_tables = SequencesState.new
      @header_emitted = false
      @frame_tail_emitted = false
      @finished = false
      @closed = false
      @total_input_size = 0_u64
      @total_output_size = 0_u64
      @xxh = XXH64::State.new
      @failed = false
    end

    # Resets the persistent history/chain state to the start of a frame,
    # materializing the configured dictionary tail (if any) at absolute
    # positions 0...seed.size. Existing ring/prev allocations are reused.
    private def reset_frame_history : Nil
      reset_history_to(@dictionary_seed)
    end

    private def reset_history_to(seed : Bytes) : Nil
      @abs_end = seed.size
      @history_size = seed.size
      @inserted_pos = 0
      @head.fill(0)
      unless seed.empty?
        if @data_ring.size < seed.size
          cap = next_power_of_two(seed.size)
          @data_ring = Bytes.new(cap)
          @data_mask = cap - 1
        end
        ring_write_bytes(0, seed)
      end
      nil
    end

    private def reset_parallel_state : Nil
      stop_parallel_pool
      @parallel_active = false
      @parallel_first_batch = true
      @frame_emitted_input = 0_u64
      @standalone_blocks = false
      nil
    end

    private def stop_parallel_pool : Nil
      if pool = @parallel_pool
        pool.stop
        @parallel_pool = nil
      end
      nil
    end

    # Dictionary ID emitted in the frame header (formatted only).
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

    # Tail of the configured dictionary usable as initial match
    # history: the last `window_size` bytes (all of it when shorter).
    # Used to seed both the initial frame and every `reset` frame.
    private def seeded_dictionary_history : Bytes
      dict = @dictionary
      return Bytes.empty unless dict
      return Bytes.empty if dict.empty?
      cap = effective_max_offset
      return Bytes.empty if cap <= 0
      if dict.size <= cap
        dict
      else
        dict[dict.size - cap, cap]
      end
    end

    # Rounds *requested* (bytes) up to the smallest window size
    # representable by a zstd window descriptor that is >= *requested*,
    # validating against `MIN_WINDOW_SIZE..MAX_WINDOW_SIZE`.
    def self.effective_window_size(requested : UInt64) : UInt64
      if requested < MIN_WINDOW_SIZE || requested > MAX_WINDOW_SIZE
        raise ArgumentError.new("invalid streaming window size #{requested}: must be within #{MIN_WINDOW_SIZE}..#{MAX_WINDOW_SIZE}")
      end
      descriptor = window_descriptor_for_request(requested)
      window_size_for_descriptor(descriptor)
    end

    # Window descriptor byte for an already-effective (representable)
    # window size.
    def self.window_descriptor_for(window_size : UInt64) : UInt8
      window_descriptor_for_request(window_size)
    end

    private def self.window_descriptor_for_request(requested : UInt64) : UInt8
      exponent = 0
      while exponent <= 31
        window_log = 10 + exponent
        window_base = 1_u64 << window_log
        step = window_base >> 3
        mantissa = 0
        while mantissa <= 7
          candidate = window_base + step * mantissa.to_u64
          return ((exponent << 3) | mantissa).to_u8 if candidate >= requested
          mantissa += 1
        end
        exponent += 1
      end
      raise ArgumentError.new("invalid streaming window size #{requested}")
    end

    private def self.window_size_for_descriptor(descriptor : UInt8) : UInt64
      exponent = (descriptor >> 3).to_i
      mantissa = (descriptor & 0x07_u8).to_i
      window_base = 1_u64 << (10 + exponent)
      window_base + (window_base >> 3) * mantissa.to_u64
    end

    # Window descriptor byte written into the frame header.
    getter window_descriptor : UInt8

    # Base-2 logarithm (floor) of #window_size. Exact only when the
    # effective window is a power of two; prefer `window_size`.
    def window_log : Int32
      @window_size.bit_length - 1
    end

    # Largest block payload this encoder will emit: the zstd 128 KiB
    # block cap, further limited by the declared window (decoders
    # reject blocks larger than the window when it is smaller).
    def effective_block_size : Int32
      limit = @window_size
      limit < MAX_BLOCK_SIZE.to_u64 ? limit.to_i32 : MAX_BLOCK_SIZE
    end

    # True once `finish` has completed the current frame (all output
    # drained) or `close`/`abandon` has sealed an unfinalized frame.
    # Call `reset` before reusing the encoder. While finalization is
    # pending (the final block was emitted by a capped `finish` but its
    # output has not drained), `finished?` is still false and `abandon`
    # still cancels the frame; `feed`/`flush`/`compress_to_io` raise and
    # `close` drains the pending finish to `FrameComplete`.
    getter? finished : Bool

    # True once `close` or `abandon` has sealed the current frame
    # without writing a final block/checksum. The encoder rejects
    # further `feed`/`flush`/`finish` calls until `reset`. Distinct
    # from `finished?` after `finish`: a fully drained `close` leaves a
    # decodable open-frame prefix, not a complete standard frame;
    # `abandon` is cancellation and may leave previously delivered bytes
    # ending mid-header, mid-block, or mid-checksum.
    getter? closed : Bool

    # Bytes of input accepted in the current frame so far. Zeroed when
    # `finish` completes, or when `close`/`abandon` seals the frame
    # (and on `reset`).
    getter total_input_size : UInt64

    # Bytes of output delivered to callers in the current frame so far.
    # Zeroed together with `total_input_size` when a frame is sealed.
    getter total_output_size : UInt64

    # Bytes of input buffered but not yet encoded into a block.
    def pending_input_size : Int32
      @pending_input.size
    end

    # Bytes of encoded output buffered but not yet delivered.
    def pending_output_size : Int32
      @pending_output.size - @pending_output_pos
    end

    # Bytes of LZ77 match history currently retained for the current
    # frame. Never exceeds the declared `window_size`: after each block
    # the history is trimmed to the most recent `window_size` bytes, so
    # matches may reach back across `feed` calls and block boundaries
    # but never further than the window advertised in the frame header.
    # Zero at the start of a frame and after `reset`/`abandon`/`close`
    # when no dictionary is configured; with a dictionary the seed
    # (tail bounded by the window) is retained at frame start and
    # re-seeded by `reset`, while `close`/`abandon` sealing clears it
    # until `reset`. The dictionary is not emitted and is not counted
    # in `total_input_size` or the checksum.
    def history_size : Int32
      @history_size
    end

    # Internal capacity of the circular data ring and hash-chain ring
    # (power-of-two rounded; exposed for bounded-memory specs).
    protected def data_ring_capacity : Int32
      @data_ring.size
    end

    protected def chain_ring_capacity : Int32
      @prev.size
    end

    # Object identity of the reusable pending-input IO buffer (stable
    # across blocks when the buffer is cleared rather than replaced).
    protected def pending_input_object_id : UInt64
      @pending_input.object_id
    end

    # Object identity of the lazy parallel worker pool, or `0_u64` when
    # no pool is live (single-threaded path, finished, or reset).
    protected def parallel_pool_object_id : UInt64
      @parallel_pool.try(&.object_id) || 0_u64
    end

    # Capacities of the reusable per-symbol sequence scratch buffers
    # (exposed to specs to pin allocation-free reuse across blocks).
    protected def sequence_scratch_capacities : {Int32, Int32, Int32, Int32}
      {@ll_scratch.codes.size, @ll_scratch.xtra.size, @ll_scratch.updates.size, @ll_scratch.freq.size}
    end

    # Repeat-offset history (three slots) maintained across blocks of
    # the current frame, following the decoder's update rules (see
    # `Decoder#resolve_offset`). The encoder emits repeat-offset
    # codes 1..3 whenever they resolve to the match offset, so this
    # state stays in lockstep with the decoder's. It resets to
    # {1, 4, 8} per frame (`reset`/`close`/`abandon` clearing) and
    # persists across blocks and `feed`/`flush` boundaries within a
    # frame; raw/RLE blocks and compressed candidates that fall back
    # to raw leave it untouched, exactly as the decoder's state is.
    def repeat_offsets : {Int32, Int32, Int32}
      @repeat_offsets
    end

    # Abandon any in-progress frame and start a fresh one with the same
    # level/checksum options and window configuration (`window_size`/
    # `window_descriptor`, retained across reset). Use after `finish`
    # to reuse the encoder for multiple files/sessions; safe to call at
    # any time. A configured dictionary re-seeds the match history for
    # the new frame (the dictionary itself is retained for the encoder's
    # life).
    def reset : Nil
      @pending_input.clear
      @pending_output.clear
      @pending_output_pos = 0
      reset_parallel_state
      reset_frame_history
      @repeat_offsets = initial_repeats
      @sequence_tables = SequencesState.new
      @header_emitted = false
      @frame_tail_emitted = false
      @finished = false
      @closed = false
      @failed = false
      @total_input_size = 0_u64
      @total_output_size = 0_u64
      @xxh = XXH64::State.new
      nil
    end

    # "Continue" operation: absorb as much of *input* as fits into the
    # current block, encoding (and writing out) each full 128 KiB block.
    #
    # *output*'s size is this call's output cap: at most that many bytes
    # are written, as a prefix of the unlimited-cap byte stream. Returns
    # a `Result` reporting `input_consumed` and `output_written`. When
    # `needs_more_output?` is true the output cap filled; call `feed`
    # again with a fresh output buffer and the input tail starting at
    # `result.resume_input_offset`. No input is consumed while pending
    # output remains undrained; if the drain completes within this call,
    # input is consumed later in the same call. An unconsumed tail must
    # be re-offered unchanged until the drain completes (passing
    # `Bytes.empty` to drain is equally correct). Once finalization has
    # started (a capped `finish` emitted
    # the final block), `feed` raises `Error` without consuming input or
    # writing output; call `finish` to drain or `reset` to reuse.
    def feed(input : Bytes, output : Bytes) : Result
      feed_into(input, output, output.size)
    end

    # Capped `feed`: like `feed(input, output)`, but this call's output
    # cap is *max_output*, which must satisfy
    # `0 <= max_output <= output.size` (otherwise `ArgumentError` is
    # raised and nothing is consumed or written). Only
    # `output[0, max_output]` is treated as available, so a caller can
    # park several frames/cursors in one buffer or reserve a slice of
    # it, and the unused remainder of *output* is left untouched. All
    # other semantics (including the `resume_input_offset` cursor) are
    # identical to `feed(input, output)`; with `feed_into(input, out,
    # out.size)` the two are exactly equivalent.
    def feed_into(input : Bytes, output : Bytes, max_output : Int32) : Result
      validate_output_cap!(output, max_output)
      capped_output = max_output == output.size ? output : output[0, max_output]
      feed_capped(input, capped_output)
    end

    private def ensure_not_failed! : Nil
      if @failed
        raise Error.new("streaming encoder failed during an earlier IO write; call reset")
      end
      nil
    end

    private def feed_capped(input : Bytes, output : Bytes) : Result
      ensure_not_failed!
      raise Error.new("streaming encoder is closed; call reset") if @closed
      raise Error.new("streaming encoder is finished; call reset") if @finished
      raise Error.new("streaming encoder is finalizing; call finish or reset") if @frame_tail_emitted

      written = 0
      unless pending_output_size == 0
        written = drain_into(output, written)
        return result(Status::NeedMoreOutput, 0, written) if pending_output_size > 0
      end

      consumed = 0
      if @workers > 1
        consumed, written = feed_parallel_loop(input, output, written)
      else
        while consumed < input.size
          space = effective_block_size - @pending_input.size
          take = Math.min(space, input.size - consumed)
          chunk = input[consumed, take]
          absorb(chunk)
          consumed += take
          break if @pending_input.size < effective_block_size

          encode_pending_block(last: false)
          written = drain_into(output, written)
          break if pending_output_size > 0
        end
      end

      if pending_output_size > 0
        result(Status::NeedMoreOutput, consumed, written)
      else
        result(Status::NeedMoreInput, consumed, written)
      end
    end

    private def feed_parallel_loop(input : Bytes, output : Bytes,
                                   written : Int32) : {Int32, Int32}
      consumed = 0
      while consumed < input.size
        target_bytes = parallel_target_blocks * effective_block_size
        space = target_bytes - @pending_input.size
        if space <= 0
          @parallel_active = true
          @parallel_first_batch = false
          emit_parallel_pending(last: false)
          written = drain_into(output, written)
          break if pending_output_size > 0
          next
        end
        take = Math.min(space, input.size - consumed)
        absorb(input[consumed, take])
        consumed += take
        if @pending_input.size >= target_bytes
          @parallel_active = true
          @parallel_first_batch = false
          emit_parallel_pending(last: false)
          written = drain_into(output, written)
          break if pending_output_size > 0
        end
      end
      {consumed, written}
    end

    # `String` convenience overload of `feed`.
    def feed(input : String, output : Bytes) : Result
      feed(input.to_slice, output)
    end

    # `String` convenience overload of the capped `feed_into`.
    def feed_into(input : String, output : Bytes, max_output : Int32) : Result
      feed_into(input.to_slice, output, max_output)
    end

    # IO overload of `feed`: writes produced output to *output* using a
    # bounded internal scratch buffer, draining all encoded blocks.
    def feed(input : Bytes, output : IO) : Result
      ensure_not_failed!
      raise Error.new("streaming encoder is closed; call reset") if @closed
      raise Error.new("streaming encoder is finished; call reset") if @finished
      raise Error.new("streaming encoder is finalizing; call finish or reset") if @frame_tail_emitted

      scratch = io_scratch
      total_consumed = 0
      total_written = 0
      loop do
        remaining = input.size - total_consumed
        slice = remaining > 0 ? input[total_consumed, remaining] : Bytes.empty
        step = feed(slice, scratch)
        if step.output_written > 0
          begin
            output.write(scratch[0, step.output_written])
          rescue ex
            @failed = true
            raise ex
          end
          total_written += step.output_written
        end
        total_consumed += step.input_consumed
        break if total_consumed >= input.size && !step.needs_more_output?
        if step.input_consumed == 0 && step.output_written == 0
          break
        end
      end
      result(Status::NeedMoreInput, total_consumed, total_written)
    end

    # `String` convenience overload of the IO `feed`.
    def feed(input : String, output : IO) : Result
      feed(input.to_slice, output)
    end

    # Flush operation: encode any buffered input as a partial block with
    # `Last_Block = 0` and write it out, so a streaming decoder can
    # consume it immediately, without ending the frame. Flushing with no
    # pending input is a no-op that reports `FlushComplete` (operation
    # complete) and writes nothing.
    #
    # When `output_full?` / `need_more_output?` is true, call `flush`
    # again with a fresh output buffer to drain the rest of the flushed
    # block; the partial block is emitted exactly once. The *output*
    # slice size is the cap; see `flush_into` for an explicit smaller cap.
    # `flush` consumes no input, so the result's `resume_input_offset`
    # is always zero. A completed flush returns `Status::FlushComplete`
    # (`flush_complete?` true, `operation_complete?` true) -- not
    # `NeedMoreInput`, which is reserved for `feed` resting for input.
    # Once finalization has started (a capped `finish` emitted the final
    # block), `flush` raises `Error` without writing output; call
    # `finish` to drain or `reset` to reuse.
    def flush(output : Bytes) : Result
      flush_capped(output)
    end

    # Capped `flush`: like `flush(output)`, but this call's output cap is
    # *max_output* (must satisfy `0 <= max_output <= output.size`,
    # otherwise `ArgumentError`). Only `output[0, max_output]` is used;
    # the rest of *output* is left untouched.
    def flush_into(output : Bytes, max_output : Int32) : Result
      validate_output_cap!(output, max_output)
      capped_output = max_output == output.size ? output : output[0, max_output]
      flush_capped(capped_output)
    end

    private def flush_capped(output : Bytes) : Result
      ensure_not_failed!
      raise Error.new("streaming encoder is closed; call reset") if @closed
      raise Error.new("streaming encoder is finished; call reset") if @finished
      raise Error.new("streaming encoder is finalizing; call finish or reset") if @frame_tail_emitted

      written = drain_into(output, 0)
      return result(Status::NeedMoreOutput, 0, written) if pending_output_size > 0

      if @pending_input.size > 0
        if @workers > 1 && parallel_pending_ready?
          @parallel_active = true
          @parallel_first_batch = false
          emit_parallel_pending(last: false)
        elsif @workers > 1
          emit_stateful_pending(last: false)
        else
          encode_pending_block(last: false)
        end
        written = drain_into(output, written)
      end

      if pending_output_size > 0
        result(Status::NeedMoreOutput, 0, written)
      else
        result(Status::FlushComplete, 0, written)
      end
    end

    # IO overload of `flush`.
    def flush(output : IO) : Result
      ensure_not_failed!
      raise Error.new("streaming encoder is closed; call reset") if @closed
      raise Error.new("streaming encoder is finished; call reset") if @finished
      raise Error.new("streaming encoder is finalizing; call finish or reset") if @frame_tail_emitted

      scratch = io_scratch
      total_written = 0
      loop do
        step = flush(scratch)
        if step.output_written > 0
          begin
            output.write(scratch[0, step.output_written])
          rescue ex
            @failed = true
            raise ex
          end
          total_written += step.output_written
        end
        break if !step.needs_more_output? || step.output_written == 0
      end
      result(Status::FlushComplete, 0, total_written)
    end

    # Finish operation: encode any buffered input as the final block
    # (`Last_Block = 1`), append the checksum when enabled, and write
    # the frame tail out. When the returned `Result` is
    # `frame_complete?`, the frame is done; call `reset` to encode
    # another frame. Calling `finish` again after completion returns
    # `FrameComplete` with zero counts. The *output* slice size is the
    # cap; see `finish_into` for an explicit smaller cap. `finish`
    # consumes no input, so the result's `resume_input_offset` is zero.
    def finish(output : Bytes) : Result
      finish_capped(output)
    end

    # Capped `finish`: like `finish(output)`, but this call's output cap
    # is *max_output* (must satisfy `0 <= max_output <= output.size`,
    # otherwise `ArgumentError`). Only `output[0, max_output]` is used;
    # the rest of *output* is left untouched. `frame_complete?` is only
    # reported once every capped byte of the frame has been delivered.
    def finish_into(output : Bytes, max_output : Int32) : Result
      validate_output_cap!(output, max_output)
      capped_output = max_output == output.size ? output : output[0, max_output]
      finish_capped(capped_output)
    end

    private def finish_capped(output : Bytes) : Result
      ensure_not_failed!
      raise Error.new("streaming encoder is closed; call reset") if @closed
      return result(Status::FrameComplete, 0, 0) if @finished

      written = drain_into(output, 0)
      return result(Status::NeedMoreOutput, 0, written) if pending_output_size > 0

      unless @frame_tail_emitted
        if @workers > 1
          if parallel_pending_ready?
            @parallel_active = true
            @parallel_first_batch = false
            emit_parallel_pending(last: true)
          else
            emit_stateful_pending(last: true)
          end
        else
          encode_pending_block(last: true)
        end
        @frame_tail_emitted = true
        stop_parallel_pool
      end
      written = drain_into(output, written)

      if pending_output_size > 0
        result(Status::NeedMoreOutput, 0, written)
      else
        @finished = true
        result(Status::FrameComplete, 0, written)
      end
    end

    # IO overload of `finish`.
    def finish(output : IO) : Result
      ensure_not_failed!
      raise Error.new("streaming encoder is closed; call reset") if @closed
      return result(Status::FrameComplete, 0, 0) if @finished

      scratch = io_scratch
      total_written = 0
      loop do
        step = finish(scratch)
        if step.output_written > 0
          begin
            output.write(scratch[0, step.output_written])
          rescue ex
            @failed = true
            raise ex
          end
          total_written += step.output_written
        end
        break if !step.needs_more_output? || step.output_written == 0
      end
      result(Status::FrameComplete, 0, total_written)
    end

    # Close operation: end the session *open* — flush any buffered
    # input as a non-final block (`Last_Block = 0`), drain pending
    # output into *output*, and seal the encoder. No final
    # (`Last_Block = 1`) block and no content checksum are written, so
    # once all output has been drained (`closed?`, `Status::Closed`) the
    # bytes emitted are an unfinalized frame prefix that a
    # `StreamingDecoder` can decode incrementally (its `finish` will
    # still report truncation, as expected for an open frame). A capped
    # call returning `NeedMoreOutput` has not yet delivered its flushed
    # block; keep calling `close` until `closed?` before treating the
    # accumulated bytes as a decodable prefix.
    #
    # When `needs_more_output?` is true, call `close` again with a
    # fresh output buffer to drain the rest of the flushed block;
    # repeat until `closed?`. Input buffered but not yet flushed is
    # flushed by the first `close` call — it is never encoded as a
    # final block. Once sealed, `feed`/`flush`/`finish` raise
    # `Error`; call `reset` to encode another frame. Closing a frame
    # that was already `finish`ed is a no-op returning `FrameComplete`.
    # If a capped `finish` emitted the final block but its output is
    # still draining, `close` never open-seals: it drains that pending
    # finish and returns `FrameComplete` (or `NeedMoreOutput` until the
    # cap allows the drain to complete).
    # The *output* slice size is the cap; see `close_into` for an
    # explicit smaller cap. `close` consumes no input, so the result's
    # `resume_input_offset` is zero, and `closed?` is only reported once
    # all flushed output has been delivered within the cap.
    def close(output : Bytes) : Result
      close_capped(output)
    end

    # Capped `close`: like `close(output)`, but this call's output cap is
    # *max_output* (must satisfy `0 <= max_output <= output.size`,
    # otherwise `ArgumentError`). Only `output[0, max_output]` is used;
    # the rest of *output* is left untouched.
    def close_into(output : Bytes, max_output : Int32) : Result
      validate_output_cap!(output, max_output)
      capped_output = max_output == output.size ? output : output[0, max_output]
      close_capped(capped_output)
    end

    private def close_capped(output : Bytes) : Result
      ensure_not_failed!
      return result(Status::Closed, 0, 0) if @closed
      return result(Status::FrameComplete, 0, 0) if @finished
      return finish_capped(output) if @frame_tail_emitted

      written = drain_into(output, 0)
      if pending_output_size == 0 && @pending_input.size > 0
        if @workers > 1 && parallel_pending_ready?
          @parallel_active = true
          @parallel_first_batch = false
          emit_parallel_pending(last: false)
        elsif @workers > 1
          emit_stateful_pending(last: false)
        else
          encode_pending_block(last: false)
        end
        written = drain_into(output, written)
      end

      if pending_output_size > 0
        result(Status::NeedMoreOutput, 0, written)
      else
        seal_closed
        result(Status::Closed, 0, written)
      end
    end

    # IO overload of `close`: flushes (non-final) and drains all pending
    # output to *output* using a bounded internal scratch buffer, then
    # seals the encoder. Returns a `Closed` result on success (or
    # `FrameComplete` when the frame was already finished, or when a
    # pending finish is drained instead of open-sealing).
    def close(output : IO) : Result
      ensure_not_failed!
      return result(Status::Closed, 0, 0) if @closed
      return result(Status::FrameComplete, 0, 0) if @finished
      return finish(output) if @frame_tail_emitted

      scratch = io_scratch
      total_written = 0
      loop do
        step = close(scratch)
        if step.output_written > 0
          begin
            output.write(scratch[0, step.output_written])
          rescue ex
            @failed = true
            raise ex
          end
          total_written += step.output_written
        end
        break if !step.needs_more_output? || step.output_written == 0
      end
      result(Status::Closed, 0, total_written)
    end

    # Abandon operation: cancel the current frame immediately *without*
    # emitting anything further. Buffered (unflushed) input and any
    # undrained pending output are discarded, no final block and no
    # checksum are written. Unlike `close`, `abandon` neither flushes
    # nor drains.
    #
    # `abandon` is cancellation, not a prefix-preserving seal: bytes
    # already delivered to callers may end mid-header, mid-block, or
    # mid-checksum whenever an earlier call returned `NeedMoreOutput`
    # with pending output left undrained (for example `finish` or
    # `flush` into a 10-byte buffer). Such delivered bytes are not
    # necessarily decodable; `StreamingDecoder#end_input` rejects them
    # as truncated. Only a fully drained `close` (`closed?`,
    # `Status::Closed`, zero pending output) guarantees a decodable
    # open-frame prefix. After `abandon`, `closed?` and `finished?` are
    # true and `reset` is required before reuse. Abandoning an already
    # finished or closed encoder is a no-op (returns `FrameComplete` or
    # `Closed` with zero counts). Abandoning while a capped `finish` is
    # still draining is still cancellation: the pending final-block
    # output is discarded and the result is `Closed`, so the delivered
    # prefix may be truncated mid-frame.
    def abandon : Result
      ensure_not_failed!
      if @finished && !@closed
        result(Status::FrameComplete, 0, 0)
      else
        @pending_input.clear
        @pending_output.clear
        @pending_output_pos = 0
        seal_closed
        result(Status::Closed, 0, 0)
      end
    end

    # Stream a complete frame from *input* to *output* without holding
    # either side in memory: reads chunks of *chunk_size* bytes, feeds
    # them through this encoder, and finishes the frame at EOF. The
    # encoder must not be mid-frame with unflushed state the caller
    # still needs; any buffered input is included before the final
    # block. Returns the number of input bytes consumed. Raises `Error`
    # before reading *input* or writing *output* if finalization has
    # started (a capped `finish` emitted the final block but has not
    # drained); call `finish` to drain or `reset` to start a new session.
    def compress_to_io(input : IO, output : IO, chunk_size : Int32 = DEFAULT_IO_CHUNK) : UInt64
      ensure_not_failed!
      raise ArgumentError.new("chunk_size must be positive") if chunk_size <= 0
      raise Error.new("streaming encoder is closed; call reset") if @closed
      raise Error.new("streaming encoder is finished; call reset") if @finished
      raise Error.new("streaming encoder is finalizing; call finish or reset") if @frame_tail_emitted

      buffer = io_input_scratch(chunk_size)
      total = 0_u64
      loop do
        read = input.read(buffer)
        break if read == 0
        feed(buffer[0, read], output)
        total += read.to_u64
      end
      finish(output)
      total
    end

    # Reusable bounded output scratch for the IO overloads, so each
    # call does not allocate a fresh chunk buffer.
    private def io_scratch : Bytes
      scratch = @io_scratch
      if scratch.empty?
        scratch = Bytes.new(IO_CHUNK_SIZE)
        @io_scratch = scratch
      end
      scratch
    end

    # Reusable input chunk buffer for `compress_to_io`; grown on demand.
    private def io_input_scratch(size : Int32) : Bytes
      scratch = @io_input_scratch
      if scratch.size < size
        scratch = Bytes.new(size)
        @io_input_scratch = scratch
      end
      scratch[0, size]
    end

    private def seal_closed : Nil
      @pending_input.clear
      @pending_output.clear
      @pending_output_pos = 0
      reset_parallel_state
      @history_size = 0
      @abs_end = 0
      @inserted_pos = 0
      @head.fill(0)
      @repeat_offsets = {1, 4, 8}
      @sequence_tables = SequencesState.new
      @total_input_size = 0_u64
      @total_output_size = 0_u64
      @xxh = XXH64::State.new
      @closed = true
      @finished = true
      nil
    end

    private def result(status : Status, consumed : Int32, written : Int32) : Result
      Result.new(status, consumed, written, consumed)
    end

    # Validates an explicit per-call output cap against the supplied
    # buffer before anything is consumed or written.
    private def validate_output_cap!(output : Bytes, max_output : Int32) : Nil
      if max_output < 0 || max_output > output.size
        raise ArgumentError.new("max_output #{max_output} must be within 0..#{output.size}")
      end
      nil
    end

    private def absorb(chunk : Bytes) : Nil
      return if chunk.empty?
      @pending_input.write(chunk)
      @xxh.update(chunk) if @checksum
      @total_input_size += chunk.size.to_u64
      nil
    end

    # Copies pending output into `output` starting at `offset`; returns
    # the new offset (bytes written so far in this call).
    private def drain_into(output : Bytes, offset : Int32) : Int32
      return offset if output.empty? || pending_output_size == 0

      available = pending_output_size
      space = output.size - offset
      take = Math.min(available, space)
      return offset if take <= 0

      slice = @pending_output.to_slice
      output[offset, take].copy_from(slice[@pending_output_pos, take])
      @pending_output_pos += take
      @total_output_size += take.to_u64
      if @pending_output_pos >= @pending_output.size
        @pending_output.clear
        @pending_output_pos = 0
      end
      offset + take
    end

    private def emit_frame_header : Nil
      return if @header_emitted

      Zstd.write_u32_le(@pending_output, MAGIC)
      did = dictionary_id
      descriptor = @checksum ? 0x04_u8 : 0x00_u8
      descriptor |= 0x03_u8 if did != 0
      @pending_output.write_byte(descriptor)
      @pending_output.write_byte(@window_descriptor)
      Zstd.write_u32_le(@pending_output, did) if did != 0
      @header_emitted = true
      nil
    end

    private def encode_pending_block(last : Bool) : Nil
      chunk = @pending_input.size > 0 ? @pending_input.to_slice : Bytes.empty
      emit_frame_header
      write_block(chunk, last)
      if last && @checksum
        Zstd.write_u32_le(@pending_output, (@xxh.digest & 0xFFFF_FFFF_u64).to_u32)
      end
      @frame_emitted_input += chunk.size.to_u64
      @pending_input.clear
      nil
    end

    private def parallel_min_blocks : Int32
      block = effective_block_size
      return 2 if block <= 0
      blocks = (PARALLEL_MIN_SIZE + block - 1) // block
      blocks < 2 ? 2 : blocks
    end

    private def parallel_threshold_bytes : Int32
      parallel_min_blocks * effective_block_size
    end

    private def parallel_pending_ready? : Bool
      @parallel_active || @pending_input.size >= parallel_threshold_bytes
    end

    private def parallel_batch_blocks : Int32
      min = parallel_min_blocks
      @workers > min ? @workers : min
    end

    private def parallel_target_blocks : Int32
      @parallel_active && !@parallel_first_batch ? parallel_batch_blocks : parallel_min_blocks
    end

    private def ensure_parallel_pool : ParallelWorkerPool
      pool = @parallel_pool
      if pool.nil?
        pool = ParallelWorkerPool.new(@level, @window_size, @workers)
        @parallel_pool = pool
      end
      pool
    end

    private def emit_stateful_pending(last : Bool) : Nil
      emit_frame_header
      total = @pending_input.size
      block = effective_block_size
      if total == 0
        write_block(Bytes.empty, last)
      else
        data = @pending_input.to_slice
        offset = 0
        while offset < total
          len = Math.min(block, total - offset)
          full_block = len == block
          block_last = last && offset + len >= total && !full_block
          write_block(data[offset, len], block_last)
          offset += len
        end
        if last && total % block == 0
          write_block(Bytes.empty, true)
        end
      end
      if last && @checksum
        Zstd.write_u32_le(@pending_output, (@xxh.digest & 0xFFFF_FFFF_u64).to_u32)
      end
      @frame_emitted_input += total.to_u64
      @pending_input.clear
      nil
    end

    private def emit_parallel_pending(last : Bool) : Nil
      total = @pending_input.size
      if total == 0
        emit_frame_header
        write_block(Bytes.empty, last)
        if last && @checksum
          Zstd.write_u32_le(@pending_output, (@xxh.digest & 0xFFFF_FFFF_u64).to_u32)
        end
        return
      end
      data = @pending_input.to_slice
      block = effective_block_size
      block_count = (total + block - 1) // block
      ranges = self.class.parallel_chunk_ranges_for_blocks(block_count, @workers)
      chunks = Array(ParallelChunk).new(ranges.size)
      ranges.each_with_index do |(start_block, count), idx|
        start_byte = start_block * block
        end_byte = Math.min(total, (start_block + count) * block)
        chunk_data = data[start_byte, end_byte - start_byte]
        seed = idx == 0 && @frame_emitted_input == 0_u64 && !@dictionary_seed.empty? ? @dictionary_seed : nil
        chunk_last = last && idx == ranges.size - 1
        chunks << ParallelChunk.new(idx, chunk_data, chunk_last, seed)
      end
      outputs = ensure_parallel_pool.run(chunks)
      emit_frame_header
      outputs.each { |payload| @pending_output.write(payload) unless payload.empty? }
      if last && @checksum
        Zstd.write_u32_le(@pending_output, (@xxh.digest & 0xFFFF_FFFF_u64).to_u32)
      end
      @frame_emitted_input += total.to_u64
      @abs_end += total
      update_history_size
      @pending_input.clear
      nil
    end

    protected def encode_parallel_chunk(data : Bytes, final_block : Bool,
                                        dictionary_seed : Bytes?) : Bytes
      reset_history_to(dictionary_seed || Bytes.empty)
      @repeat_offsets = {1, 4, 8}
      @sequence_tables = SequencesState.new
      @pending_output.clear
      @pending_output_pos = 0
      @standalone_blocks = true
      if data.empty?
        write_block_header(@pending_output, final_block, BlockType::RAW, 0) if final_block
      else
        offset = 0
        block = effective_block_size
        while offset < data.size
          len = Math.min(block, data.size - offset)
          block_last = final_block && offset + len >= data.size
          write_block(data[offset, len], block_last)
          offset += len
        end
      end
      @pending_output.to_slice.dup
    ensure
      @standalone_blocks = false
    end

    private def write_block(chunk : Bytes, last : Bool) : Nil
      if chunk.empty?
        write_block_header(@pending_output, last, BlockType::RAW, 0)
        return
      end
      if @abs_end > POSITION_REBASE_THRESHOLD
        rebase_history_positions
      end
      chunk_start = @abs_end
      chunk_end = chunk_start + chunk.size
      history_start = chunk_start - @history_size
      prepare_block_data(chunk, chunk_start, history_start)
      if all_same_byte?(chunk)
        write_block_header(@pending_output, last, BlockType::RLE, chunk.size)
        @pending_output.write_byte(chunk[0])
        update_history_size
        return
      end
      ensure_chains(chunk_start, chunk_end, history_start)
      compressed, suffix_repeats, suffix_tables = encode_compressed_block(chunk, chunk_start, chunk_end)
      if compressed && compressed.size < chunk.size
        write_block_header(@pending_output, last, BlockType::COMPRESSED, compressed.size)
        @pending_output.write(compressed)
        # Only an emitted compressed block advances the decoder's
        # repeat state; commit the tentative state only now. Standalone
        # parallel blocks carry raw offsets and fresh tables, so their
        # state never carries across blocks/chunks.
        unless @standalone_blocks
          @repeat_offsets = suffix_repeats
          @sequence_tables = suffix_tables
        end
      else
        write_block_header(@pending_output, last, BlockType::RAW, chunk.size)
        @pending_output.write(chunk)
      end
      update_history_size
    end

    private def effective_max_offset : Int32
      limit = @window_size
      limit > Int32::MAX.to_u64 ? Int32::MAX : limit.to_i32
    end

    private def update_history_size : Nil
      cap = effective_max_offset
      @history_size = @abs_end < cap ? @abs_end : cap
      nil
    end

    private def next_power_of_two(n : Int32) : Int32
      size = 1
      while size < n
        size <<= 1
      end
      size
    end

    # Ensures the circular byte ring can hold the retained history plus
    # the new chunk, copying any retained history into a grown ring, then
    # appends the chunk at absolute positions starting at *chunk_start*.
    private def prepare_block_data(chunk : Bytes, chunk_start : Int32, history_start : Int32) : Nil
      required = (chunk_start - history_start) + chunk.size
      if @data_ring.size < required
        # Mask indexing requires a power of two; this rounds the
        # window+block capacity up (up to 2x; documented on the class).
        cap = next_power_of_two(required)
        new_ring = Bytes.new(cap)
        new_mask = cap - 1
        old_ring = @data_ring
        old_cap = old_ring.size
        old_mask = @data_mask
        if old_cap > 0
          p = history_start
          while p < chunk_start
            old_off = p & old_mask
            new_off = p & new_mask
            seg = Math.min(chunk_start - p, Math.min(old_cap - old_off, cap - new_off))
            new_ring[new_off, seg].copy_from(old_ring[old_off, seg])
            p += seg
          end
        end
        @data_ring = new_ring
        @data_mask = new_mask
      end
      ring_write_bytes(chunk_start, chunk)
      @abs_end = chunk_start + chunk.size
      nil
    end

    private def ring_write_bytes(abs_pos : Int32, src : Bytes) : Nil
      return if src.empty?
      offset = abs_pos & @data_mask
      first = Math.min(src.size, @data_ring.size - offset)
      @data_ring[offset, first].copy_from(src[0, first])
      rest = src.size - first
      if rest > 0
        @data_ring[0, rest].copy_from(src[first, rest])
      end
      nil
    end

    # Grows/keeps the persistent hash-chain ring so it can address every
    # legal offset in the current window, rebuilding retained history
    # only when the ring capacity actually changes, then catches up any
    # historical positions not yet inserted.
    private def ensure_chains(chunk_start : Int32, chunk_end : Int32, history_start : Int32) : Nil
      needed = Math.min(effective_max_offset, chunk_end)
      new_cap = next_power_of_two(needed)
      if @prev.size < new_cap
        @prev = Array(Int32).new(new_cap, 0)
        @chain_mask = new_cap - 1
        @head.fill(0)
        @inserted_pos = history_start
      elsif @inserted_pos < history_start
        @inserted_pos = history_start
      end
      catch_up_insertion(chunk_start)
      nil
    end

    private def catch_up_insertion(limit : Int32) : Nil
      while @inserted_pos < limit && @inserted_pos + 2 < @abs_end
        insert_at(@inserted_pos)
        @inserted_pos += 1
      end
      nil
    end

    private def scan_insert(pos : Int32) : Nil
      return if pos + 2 >= @abs_end
      insert_at(pos)
      @inserted_pos = pos + 1 if pos == @inserted_pos
      nil
    end

    private def insert_at(pos : Int32) : Nil
      h = hash3_at(pos)
      @prev[pos & @chain_mask] = @head[h]
      @head[h] = pos + 1
      nil
    end

    # Rebases absolute positions before they approach Int32 overflow so
    # arbitrarily long streams keep working with 32-bit position links.
    private def rebase_history_positions : Nil
      len = @history_size
      old_start = @abs_end - len
      saved = Bytes.new(len)
      p = 0
      while p < len
        saved[p] = @data_ring[(old_start + p) & @data_mask]
        p += 1
      end
      unless saved.empty?
        if @data_ring.size < saved.size
          cap = next_power_of_two(saved.size)
          @data_ring = Bytes.new(cap)
          @data_mask = cap - 1
        end
        ring_write_bytes(0, saved)
      end
      @abs_end = len
      @inserted_pos = 0
      @head.fill(0)
      nil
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

    # Stop searching for a longer match once one this long is found;
    # identical level mapping to `Encoder#match_accept_length`.
    protected def match_accept_length : Int32
      if @level <= 1
        8
      elsif @level <= 8
        64
      else
        MAX_MATCH_LENGTH
      end
    end

    @[AlwaysInline]
    protected def offset_within_window?(offset : Int32, max_offset : Int32) : Bool
      offset <= max_offset
    end

    # Encodes the chunk at absolute positions [chunk_start, chunk_end) as
    # a compressed block payload, allowing matches into retained history
    # through the persistent hash chains. Repeat-offset codes are chosen
    # from a *tentative* copy of `@repeat_offsets` (seeded from the
    # committed state, so repeat state persists across blocks within the
    # frame); the resulting state is returned alongside the payload and
    # committed by the caller only if the block is actually emitted
    # compressed. If the caller falls back to a raw block the decoder
    # never sees these sequences, so its repeat state must not move.
    private def encode_compressed_block(chunk : Bytes, chunk_start : Int32,
                                        chunk_end : Int32) : {Bytes?, {Int32, Int32, Int32}, SequencesState}
      tables = @standalone_blocks ? SequencesState.new : @sequence_tables
      if incompressible_block?(chunk) && !history_match_probe?(chunk_start, chunk_end)
        # Skip the chain scan for incompressible blocks, but still insert
        # their positions so a later block can match against them.
        catch_up_insertion(chunk_end)
        return {nil, @repeat_offsets, tables}
      end
      @literal_io.clear
      @sequences.clear
      depth = chain_depth
      anchor = chunk_start
      pos = chunk_start
      while pos + 2 < chunk_end
        candidate, match_len = find_match(pos, chunk_end, depth)
        if candidate >= 0 && match_len >= 3
          lit_len = pos - anchor
          write_ring_slice(@literal_io, anchor, lit_len) if lit_len > 0
          @sequences << Sequence.new(lit_len, pos - candidate, match_len)
          insert_end = pos + match_len
          j = pos
          while j < insert_end
            scan_insert(j)
            j += 1
          end
          pos = insert_end
          anchor = pos
        else
          scan_insert(pos)
          pos += 1
        end
      end
      return {nil, @repeat_offsets, tables} if @sequences.empty?

      write_ring_slice(@literal_io, anchor, chunk_end - anchor) if anchor < chunk_end
      build_compressed_block(@literal_io.to_slice, @sequences, tables, chunk.size)
    end

    private def write_ring_slice(io : IO, abs_pos : Int32, count : Int32) : Nil
      while count > 0
        offset = abs_pos & @data_mask
        seg = Math.min(count, @data_ring.size - offset)
        io.write(@data_ring[offset, seg])
        abs_pos += seg
        count -= seg
      end
      nil
    end

    STREAM_INCOMPRESSIBLE_MIN_SIZE   = 32_768
    STREAM_INCOMPRESSIBLE_SAMPLES    =  8_192
    STREAM_INCOMPRESSIBLE_STRIDE     = 16_384
    STREAM_INCOMPRESSIBLE_MAX_PROBES =     32
    STREAM_ENTROPY_GATE              =    7.9
    STREAM_ENTROPY_TABLE_SIZE        =  1_024
    STREAM_ENTROPY_TABLE             = StaticArray(Float64, 1025).new do |i|
      i == 0 ? 0.0 : i.to_f64 * Math.log2(i.to_f64)
    end
    HISTORY_PROBE_STRIDE      = 32
    POSITION_REBASE_THRESHOLD = Int32::MAX - 1_048_576

    protected def incompressibility_samples : Int32
      STREAM_INCOMPRESSIBLE_SAMPLES
    end

    protected def incompressibility_step(size : Int32) : Int32
      size // incompressibility_samples
    end

    # Cheap per-block incompressibility classification mirroring the
    # one-shot encoder's classification: a sample of the block must
    # have near-maximal byte entropy and share no repeated 8-byte
    # sequence among the samples. Never rejects compressible blocks on
    # its own; the history probe below guards cross-block repeats.
    protected def incompressible_block?(data : Bytes) : Bool # ameba:disable Metrics/CyclomaticComplexity
      size = data.size
      return false if size < STREAM_INCOMPRESSIBLE_MIN_SIZE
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
          if f <= STREAM_ENTROPY_TABLE_SIZE
            sum += STREAM_ENTROPY_TABLE[f]
          else
            ff = f.to_f64
            sum += ff * Math.log2(ff)
          end
        end
      end
      n = samples.to_f64
      return false if Math.log2(n) * n - sum < STREAM_ENTROPY_GATE * n
      seen = @incomp_seen
      if seen.nil? || seen.size != STREAM_INCOMPRESSIBLE_STRIDE
        seen = Array(UInt64).new(STREAM_INCOMPRESSIBLE_STRIDE, 0_u64)
        @incomp_seen = seen
      else
        seen.fill(0_u64)
      end
      seen_ptr = seen.to_unsafe
      table_mask = STREAM_INCOMPRESSIBLE_STRIDE - 1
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
          return false if probes >= STREAM_INCOMPRESSIBLE_MAX_PROBES
          slot = (slot + 1) & table_mask
        end
        i += step
      end
      true
    end

    # Probes sampled positions of a high-entropy block against retained
    # history chains so cross-block repeats are still compressed; only
    # when no sampled position matches is the block safely emitted raw.
    private def history_match_probe?(chunk_start : Int32, chunk_end : Int32) : Bool
      depth = chain_depth
      pos = chunk_start
      last = chunk_end - 3
      while pos <= last
        if @head[hash3_at(pos)] > 0
          candidate, match_len = find_match(pos, chunk_end, depth)
          return true if candidate >= 0 && match_len >= 5
        end
        pos += HISTORY_PROBE_STRIDE
      end
      false
    end

    # Chooses the offset value to emit for a match at *offset* with
    # *literals_length* literals, given the decoder's current repeat
    # offsets {r1, r2, r3}. This is the inverse of the decoder's
    # resolution (see `Decoder#resolve_offset`): when one of the
    # repeat codes 1..3 would resolve to exactly *offset*, that code
    # is emitted instead of the explicit offset (`offset + 3`). The
    # literals-length-zero rules differ: code 1 selects r2, code 2
    # selects r3, and code 3 selects `r1 - 1` (only valid when
    # `r1 > 1`, so it can never match a real offset of 0).
    private def offset_value_for(offset : Int32, literals_length : Int32,
                                 r1 : Int32, r2 : Int32, r3 : Int32) : Int32
      if literals_length == 0
        return 1 if offset == r2
        return 2 if offset == r3
        return 3 if r1 > 1 && offset == r1 - 1
      else
        return 1 if offset == r1
        return 2 if offset == r2
        return 3 if offset == r3
      end
      offset + 3
    end

    # Repeat offsets after emitting *offset_value*, mirroring the
    # decoder's canonical update exactly (explicit values and the
    # literals-length-zero code 3 shift in the resolved offset;
    # repeat codes 1 and 2 rotate the existing slots).
    private def updated_repeats(offset_value : Int32, literals_length : Int32,
                                r1 : Int32, r2 : Int32, r3 : Int32) : {Int32, Int32, Int32}
      return {offset_value - 3, r1, r2} if offset_value > 3
      if literals_length == 0
        case offset_value
        when 1 then {r2, r1, r3}
        when 2 then {r3, r1, r2}
        else        {r1 - 1, r1, r2}
        end
      else
        case offset_value
        when 1 then {r1, r2, r3}
        when 2 then {r2, r1, r3}
        else        {r3, r1, r2}
        end
      end
    end

    private def find_match(pos : Int32, chunk_end : Int32, depth : Int32) : {Int32, Int32} # ameba:disable Metrics/CyclomaticComplexity
      h = hash3_at(pos)
      head_val = @head[h]
      candidate = head_val > 0 ? head_val - 1 : -1
      best_pos = -1
      best_len = 2
      max_len = Math.min(chunk_end - pos, MAX_MATCH_LENGTH)
      accept_limit = Math.min(max_len, match_accept_length)
      steps = 0
      max_offset = effective_max_offset
      ring = @data_ring.to_unsafe
      ring_cap = @data_ring.size
      data_mask = @data_mask
      prev = @prev.to_unsafe
      chain_mask = @chain_mask
      ring_size = chain_mask + 1
      pos_b0 = ring[pos & data_mask]
      pos_b1 = ring[(pos + 1) & data_mask]
      pos_b2 = ring[(pos + 2) & data_mask]
      while candidate >= 0 && steps < depth
        offset = pos - candidate
        break unless offset_within_window?(offset, max_offset)
        if offset > 0 &&
           ring[candidate & data_mask] == pos_b0 &&
           ring[(candidate + 1) & data_mask] == pos_b1 &&
           ring[(candidate + 2) & data_mask] == pos_b2
          len = extend_match_ring(ring, data_mask, ring_cap, candidate, pos, 3, max_len)
          if len > best_len
            best_len = len
            best_pos = candidate
            break if best_len >= accept_limit
          end
        end
        # At offset == ring_size (power-of-two window) the candidate's
        # link slot aliases the current/future position's slot; check
        # the candidate, then stop instead of following an aliased or
        # self link (older positions are out of window anyway).
        break if offset >= ring_size
        link = prev[candidate & chain_mask]
        candidate = link > 0 ? link - 1 : -1
        steps += 1
      end
      {best_pos, best_len}
    end

    # Ring-aware match extension. The ring wraps at most once per side for
    # any single match; each contiguous segment still uses word-at-a-time
    # comparison. Byte equality is identical to the linear implementation.
    private def extend_match_ring(data : Pointer(UInt8), mask : Int32, cap : Int32,
                                  candidate : Int32, pos : Int32,
                                  start : Int32, max_len : Int32) : Int32
      len = start
      while len < max_len
        c_off = (candidate + len) & mask
        p_off = (pos + len) & mask
        seg = cap - c_off
        p_seg = cap - p_off
        seg = p_seg if p_seg < seg
        remain = max_len - len
        seg = remain if remain < seg
        c_ptr = data + c_off
        p_ptr = data + p_off
        j = 0
        while j + 8 <= seg
          diff = (c_ptr + j).as(UInt64*)[0] ^ (p_ptr + j).as(UInt64*)[0]
          if diff != 0
            return len + j + (diff.trailing_zeros_count >> 3)
          end
          j += 8
        end
        while j < seg
          return len + j if c_ptr[j] != p_ptr[j]
          j += 1
        end
        len += seg
      end
      len
    end

    @[AlwaysInline]
    private def hash3_at(pos : Int32) : Int32
      mask = @data_mask
      ptr = @data_ring.to_unsafe
      key = ptr[pos & mask].to_u32 |
            (ptr[(pos + 1) & mask].to_u32 << 8) |
            (ptr[(pos + 2) & mask].to_u32 << 16)
      ((key &* 0x9E3779B1_u32) >> (32 - HASH_LOG)).to_i32
    end

    @[AlwaysInline]
    private def ll_code_for(length : Int32) : {Int32, Int32, Int32}
      if length < CODE_SMALL_LIMIT
        v = LL_PACKED.to_unsafe[length]
        {(v & 0xFF).to_i32, ((v >> 8) & 0xFF).to_i32, length - (v >> 16).to_i32}
      else
        code = binary_code(LL_BASE, length)
        {code, LL_BITS[code], length - LL_BASE[code]}
      end
    end

    @[AlwaysInline]
    private def ml_code_for(length : Int32) : {Int32, Int32, Int32}
      if length < CODE_SMALL_LIMIT
        v = ML_PACKED.to_unsafe[length]
        {(v & 0xFF).to_i32, ((v >> 8) & 0xFF).to_i32, length - (v >> 16).to_i32}
      else
        code = binary_code(ML_BASE, length)
        {code, ML_BITS[code], length - ML_BASE[code]}
      end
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

    private def of_code_for(offset_value : Int32) : {Int32, Int32, Int32}
      code = offset_value.bit_length - 1
      {code, code, offset_value - (1 << code)}
    end

    private def build_compressed_block(literals : Bytes, sequences : Array(Sequence),
                                       tables : SequencesState,
                                       chunk_size : Int32) : {Bytes?, {Int32, Int32, Int32}, SequencesState}
      n = sequences.size
      return {nil, @repeat_offsets, tables} if n == 0

      ll_s = @ll_scratch
      of_s = @of_scratch
      ml_s = @ml_scratch
      ll_s.ensure(n, 36)
      of_s.ensure(n, 32)
      ml_s.ensure(n, 53)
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
      r1, r2, r3 = @repeat_offsets
      extras_bits = 0
      seq_ptr = sequences.to_unsafe
      i = 0
      while i < n
        seq = seq_ptr[i]
        ll_len = seq.literals_length
        ll_code, ll_bits, ll_extra = ll_code_for(ll_len)
        ml_code, ml_bits, ml_extra = ml_code_for(seq.match_length)
        offset_value = if @standalone_blocks
                         seq.offset + 3
                       else
                         resolved = offset_value_for(seq.offset, ll_len, r1, r2, r3)
                         r1, r2, r3 = updated_repeats(resolved, ll_len, r1, r2, r3)
                         resolved
                       end
        of_code, of_bits, of_extra = of_code_for(offset_value)
        extras_bits += ll_bits + ml_bits + of_bits
        ll_codes_ptr[i] = ll_code
        ll_freq_ptr[ll_code] = ll_freq_ptr[ll_code] + 1
        ll_xtra_ptr[i] = ll_extra | (ll_bits << 24)
        ml_codes_ptr[i] = ml_code
        ml_freq_ptr[ml_code] = ml_freq_ptr[ml_code] + 1
        ml_xtra_ptr[i] = ml_extra | (ml_bits << 24)
        of_codes_ptr[i] = of_code
        of_freq_ptr[of_code] = of_freq_ptr[of_code] + 1
        of_xtra_ptr[i] = of_extra | (of_bits << 24)
        i += 1
      end
      io = @block_build_io
      io.clear
      write_best_literals_section(io, literals)
      # Lower bound on the sequences section: verbatim extra bits plus a
      # conservative floor for FSE state/update bits and headers. When
      # even that floor cannot beat the raw block, skip entropy coding
      # entirely (the caller emits raw).
      floor = io.bytesize + ((extras_bits + 7) >> 3) + (n * 3) // 2 + 32
      return {nil, @repeat_offsets, tables} if floor >= chunk_size
      ll_plan = FSE.plan_encoding(Slice.new(ll_codes_ptr, n), 35, 9,
        FSE::DecodeTable.predefined_literals_length, tables.ll_table, ll_s.updates, ll_s.freq)
      of_plan = FSE.plan_encoding(Slice.new(of_codes_ptr, n), 31, 8,
        FSE::DecodeTable.predefined_offset, tables.of_table, of_s.updates, of_s.freq)
      ml_plan = FSE.plan_encoding(Slice.new(ml_codes_ptr, n), 52, 9,
        FSE::DecodeTable.predefined_match_length, tables.ml_table, ml_s.updates, ml_s.freq)
      writer = @writer
      writer.reset
      writer.reserve(n * 20 + 64)
      write_sequence_stream(writer, n, ll_s, of_s, ml_s, ll_plan, of_plan, ml_plan)
      writer.write_bits_fast(ml_plan.initial_state.to_u64, ml_plan.table.accuracy_log)
      writer.write_bits_fast(of_plan.initial_state.to_u64, of_plan.table.accuracy_log)
      writer.write_bits_fast(ll_plan.initial_state.to_u64, ll_plan.table.accuracy_log)
      bitstream = writer.finish_slice
      write_sequences_header(io, n)
      write_sequence_tables(io, ll_plan, of_plan, ml_plan)
      io.write(bitstream)
      new_tables = tables.with_tables(ll_plan.table, of_plan.table, ml_plan.table)
      # A view into the reused @block_build_io; write_block copies it
      # into pending output before the next block build clears the IO.
      if @standalone_blocks
        {io.to_slice, @repeat_offsets, SequencesState.new}
      else
        {io.to_slice, {r1, r2, r3}, new_tables}
      end
    end

    # Reverse pass emitting per-sequence extra bits and FSE state update
    # bits directly into the reused BitWriter (no intermediate ops
    # array). Mirrors the one-shot encoder's `write_sequence_stream`.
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

    # Sequences section header byte: LL mode bits [7:6], offset
    # mode [5:4], match-length mode [3:2], reserved [1:0] = 0;
    # then per type, in LL/OF/ML order: the FSE table description
    # (mode 2) or single RLE symbol byte (mode 1).
    private def write_sequence_tables(io : IO, ll_plan : FSE::EncodePlan,
                                      of_plan : FSE::EncodePlan,
                                      ml_plan : FSE::EncodePlan) : Nil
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

    private def write_best_literals_section(io : IO, literals : Bytes) : Nil
      raw_size = literals.size + raw_rle_header_size(literals.size)
      rle = rle_literals_section(literals)
      best_size = raw_size
      best_size = rle.size if rle && rle.size < best_size
      if write_huffman_literals_section(io, literals, best_size)
        return
      end
      if rle && rle.size < raw_size
        io.write(rle)
      else
        write_raw_rle_literals_header(io, 0_u8, literals.size)
        io.write(literals) unless literals.empty?
      end
      nil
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
      io = IO::Memory.new(4)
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

    # Writes the Huffman literal section directly into *io* when it
    # beats *best_size*, returning whether it was written (no
    # intermediate candidate buffer / copy).
    private def write_huffman_literals_section(io : IO, literals : Bytes, best_size : Int32) : Bool
      table = Huffman::EncodeTable.build(literals, best_size)
      return false unless table
      tree = table.tree_description
      if literals.size <= HUFFMAN_SINGLE_MAX
        write_huffman_single_literals_section(io, literals, table, tree, best_size)
      else
        write_huffman_four_stream_literals_section(io, literals, table, tree, best_size)
      end
    end

    private def write_huffman_single_literals_section(io : IO, literals : Bytes, table : Huffman::EncodeTable,
                                                      tree : Bytes, best_size : Int32) : Bool
      regen = literals.size
      stream_size = table.stream_size(literals)
      comp = tree.size + stream_size
      return false if comp > HUFFMAN_SINGLE_MAX
      return false if 3 + comp >= best_size
      stream = table.encode_stream(literals, stream_size)
      value = 2_u32 | (regen.to_u32 << 4) | (comp.to_u32 << 14)
      Zstd.write_u24_le(io, value)
      io.write(tree)
      io.write(stream)
      true
    end

    private def write_huffman_four_stream_literals_section(io : IO, literals : Bytes, table : Huffman::EncodeTable,
                                                           tree : Bytes, best_size : Int32) : Bool
      regen = literals.size
      segment = (regen + 3) // 4
      last_segment = regen - 3 * segment
      size0 = table.stream_size(literals[0, segment])
      size1 = table.stream_size(literals[segment, segment])
      size2 = table.stream_size(literals[2 * segment, segment])
      size3 = table.stream_size(literals[3 * segment, last_segment])
      largest = Math.max(Math.max(size0, size1), Math.max(size2, size3))
      return false if largest > 0xFFFF
      comp = tree.size + 6 + size0 + size1 + size2 + size3
      header_size = if regen <= HUFFMAN_FOUR_SMALL_MAX && comp <= HUFFMAN_FOUR_SMALL_MAX
                      4
                    elsif regen <= HUFFMAN_FOUR_LARGE_MAX && comp <= HUFFMAN_FOUR_LARGE_MAX
                      5
                    else
                      return false
                    end
      return false if header_size + comp >= best_size
      streams = [
        table.encode_stream(literals[0, segment], size0),
        table.encode_stream(literals[segment, segment], size1),
        table.encode_stream(literals[2 * segment, segment], size2),
        table.encode_stream(literals[3 * segment, last_segment], size3),
      ]
      if header_size == 4
        value = 2_u32 | (2_u32 << 2) | (regen.to_u32 << 4) | (comp.to_u32 << 18)
        Zstd.write_u32_le(io, value)
      else
        value = 2_u64 | (3_u64 << 2) | (regen.to_u64 << 4) | (comp.to_u64 << 22)
        Zstd.write_u32_le(io, (value & 0xFFFF_FFFF_u64).to_u32)
        io.write_byte(((value >> 32) & 0xFF_u64).to_u8)
      end
      io.write(tree)
      3.times { |k| Zstd.write_u16_le(io, streams[k].size.to_u16) }
      streams.each { |stream| io.write(stream) }
      true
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
