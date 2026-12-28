require "./errors"
require "./streaming_status"
require "./constants"
require "./binary"
require "./xxhash64"
require "./bitstream"
require "./fse"
require "./huffman"
require "./frame_header"

module Zstd
  # Incremental, bounded-memory streaming decompressor.
  #
  # A `StreamingDecoder` accepts compressed bytes in arbitrary chunks --
  # every chunk boundary may fall inside a frame header, a block header,
  # a literals section, an entropy table header, a bitstream, or the
  # trailing checksum -- and produces decompressed bytes incrementally
  # into caller-provided buffers of any size.
  #
  # Typical push/pull usage:
  #
  # ```
  # decoder = Zstd::StreamingDecoder.new
  # out = Bytes.new(64)
  # result = decoder.feed(chunk, out)       # consume chunk, fill `out`
  # raise "bad" if result.status.output_full?
  # out = out[0, result.output_produced]
  # result = decoder.finish(Bytes.new(64))  # => Result (raises if truncated)
  # ```
  #
  # `feed` reports how many input bytes it consumed from the slice it was
  # given (bytes copied into the internal bounded buffers count as
  # consumed; any unconsumed tail must be presented again). When the
  # output buffer fills, the status is `Status::OutputFull` and the caller
  # should call `feed` with an empty input slice (or `next_output`) to
  # drain more output. `Status::NeedsInput` means all produced output was
  # drained and more compressed bytes are required. `Status::FrameComplete`
  # means a standard frame just completed cleanly at a frame boundary.
  # `Status::OpenEnded` is returned only by `end_input`/`close` when an
  # unterminated frame ends at a flushed block boundary.
  # Malformed input raises `CorruptionError`, `UnsupportedError`, or
  # `LimitError` instead of returning a status.
  #
  # Concatenated standard frames and skippable frames in one stream are
  # decoded in order; state (history window, repeat offsets, entropy
  # tables, checksum) is retained across blocks of a frame and reset at
  # each standard frame boundary, exactly as in `Decoder`.
  #
  # Header parsing is resumable field by field: after the 4-byte magic,
  # the frame header descriptor, window descriptor, dictionary id, and
  # frame content size are buffered only until the current field is
  # complete (at most 18 bytes total), and block headers (3 bytes),
  # the content checksum (4 bytes), and skippable frame size/payload
  # similarly resume at the exact byte where input ran out. Feeding
  # one byte at a time therefore parses headers identically to feeding
  # a whole frame.
  #
  # Once a complete frame header has been parsed and until its frame
  # completes, `frame_header`/`frame_info` expose its fields (window
  # size, frame content size, checksum flag, dictionary id,
  # single-segment flag, descriptor, header size, and the content-size
  # and dictionary-id field-size flags); they are `nil` before the
  # header completes, between frames, and after the frame completes.
  # `parser_state` reports the incremental parser state, and
  # `current_block_last?`/`current_block_type`/`current_block_size`
  # expose the most recently parsed block header (`nil` until the
  # current block's header has been fully parsed). Malformed headers
  # raise the same errors as the complete-frame `Decoder`: reserved
  # descriptor bits, invalid magic, and reserved block type 3 raise
  # `CorruptionError` as soon as the offending field is complete;
  # oversized window sizes raise `LimitError`, and a nonzero
  # dictionary id raises when the frame header completes:
  # `UnsupportedError` when no dictionary was supplied, or
  # `CorruptionError` when the supplied dictionary is raw or is a
  # formatted dictionary with a different id.
  #
  # Memory is bounded: at most one compressed block payload (<= 128 KiB),
  # one decoded block of pending output (<= 128 KiB), the caller-supplied
  # chunk currently being consumed, and a sliding history window capped
  # by the frame window size and `max_window_size`. A whole frame is
  # never buffered.
  #
  # History/window handling (issue #10): each frame's decoded bytes are
  # written to the caller's output buffer as soon as their block is
  # decoded; completed blocks are additionally appended to a circular
  # history ring in `FrameState` that retains only the last
  # `window_size` bytes for back-references. Eviction advances the ring
  # start in constant time and growth doubles the backing store
  # (amortized), so block boundaries copy only the new block's bytes
  # rather than the whole window (issue #52). `frame_decoded` keeps
  # running byte counts for frame-content-size validation independently
  # of the retained history, so a frame many times larger than its
  # window streams in bounded memory. The retained-history size is
  # observable via `history_size` (alias `buffered_history_size`); it
  # never exceeds the current frame's `window_size` (see
  # `current_window_size`). A frame whose window exceeds
  # `max_window_size` is rejected with `LimitError` when its header
  # completes; with no explicit limit the default cap is
  # `DEFAULT_MAX_WINDOW_SIZE` (128 MiB). Raising `max_window_size`
  # accepts larger declared windows, but history is still retained
  # only up to the declared window and only for bytes actually decoded
  # (the ring backing store grows lazily with decoded bytes, no
  # pre-allocation), so a huge declared window with a small frame does
  # not allocate the window. Single-segment frames report
  # `window_size == frame_content_size`, so their history bound is the
  # content size; non-single-segment frames bound history to the
  # declared window.
  #
  # Raw-content dictionaries (issue #23): pass `dictionary:` to the
  # constructor to seed match history with raw bytes preceding every
  # frame's output (exactly as `Decoder` does). The bytes are copied
  # at construction (the caller's slice is never mutated), are not emitted,
  # counted in output/`max_size`/FCS, or checksummed, and are
  # re-seeded at each frame boundary of a concatenated stream.
  # Offsets may reference dictionary bytes, including overlapping
  # copies crossing from the dictionary into frame output. When the
  # dictionary is longer than the frame window, only its last
  # `window_size` bytes are kept in the bounded sliding history, but
  # while decoded output has not surpassed the window the whole
  # dictionary remains addressable by offset (RFC 8878 section 5) --
  # the full dictionary is retained for that early phase and dropped
  # conceptually once decoded output surpasses the window, after
  # which dictionary-only offsets raise `CorruptionError`. A frame
  # whose match offset exceeds dictionary + decoded output raises
  # `CorruptionError` naming the missing/wrong dictionary; with no
  # dictionary configured the classic bounds apply unchanged.
  # Formatted dictionaries (issue #24) are parsed by `Dictionary`:
  # their content seeds history, their entropy tables seed the
  # initial Huffman/FSE state, and their repeat offsets seed the
  # repeat slots, re-initialized at every frame boundary. A frame
  # declaring a nonzero dictionary id requires a formatted
  # dictionary with that id: no supplied dictionary raises
  # `UnsupportedError`, while a supplied raw or wrong-id formatted
  # dictionary raises `CorruptionError`; absent/zero frame ids
  # accept any supplied dictionary.
  #
  # Checksum and frame-content-size verification (issue #13): when a
  # frame's header sets the checksum flag, a fresh `XXH64::State` is
  # created for that frame and updated incrementally with every
  # decoded byte (raw/RLE blocks, compressed-block literals, and
  # match copies alike), so the state at frame end equals the
  # one-shot `XXH64.digest` of the frame's decoded content regardless
  # of input/output chunking. The 4-byte content checksum following
  # the final block is compared against the low 32 bits of that
  # digest; a mismatch raises `CorruptionError`, unless the decoder
  # was created with `verify_checksum: false`, in which case the
  # checksum bytes are still consumed identically and the decoded
  # output is unchanged. Frames without the checksum flag carry no
  # checksum state and verify nothing. The running decoded byte
  # count (`current_frame_decoded`) is compared against the declared
  # frame content size when present: decoding beyond it raises
  # `CorruptionError` immediately, and a complete frame whose count
  # differs from it is rejected in `finish_frame` (also independent
  # of `verify_checksum`). All of this state -- checksum, decoded
  # count, history, repeat offsets -- lives in a per-frame
  # `FrameState` created in `start_frame` and discarded in
  # `finish_frame`, so concatenated frames (with any mix of checksum
  # flags and content sizes) verify independently. Open
  # (unterminated) frames accepted by `end_input`/`close` carry no
  # final block, so neither a checksum nor FCS equality is required
  # for them (see `end_input`); actual output is still capped
  # incrementally against `max_size`, and a declared FCS above the
  # remaining budget is only rejected once a final block completes the
  # frame. Declared frame content sizes are accepted across the full
  # `UInt64` range (unlike the one-shot `Decoder`, whose returned
  # `Bytes` require `Int32`-sized frames); actual decoded output is
  # accounted in checked `UInt64` arithmetic against the declared FCS,
  # `max_size`, and the block maximum.
  #
  # For ergonomic one-shot streaming of a chunk, see `decompress_chunk`.
  #
  # Some streaming senders (e.g. openrsync's encoder) never end a frame:
  # they flush blocks with `Last_Block = 0` and simply stop. `finish`
  # still rejects such an open stream as truncated, but `end_input` /
  # `close` accept it when input ends exactly at a flushed block
  # boundary -- see `end_input` for the accepted/rejected states.
  class StreamingDecoder
    # Outcome of a `feed`/`next_output`/`finish`/`end_input` call.
    #
    # See `Zstd::StreamingResult` for the unified predicate vocabulary
    # shared with `StreamingEncoder::Result`. Every status is paired with
    # `input_consumed` / `output_produced` counts on `Result`; errors
    # raise `Zstd::Error` subclasses instead of returning a status.
    enum Status
      # All produced output was drained; more compressed input is needed
      # (the drained/rest state). Alias: `NeedMoreInput`.
      NeedsInput
      # `NeedMoreInput` alias (the `StreamingEncoder::Status` name).
      # `NeedMoreInput == NeedsInput`.
      NeedMoreInput = NeedsInput
      # The output buffer filled while decoded output remains. Call again
      # (with empty input) to continue emitting output.
      # Alias: `NeedMoreOutput`.
      OutputFull
      # `NeedMoreOutput` alias (the `StreamingEncoder::Status` name).
      # `NeedMoreOutput == OutputFull`.
      NeedMoreOutput = OutputFull
      # A standard frame completed and the decoder sits at a clean frame
      # boundary with no pending output.
      FrameComplete
      # `end_input` accepted an open (unterminated) frame at a flushed
      # block boundary (`Last_Block = 0`): all complete blocks were
      # decoded, but no final block, content checksum, or complete
      # frame content size was present (or required). Only returned by
      # `end_input`/`close`, never by `feed`/`next_output`/`finish`.
      OpenEnded
    end

    # Result of a streaming call: input consumed from the caller's slice,
    # output bytes written into the caller's buffer, and the status.
    # Includes `Zstd::StreamingResult` (uniform `bytes_consumed` /
    # `bytes_produced`, `need_more_input?`/`need_more_output?`,
    # `operation_complete?`/`drained?`, `terminal?`, plus the
    # always-false `flush_complete?`/`closed?` for generic code).
    struct Result
      include Zstd::StreamingResult
      getter input_consumed : Int32
      getter output_produced : Int32
      getter status : Status

      def initialize(@input_consumed : Int32, @output_produced : Int32,
                     @status : Status)
      end

      # Bytes written into the caller's output buffer (uniform
      # `StreamingResult` name; equals `output_produced`).
      def bytes_produced : Int32
        @output_produced
      end

      # Uniform `StreamingResult` name for `NeedsInput`.
      def need_more_input? : Bool
        @status.needs_input?
      end

      # Uniform `StreamingResult` name for `OutputFull`: the output
      # cap filled while decoded output remains pending.
      def need_more_output? : Bool
        @status.output_full?
      end

      # True when `status` is `NeedsInput`.
      def needs_input? : Bool
        @status.needs_input?
      end

      # True when `status` is `OutputFull`.
      def output_full? : Bool
        @status.output_full?
      end

      # True when `status` is `FrameComplete`.
      def frame_complete? : Bool
        @status.frame_complete?
      end

      # True when `status` is `OpenEnded`: `end_input` accepted the
      # stream at a flushed block boundary with no final block.
      def open_ended? : Bool
        @status.open_ended?
      end

      # The decoder has no flush operation; always false. Present so
      # generic `StreamingResult` code driving both directions can call
      # it unconditionally (the decoder's flushed-boundary terminal
      # state is `open_ended?`).
      def flush_complete? : Bool
        false
      end

      # The decoder is not sealed by `close`/`abandon` in the encoder
      # sense; always false. Its terminal states are `frame_complete?`
      # and `open_ended?` (via `finish`/`end_input`).
      def closed? : Bool
        false
      end
    end

    # Public view of the incremental parser state, mirroring the
    # internal resumable state machine. `FrameMagic` is the clean
    # frame-boundary state.
    enum ParserState
      FrameMagic
      FrameHeader
      SkippableSize
      SkippablePayload
      BlockHeader
      BlockPayload
      Checksum
      FrameDone
    end

    # Snapshot of the current standard frame's header fields, as
    # parsed incrementally by `StreamingDecoder`. Returned by
    # `StreamingDecoder#frame_info` while a frame is in progress.
    struct FrameInfo
      getter window_size : UInt64
      getter content_size : UInt64?
      getter dictionary_id : UInt32?
      getter descriptor : UInt8
      getter header_size : Int32
      getter content_size_flag : UInt8
      getter dictionary_id_flag : UInt8
      getter? single_segment : Bool
      getter? checksum : Bool

      def initialize(@window_size : UInt64, @content_size : UInt64?,
                     @dictionary_id : UInt32?, @descriptor : UInt8,
                     @header_size : Int32, @content_size_flag : UInt8,
                     @dictionary_id_flag : UInt8,
                     @single_segment : Bool, @checksum : Bool)
      end

      def initialize(header : FrameHeader)
        @window_size = header.window_size
        @content_size = header.frame_content_size
        @dictionary_id = header.dictionary_id
        @descriptor = header.descriptor
        @header_size = header.header_size
        @content_size_flag = header.frame_content_size_flag
        @dictionary_id_flag = header.dictionary_id_flag
        @single_segment = header.single_segment?
        @checksum = header.content_checksum?
      end
    end

    LL_BASE = [0_i64, 1_i64, 2_i64, 3_i64, 4_i64, 5_i64, 6_i64, 7_i64,
               8_i64, 9_i64, 10_i64, 11_i64, 12_i64, 13_i64, 14_i64, 15_i64,
               16_i64, 18_i64, 20_i64, 22_i64, 24_i64, 28_i64, 32_i64, 40_i64,
               48_i64, 64_i64, 128_i64, 256_i64, 512_i64, 1024_i64, 2048_i64,
               4096_i64, 8192_i64, 16384_i64, 32768_i64, 65536_i64]
    LL_BITS = [0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               1, 1, 1, 1, 2, 2, 3, 3,
               4, 6, 7, 8, 9, 10, 11, 12,
               13, 14, 15, 16]
    ML_BASE = [3_i64, 4_i64, 5_i64, 6_i64, 7_i64, 8_i64, 9_i64, 10_i64,
               11_i64, 12_i64, 13_i64, 14_i64, 15_i64, 16_i64, 17_i64,
               18_i64, 19_i64, 20_i64, 21_i64, 22_i64, 23_i64, 24_i64,
               25_i64, 26_i64, 27_i64, 28_i64, 29_i64, 30_i64, 31_i64,
               32_i64, 33_i64, 34_i64, 35_i64, 37_i64, 39_i64, 41_i64,
               43_i64, 47_i64, 51_i64, 59_i64, 67_i64, 83_i64, 99_i64,
               131_i64, 259_i64, 515_i64, 1027_i64, 2051_i64, 4099_i64,
               8195_i64, 16387_i64, 32771_i64, 65539_i64]
    ML_BITS = [0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 0,
               1, 1, 1, 1, 2, 2, 3, 3,
               4, 4, 5, 7, 8, 9, 10, 11,
               12, 13, 14, 15, 16]

    private class TableCache(T)
      MAX_ENTRIES = 4

      @entries : Array({Bytes, T})

      def initialize
        @entries = Array({Bytes, T}).new(MAX_ENTRIES)
      end

      def lookup(slice : Bytes) : Tuple(T, Int32)?
        @entries.each do |(key, table)|
          next unless slice.size >= key.size
          if slice[0, key.size] == key
            return {table, key.size}
          end
        end
        nil
      end

      def store(key : Bytes, table : T) : Nil
        @entries.shift if @entries.size >= MAX_ENTRIES
        @entries << {key, table}
      end
    end

    private struct SequenceBitReader
      getter bits_remaining : Int32
      getter? overread : Bool

      @ptr : Pointer(UInt8)
      @buffer : Bytes
      @data_size : Int32

      def initialize(bitstream : Bytes, padded : Bytes)
        raise CorruptionError.new("empty bitstream") if bitstream.empty?
        last = bitstream[bitstream.size - 1]
        raise CorruptionError.new("bitstream end marker missing") if last == 0_u8
        @bits_remaining = (bitstream.size - 1) * 8 + (last.bit_length - 1)
        @data_size = bitstream.size
        padded[0, bitstream.size].copy_from(bitstream)
        @ptr = padded.to_unsafe
        @buffer = padded
        @overread = false
      end

      @[AlwaysInline]
      def read_bits_fast(count : Int32) : UInt32
        return 0_u32 if count == 0
        cursor = @bits_remaining
        if count <= cursor
          start = cursor - count
          @bits_remaining = start
          Zstd.extract_bits32_le(@ptr, start, count)
        else
          read_bits_overrun(count)
        end
      end

      @[NoInline]
      private def read_bits_overrun(count : Int32) : UInt32
        cursor = @bits_remaining
        ptr = @ptr
        available = cursor
        raw = 0_u64
        if available > 0
          bytes = (available + 7) >> 3
          k = 0
          while k < bytes && k < @data_size
            raw |= ptr[k].to_u64 << (8 * k)
            k += 1
          end
          raw &= (1_u64 << available) - 1_u64
        end
        value = (raw << (count - available)).to_u32
        @overread = true
        @bits_remaining = 0
        value
      end

      @[AlwaysInline]
      def read_initial_states(ll_log : Int32, of_log : Int32,
                              ml_log : Int32) : {Int32, Int32, Int32}
        ll_state = read_bits_fast(ll_log).to_i32
        raise CorruptionError.new("sequence bitstream overread") if overread?
        of_state = read_bits_fast(of_log).to_i32
        raise CorruptionError.new("sequence bitstream overread") if overread?
        ml_state = read_bits_fast(ml_log).to_i32
        raise CorruptionError.new("sequence bitstream overread") if overread?
        {ll_state, of_state, ml_state}
      end
    end

    # How a `drive` call treats end-of-buffered-input: keep streaming,
    # strict `finish` (complete frames only), or open `end_input`
    # (complete frames or a flushed block boundary).
    private enum Mode
      Continue
      Strict
      Open
    end

    # Internal parser states of the resumable frame/block machine.
    private enum State
      FrameMagic
      FrameHeader
      SkippableSize
      SkippablePayload
      BlockHeader
      BlockPayload
      Checksum
      FrameDone
    end

    # Per-frame streaming output state (the frame-output abstraction of
    # issue #10): decoded bytes are appended to `output`, a reusable
    # block-sized buffer transferred to the pending-output queue when the
    # block finishes and then drained to the caller. Completed blocks are
    # appended into a circular history ring retaining only the last
    # `window_size` bytes, so eviction advances the ring start in constant
    # time and growth doubles the backing store (amortized) instead of
    # copying the entire window at block boundaries (issue #52).
    # `frame_decoded` counts every decoded byte of the frame (completed
    # blocks plus the current block buffer) so frame-content-size
    # validation never depends on retained history.
    private class FrameState
      getter block_max : UInt64
      getter budget : UInt64?
      getter fcs : UInt64?
      getter window_size : UInt64
      getter dictionary : Bytes?
      getter frame_decoded : UInt64
      getter checksum_state : XXH64::State?
      property huffman : Huffman::DecodeTable?
      property ll_table : FSE::DecodeTable?
      property of_table : FSE::DecodeTable?
      property ml_table : FSE::DecodeTable?
      property r1 : UInt64
      property r2 : UInt64
      property r3 : UInt64

      def initialize(@block_max : UInt64, @budget : UInt64?,
                     @fcs : UInt64?, @window_size : UInt64,
                     checksum_state : XXH64::State?,
                     dictionary : Bytes? = nil,
                     dict_tables : Dictionary? = nil)
        @checksum_state = checksum_state
        # Shared immutable dictionary bytes owned by the decoder; no
        # per-frame copy.
        @dictionary = dictionary
        @output = Bytes.empty
        @output_size = 0
        # Formatted dictionaries seed initial entropy/repeat state
        # per frame (RFC 8878 section 5); see `Decoder::FrameState`.
        @huffman = dict_tables.try(&.huffman_table)
        @ll_table = dict_tables.try(&.ll_table)
        @of_table = dict_tables.try(&.of_table)
        @ml_table = dict_tables.try(&.ml_table)
        repeats = dict_tables.try(&.repeat_offsets) || {1_u32, 4_u32, 8_u32}
        @r1 = repeats[0].to_u64
        @r2 = repeats[1].to_u64
        @r3 = repeats[2].to_u64
        # Circular history: `@history` is backing storage, `@history_start`
        # is the oldest retained byte, and `@history_count` bytes are
        # logical history (always <= @history_limit = min(window, Int32)).
        @history = Bytes.empty
        @history_start = 0
        @history_count = 0
        @history_limit = @window_size >= Int32::MAX.to_u64 ? Int32::MAX : @window_size.to_i32
        seed = self.class.bounded_dictionary_tail(dictionary, @window_size)
        history_append(seed.to_unsafe, seed.size) unless seed.empty?
        @frame_decoded = 0_u64
        @block_start = 0_u64
      end

      def self.bounded_dictionary_tail(dictionary : Bytes?, window_size : UInt64) : Bytes
        return Bytes.empty unless dictionary
        return Bytes.empty if dictionary.empty?
        tail_size = window_size >= dictionary.size.to_u64 ? dictionary.size : window_size.to_i32
        return Bytes.empty if tail_size <= 0
        dictionary[dictionary.size - tail_size, tail_size]
      end

      def dictionary? : Bool
        dict = @dictionary
        !dict.nil? && !dict.empty?
      end

      def dictionary_history_size : UInt64
        dict = @dictionary
        dict ? dict.size.to_u64 : 0_u64
      end

      # Bytes a match at the current position may reference:
      # dictionary + decoded-in-frame (completed blocks + current).
      def available_history_size : UInt64
        dictionary_history_size + decoded_in_frame
      end

      # Contiguous bytes decoded for the current block so far.
      def output : Bytes
        @output[0, @output_size]
      end

      # Bytes currently retained in the sliding history window (<= the
      # frame `window_size`).
      def history_size : Int32
        @history_count
      end

      # Drop all retained history (frame completed or abandoned).
      def discard_history : Nil
        @history = Bytes.empty
        @history_start = 0
        @history_count = 0
        nil
      end

      # Bytes decoded so far in this frame, including the current block.
      def decoded_in_frame : UInt64
        @frame_decoded + @output_size.to_u64
      end

      def start_block : Nil
        @block_start = @frame_decoded
      end

      # Reserve block output capacity before decoding, avoiding repeated
      # reallocation as the block's literals/matches are appended. The
      # backing buffer is recycled between blocks by `take_block_output`.
      def reserve_output(capacity : Int32) : Nil
        ensure_output_capacity(capacity)
      end

      # Hand the finished block's bytes to the caller queue and recycle
      # the previous pending buffer for the next block. The block's bytes
      # are appended into the circular history ring (constant-time ring
      # advance when full, amortized growth until then), so the retained
      # history observed between blocks -- exactly what
      # `StreamingDecoder#history_size` reports -- is always <=
      # `window_size`.
      def take_block_output(reuse : Bytes) : {Bytes, Int32}
        done = @output
        size = @output_size
        @frame_decoded += size.to_u64
        history_append(done.to_unsafe, size)
        @output = reuse
        @output_size = 0
        {done, size}
      end

      # Deferred header check: a declared frame content size larger than
      # the remaining `max_size` budget is only an error once the frame is
      # known to be complete (its final block arrived or strict
      # completion is validated). Open prefixes may declare any FCS while
      # actual decoded output stays within budget.
      def check_declared_fcs_budget : Nil
        if frame_size = @fcs
          if limit = @budget
            if frame_size > limit
              raise LimitError.new(
                "frame content size #{frame_size} exceeds max_size")
            end
          end
        end
      end

      def check_additional(additional : UInt64) : Nil
        current = decoded_in_frame
        new_frame_size = current + additional
        # Checked UInt64 addition: guards against wrap-around for a
        # frame near UInt64::MAX without narrowing wire-level FCS values
        # above Int64::MAX to a signed type.
        if new_frame_size < current
          raise CorruptionError.new(
            "decoded data exceeds frame content size")
        end
        if frame_size = @fcs
          if new_frame_size > frame_size
            raise CorruptionError.new(
              "decoded data exceeds frame content size")
          end
        end
        if limit = @budget
          if new_frame_size > limit
            raise LimitError.new("decompressed size exceeds max_size")
          end
        end
        new_block_size = new_frame_size - @block_start
        if new_block_size > @block_max
          raise CorruptionError.new(
            "block decompressed size exceeds block maximum")
        end
      end

      def append_slice(bytes : Bytes) : Nil
        append_slice(bytes.to_unsafe, bytes.size)
      end

      def append_slice(src : Pointer(UInt8), n : Int32) : Nil
        return if n <= 0
        check_additional(n.to_u64)
        ensure_output_capacity(@output_size + n)
        copy_bytes(@output.to_unsafe + @output_size, src, n)
        @output_size += n
      end

      def append_fill(byte : UInt8, count : Int32) : Nil
        check_additional(count.to_u64)
        return if count <= 0
        ensure_output_capacity(@output_size + count)
        Slice.new(@output.to_unsafe + @output_size, count).fill(byte)
        @output_size += count
      end

      def append_match(offset : Int32, length : Int32) : Nil
        check_additional(length.to_u64)
        return if length <= 0
        ensure_output_capacity(@output_size + length)
        base = @output.to_unsafe
        out_size = @output_size
        if offset > out_size
          # The match starts in history from before this block and may
          # cross into the current block's output.
          prefix = Math.min(length, offset - out_size)
          copy_history_prefix(base + out_size, prefix, offset - out_size,
            offset)
          remaining = length - prefix
          if remaining > 0
            copy_match_in_output(base + offset, base, offset, remaining)
          end
        else
          copy_match_in_output(base + out_size,
            base + (out_size - offset), offset, length)
        end
        @output_size += length
      end

      # Copy `length` bytes starting `start_distance` bytes before the end
      # of the prior-block history timeline (ring plus dictionary early
      # addressing) into `dst`, advancing toward the end of history.
      private def copy_history_prefix(dst : Pointer(UInt8), length : Int32,
                                      start_distance : Int32,
                                      match_offset : Int32) : Nil
        distance = start_distance
        remaining = length
        cursor = dst
        dict = @dictionary
        while remaining > 0
          if distance > @history_count
            unless dict
              raise CorruptionError.new(
                "match offset #{match_offset} is outside the retained window and dictionary")
            end
            virtual_position = dict.size.to_u64 + @frame_decoded
            if distance.to_u64 > virtual_position
              raise CorruptionError.new(
                "match offset #{match_offset} is outside the retained window and dictionary")
            end
            dict_index = virtual_position - distance.to_u64
            if dict_index >= dict.size.to_u64
              raise CorruptionError.new(
                "match offset #{match_offset} is outside the retained window and dictionary")
            end
            run = Math.min(remaining, distance - @history_count)
            run = Math.min(run, dict.size - dict_index.to_i32)
            if run <= 0
              raise CorruptionError.new(
                "match offset #{match_offset} is outside the retained window and dictionary")
            end
            copy_bytes(cursor, dict.to_unsafe + dict_index.to_i32, run)
            cursor += run
            distance -= run
            remaining -= run
          else
            run = Math.min(remaining, distance)
            if run <= 0
              raise CorruptionError.new(
                "match offset #{match_offset} is outside the retained window and dictionary")
            end
            cap = @history.size
            index = @history_start + @history_count - distance
            index -= cap if index >= cap
            first = Math.min(run, cap - index)
            copy_bytes(cursor, @history.to_unsafe + index, first)
            cursor += first
            if first < run
              extra = run - first
              copy_bytes(cursor, @history.to_unsafe, extra)
              cursor += extra
            end
            distance -= run
            remaining -= run
          end
        end
      end

      # Copy `length` match bytes within the current block's output buffer
      # (`dst` starts `offset` bytes after `src`), handling overlaps.
      private def copy_match_in_output(dst : Pointer(UInt8), src : Pointer(UInt8),
                                       offset : Int32, length : Int32) : Nil
        return if length <= 0
        if offset >= length
          copy_bytes(dst, src, length)
          return
        end
        if offset == 1
          Slice.new(dst, length).fill(src[0])
          return
        end
        if offset >= 8
          i = 0
          while i + 8 <= length
            (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
            i += 8
          end
          while i < length
            dst[i] = src[i]
            i += 1
          end
          return
        end
        i = 0
        while i < length
          dst[i] = src[i]
          i += 1
        end
      end

      private def ensure_output_capacity(needed : Int32) : Nil
        return if @output.size >= needed
        cap = @output.size.to_i64
        new_cap = cap == 0 ? 256_i64 : cap
        while new_cap < needed
          new_cap *= 2
        end
        buf = allocate_bytes(new_cap.to_i32)
        copy_bytes(buf.to_unsafe, @output.to_unsafe, @output_size) if @output_size > 0
        @output = buf
      end

      private def ensure_history_capacity(needed : Int32) : Nil
        return if @history.size >= needed
        limit = @history_limit
        return if limit <= 0
        cap = @history.size.to_i64
        new_cap = if cap == 0
                    Math.min(Math.max(needed, 256).to_i64, limit.to_i64)
                  else
                    cap
                  end
        while new_cap < needed
          new_cap *= 2
        end
        new_cap = limit.to_i64 if new_cap > limit.to_i64
        new_cap = needed.to_i64 if new_cap < needed
        buf = allocate_bytes(new_cap.to_i32)
        if @history_count > 0
          old_cap = @history.size
          first = Math.min(@history_count, old_cap - @history_start)
          copy_bytes(buf.to_unsafe, @history.to_unsafe + @history_start, first) if first > 0
          rest = @history_count - first
          copy_bytes(buf.to_unsafe + first, @history.to_unsafe, rest) if rest > 0
        end
        @history = buf
        @history_start = 0
      end

      # Append `n` decoded bytes (a completed block or dictionary seed) to
      # the circular history, retaining the last `@history_limit` bytes.
      private def history_append(src : Pointer(UInt8), n : Int32) : Nil
        return if n <= 0
        limit = @history_limit
        return if limit <= 0
        if n >= limit
          ensure_history_capacity(limit)
          copy_bytes(@history.to_unsafe, src + (n - limit), limit)
          @history_start = 0
          @history_count = limit
          return
        end
        needed = @history_count + n
        needed = limit if needed > limit
        ensure_history_capacity(needed)
        cap = @history.size
        excess = @history_count + n - limit
        if excess > 0
          @history_start += excess
          @history_start -= cap if @history_start >= cap
          @history_count -= excess
        end
        write_pos = @history_start + @history_count
        write_pos -= cap if write_pos >= cap
        first = Math.min(n, cap - write_pos)
        copy_bytes(@history.to_unsafe + write_pos, src, first)
        if first < n
          copy_bytes(@history.to_unsafe, src + first, n - first)
        end
        @history_count += n
        nil
      end

      private def allocate_bytes(size : Int32) : Bytes
        return Bytes.empty if size <= 0
        Slice(UInt8).new(GC.malloc_atomic(size.to_u64).as(UInt8*), size)
      end

      private def copy_bytes(dst : Pointer(UInt8), src : Pointer(UInt8),
                             n : Int32) : Nil
        return if n <= 0
        i = 0
        while i + 8 <= n
          (dst + i).as(UInt64*)[0] = (src + i).as(UInt64*)[0]
          i += 8
        end
        if i + 4 <= n
          (dst + i).as(UInt32*)[0] = (src + i).as(UInt32*)[0]
          i += 4
        end
        if i + 2 <= n
          (dst + i).as(UInt16*)[0] = (src + i).as(UInt16*)[0]
          i += 2
        end
        dst[i] = src[i] if i < n
      end
    end

    # Step outcomes for the incremental parser.
    private enum Step
      Progress
      NeedInput
      FrameCompleted
    end

    getter max_size : Int32?
    getter max_window_size : UInt64
    getter? verify_checksum : Bool
    # Dictionary content bytes configured for this decoder, if any
    # (raw content for formatted dictionaries; copied at construction;
    # the caller's slice is never mutated).
    # Dictionary bytes are history preceding every frame's output and
    # are re-seeded at each frame boundary; they are not emitted,
    # counted in output sizes, checksummed, or counted against
    # `max_size`. See the class docs for the full window semantics.
    getter dictionary : Bytes?
    # Parsed form of `dictionary` (raw or formatted), or nil when no
    # dictionary is configured. See `Dictionary`.
    getter parsed_dictionary : Dictionary?
    # Total decoded bytes emitted (queued or written) across all frames
    # of this stream, including bytes still pending delivery.
    getter total_produced : UInt64
    # Number of frames fully processed (standard and skippable).
    getter frames_completed : Int32

    @frame : FrameState?
    @predefined_ll : FSE::DecodeTable?
    @predefined_of : FSE::DecodeTable?
    @predefined_ml : FSE::DecodeTable?
    @bitstream_scratch : Bytes
    @chunk_scratch : Bytes
    @table_symbols_buf : Slice(Int32)
    @table_next_buf : Slice(Int32)
    @ll_cache : TableCache(FSE::DecodeTable)
    @of_cache : TableCache(FSE::DecodeTable)
    @ml_cache : TableCache(FSE::DecodeTable)
    @huffman_cache : TableCache(Huffman::DecodeTable)
    @literals_scratch : Bytes
    @state : State
    @input_buffer : Bytes
    @input_size : Int32
    @input_offset : Int32
    @pending : Bytes
    @pending_size : Int32
    @pending_offset : Int32
    @frame_header : FrameHeader?
    @block_last : Bool
    @block_type : UInt8
    @block_size : UInt64
    @current_block_ready : Bool
    @skippable_remaining : UInt64
    @total_produced : UInt64
    @total_before_frame : UInt64
    @frames_completed : Int32
    @finished : Bool
    @open_ended : Bool
    @last_block_non_final : Bool
    # Set when a standard frame completes and stays set until a Result has
    # reported `Status::FrameComplete` after all of that frame's output was
    # drained. This lets a frame whose final block outlives the completing
    # call still surface completion on a later drain call (issue #77).
    @frame_complete_pending : Bool

    # Creates a streaming decoder.
    #
    # * `max_size` -- optional cap on total decompressed bytes across the
    #   whole stream (all frames); exceeding it raises `LimitError`.
    # * `max_window_size` -- maximum accepted frame window size;
    #   exceeding it raises `LimitError`.
    # * `verify_checksum` -- when true (default), the frame content
    #   checksum (low 32 bits of XXH64) is verified at frame end.
    # * `dictionary` -- optional raw or formatted dictionary seeding
    #   match history before every frame (see class docs).
    def initialize(@max_size : Int32? = nil,
                   @max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                   @verify_checksum : Bool = true,
                   dictionary : Bytes? = nil,
                   parsed_dictionary : Dictionary? = nil)
      @parsed_dictionary = parsed_dictionary || Dictionary.parse(dictionary)
      @dictionary = @parsed_dictionary.try(&.content)
      if limit = @max_size
        if limit < 0
          raise LimitError.new("max_size must not be negative")
        end
      end
      @predefined_ll = nil
      @predefined_of = nil
      @predefined_ml = nil
      @bitstream_scratch = Bytes.empty
      @chunk_scratch = Bytes.empty
      @table_symbols_buf = Slice(Int32).empty
      @table_next_buf = Slice(Int32).empty
      @ll_cache = TableCache(FSE::DecodeTable).new
      @of_cache = TableCache(FSE::DecodeTable).new
      @ml_cache = TableCache(FSE::DecodeTable).new
      @huffman_cache = TableCache(Huffman::DecodeTable).new
      @literals_scratch = Bytes.empty
      @state = State::FrameMagic
      @input_buffer = Bytes.empty
      @input_size = 0
      @input_offset = 0
      @pending = Bytes.empty
      @pending_size = 0
      @pending_offset = 0
      @frame = nil
      @frame_header = nil
      @block_last = false
      @block_type = 0_u8
      @block_size = 0_u64
      @current_block_ready = false
      @skippable_remaining = 0_u64
      @total_produced = 0_u64
      @total_before_frame = 0_u64
      @frames_completed = 0
      @finished = false
      @open_ended = false
      @last_block_non_final = false
      @frame_complete_pending = false
      reset_state
    end

    # Dictionary ID this decoder expects/supplies (0 for raw or none).
    def dictionary_id : UInt32
      parsed = @parsed_dictionary
      parsed ? parsed.id : 0_u32
    end

    # True after `finish` succeeded at a clean frame boundary, or after
    # `end_input`/`close` accepted the stream (at a complete frame
    # boundary or as an open stream ended at a flushed block
    # boundary). Distinguish the two with `open_ended?` / the returned
    # `Result#status`. `reset` clears it for reuse.
    def finished? : Bool
      @finished
    end

    # True when `end_input`/`close` terminated this stream as open
    # (unterminated): the last decoded block had `Last_Block = 0` and
    # no final block, checksum, or complete frame followed. False
    # while streaming, after a normal `finish`, and after `reset`.
    def open_ended? : Bool
      @open_ended
    end

    # Decoded bytes produced but not yet delivered to a caller buffer.
    def pending_output_size : Int32
      @pending_size - @pending_offset
    end

    # Compressed bytes buffered internally awaiting parsing. Bounded by
    # the parser's current field/block requirement (at most one block
    # payload), never by the size of the caller's offered slice.
    def buffered_input_size : Int32
      @input_size - @input_offset
    end

    # Backing capacity of the internal compressed-input buffer, in
    # bytes. One block-sized scratch is retained between blocks/calls
    # (issue #97) so block-at-a-time input does not reallocate and
    # re-grow the buffer per block; backing above the bounded retention
    # cap is released when the buffer becomes logically empty.
    def buffered_input_capacity : Int32
      @input_buffer.size
    end

    # Number of compressed bytes the parser currently needs buffered in
    # total for the current parser state (not the remaining delta). This
    # is the single source of truth used by `top_up`: fixed-size fields
    # report their width (magic 4, skippable size 4, block header 3,
    # checksum 4), the frame header reports its descriptor/tail width,
    # block payloads report the declared payload size (1 for RLE), and
    # states that consume caller input directly report 0. Exposed so
    # callers/specs can verify parser progress consistency.
    def required_input_size : Int32
      input_requirement
    end

    private def input_requirement : Int32
      case @state
      when State::FrameMagic
        4
      when State::FrameHeader
        return 1 if buffered_input_size < 1
        frame_header_tail_size(buffered_bytes[0])
      when State::SkippableSize
        4
      when State::SkippablePayload
        0
      when State::BlockHeader
        3
      when State::BlockPayload
        if @block_type == BlockType::RLE
          1
        else
          @block_size.to_i32
        end
      when State::Checksum
        4
      else
        0
      end
    end

    # Bytes retained in the current frame's circular sliding history
    # ring for back-references (issue #10 instrumentation). This is the
    # in-memory history bound: it never exceeds the current frame's
    # `window_size` (`current_window_size`) -- completed blocks are
    # appended into a ring that evicts oldest bytes in constant time
    # without copying the window (issue #52), and the backing store
    # grows geometrically only as bytes are decoded -- and it is 0
    # between frames and after a frame completes. Prefer this over
    # `buffered_history_size` (alias).
    def history_size : Int32
      frame = @frame
      return 0 unless frame
      frame.history_size
    end

    # Alias for `history_size`: bytes retained in the current frame's
    # sliding history/window buffer. See `history_size`.
    def buffered_history_size : Int32
      history_size
    end

    # Declared window size of the frame currently being decoded, or 0
    # when no standard frame is in progress. The retained history
    # (`history_size`) never exceeds this value; the current block's
    # not-yet-complete output is buffered separately and appended to
    # the circular history ring (with eviction) when the block
    # completes. For single-segment frames this equals the frame
    # content size.
    def current_window_size : UInt64
      frame = @frame
      return 0_u64 unless frame
      frame.window_size
    end

    # Bytes decoded so far in the current frame, including the current
    # (not yet completed) block, or 0 between frames. This running
    # count backs frame-content-size validation and does not depend on
    # how much history is retained.
    def current_frame_decoded : UInt64
      frame = @frame
      return 0_u64 unless frame
      frame.decoded_in_frame
    end

    # The parsed header of the standard frame currently being decoded,
    # or `nil` before its frame header completes, between frames, and
    # after the frame completes. See `frame_info` for a snapshot
    # struct view of the same fields.
    def frame_header : FrameHeader?
      @frame_header
    end

    # Snapshot of the current frame's header fields (window size,
    # frame content size, checksum flag, dictionary id,
    # single-segment flag, descriptor, header size, and field-size
    # flags), or `nil` when no standard frame header is currently
    # complete. Updated at each concatenated frame boundary.
    def frame_info : FrameInfo?
      header = @frame_header
      return unless header
      FrameInfo.new(header)
    end

    # True while a standard frame header has been parsed and its
    # frame has not yet completed.
    def current_frame? : Bool
      !@frame_header.nil?
    end

    # Incremental parser state (magic, frame header, skippable size/
    # payload, block header/payload, checksum). `FrameMagic` means the
    # decoder sits at a clean frame boundary.
    def parser_state : ParserState
      case @state
      when State::FrameMagic       then ParserState::FrameMagic
      when State::FrameHeader      then ParserState::FrameHeader
      when State::SkippableSize    then ParserState::SkippableSize
      when State::SkippablePayload then ParserState::SkippablePayload
      when State::BlockHeader      then ParserState::BlockHeader
      when State::BlockPayload     then ParserState::BlockPayload
      when State::Checksum         then ParserState::Checksum
      else                              ParserState::FrameDone
      end
    end

    # Last-block flag of the most recently parsed block header, or
    # `nil` until the current block's header has fully arrived.
    def current_block_last? : Bool?
      return unless @current_block_ready
      @block_last
    end

    # Block type (`BlockType::RAW`/`RLE`/`COMPRESSED`) of the most
    # recently parsed block header, or `nil` until one is parsed.
    def current_block_type : UInt8?
      return unless @current_block_ready
      @block_type
    end

    # Block size of the most recently parsed block header, or `nil`
    # until one is parsed.
    def current_block_size : UInt64?
      return unless @current_block_ready
      @block_size
    end

    # Resets the decoder to its initial state so it can be reused for a
    # new stream, keeping the configured limits.
    def reset : Nil
      @predefined_ll = nil
      @predefined_of = nil
      @predefined_ml = nil
      reset_state
      nil
    end

    # Feeds a chunk of compressed input and writes any producible output
    # into `output` (which may be smaller than the decompressed data, or
    # even empty). Returns a `Result` with the number of input bytes
    # consumed from `input`, the number of output bytes written, and a
    # status. Bytes reported consumed have been copied into bounded
    # internal buffers; an unconsumed tail must be presented again.
    #
    # Repeating with an empty input slice drains pending output. Raises
    # `CorruptionError`/`UnsupportedError`/`LimitError` on malformed or
    # over-limit input, and `Error` if called after `finish`.
    def feed(input : Bytes, output : Bytes) : Result
      ensure_open
      drive(input, output, Mode::Continue)
    end

    # Like `feed`, but stops consuming input at the end of the first
    # standard frame that completes: any following frame's bytes are
    # left unconsumed in `input` (reported via `Result#input_consumed`)
    # and the result reports `Status::FrameComplete` once that frame's
    # output is drained. Used by `LibZstd::Dctx#decompress_stream` to
    # mirror `ZSTD_decompressStream`'s per-frame zero-return contract
    # (issue #78).
    def feed_one_frame(input : Bytes, output : Bytes) : Result
      ensure_open
      drive(input, output, Mode::Continue, stop_at_frame: true)
    end

    # Delivers pending output without new input. Equivalent to
    # `feed(Bytes.empty, output)`.
    def next_output(output : Bytes) : Result
      ensure_open
      drive(Bytes.empty, output, Mode::Continue)
    end

    # Signals end-of-stream: drains pending output into `output` and, once
    # the decoder sits at a clean frame boundary (no partial frame,
    # buffered bytes, or pending output), marks it finished and returns a
    # `FrameComplete` result. Raises `CorruptionError` when the stream
    # ends mid-frame (truncated input) or when no frame was ever fed.
    # Repeat with a fresh buffer while the status is `OutputFull`.
    #
    # This is the strict complete-frame validation: an open frame whose
    # last block has `Last_Block = 0` is still `CorruptionError` here.
    # Callers that must accept such flushed-but-unfinalized streams
    # (e.g. openrsync's encoder, which never sends `ZSTD_e_end`) should
    # use `end_input` instead.
    def finish(output : Bytes) : Result
      if @finished
        status = @open_ended ? Status::OpenEnded : Status::FrameComplete
        return Result.new(0, 0, status)
      end
      drive(Bytes.empty, output, Mode::Strict)
    end

    # Signals end-of-input for a possibly *open* (unterminated) stream:
    # drains pending output into `output`, then accepts end-of-input
    # when the decoder sits exactly at a flushed block boundary of an
    # otherwise-valid frame, and returns `Status::OpenEnded`. Repeat
    # with a fresh buffer while the status is `OutputFull` (the open
    # end is only accepted once no decoded output remains pending).
    #
    # Accepted at end-of-input (decoder marks `finished?` true;
    # `open_ended?` distinguishes the open case):
    #
    # * a clean frame boundary after at least one complete frame
    #   (`Status::FrameComplete`, `open_ended?` false) -- exactly the
    #   `finish` case, including checksum/FCS validation of the
    #   completed frame, which happens when its final block arrives;
    # * the `BlockHeader` state with no buffered bytes inside a frame
    #   whose last completed block had `Last_Block = 0`
    #   (`Status::OpenEnded`, `open_ended?` true): every complete
    #   block fed so far has been decoded and its output drained.
    #   This includes a header-only open frame (no block at all) and a
    #   frame whose content begins with an empty non-final block.
    #
    # Rejected with `CorruptionError` at end-of-input:
    #
    # * no input was ever fed (an empty stream is not an open frame);
    # * partial frame magic, frame header, or skippable frame;
    # * a partial block header (1-2 buffered bytes);
    # * a block payload shorter than its block header declares
    #   (including a payload whose compressed bitstream is internally
    #   truncated -- such a block is only decoded once all of its
    #   declared payload bytes have arrived, and the per-block decoder
    #   raises `CorruptionError` for malformed/incomplete bitstreams);
    # * a partial content checksum after a final block.
    #
    # Checksum and frame content size (FCS) on an open end: no final
    # block was sent, so no checksum is required even when the frame
    # header's checksum flag is set, and a declared FCS is *not*
    # enforced against the bytes decoded so far (an open frame is a
    # prefix of a frame still in progress; a truncated stream would
    # have the same shape). Actual decoded output is still capped
    # incrementally: decoding *more* than the declared FCS raises
    # `CorruptionError`, and decoding *more* than the remaining
    # `max_size` budget raises `LimitError`, as soon as it happens. A
    # declared FCS above the remaining `max_size` budget is accepted
    # for an open prefix and only raises `LimitError` once a final
    # block makes the frame complete. When a final block *is* present
    # the frame completed normally and both checksum (if flagged and
    # `verify_checksum`) and FCS are validated exactly as with `finish`.
    #
    # After successful return `feed`/`next_output` raise `Error` until
    # `reset`; `reset` clears `finished?`/`open_ended?` for reuse.
    # Calling `end_input` again once finished returns the same status
    # (`FrameComplete` or `OpenEnded`) with zero counts.
    def end_input(output : Bytes) : Result
      if @finished
        status = @open_ended ? Status::OpenEnded : Status::FrameComplete
        return Result.new(0, 0, status)
      end
      drive(Bytes.empty, output, Mode::Open)
    end

    # Alias for `end_input`, mirroring `StreamingEncoder#close`: ends
    # input at a flushed block boundary for open streams, or at a clean
    # frame boundary for complete ones. See `end_input`.
    def close(output : Bytes) : Result
      end_input(output)
    end

    # Ergonomic helper: feeds `input` (which may be a single compressed
    # chunk of any size) and returns all output it produces, looping
    # internally over bounded `max_output`-sized buffers. Input left
    # unconsumed because output was full is re-presented automatically.
    # The returned `Bytes` is caller-owned; the decoder itself never
    # retains it. Raises on malformed input, exactly like `feed`.
    def decompress_chunk(input : Bytes, max_output : Int32 = 4096) : Bytes
      if max_output <= 0
        raise ArgumentError.new("max_output must be positive")
      end
      ensure_open
      collected = IO::Memory.new
      remaining = input
      buffer = chunk_scratch(max_output)
      loop do
        result = feed(remaining, buffer)
        if result.input_consumed > 0
          remaining = remaining[result.input_consumed,
            remaining.size - result.input_consumed]
        end
        if result.output_produced > 0
          collected.write(buffer[0, result.output_produced])
        end
        case result.status
        when Status::NeedsInput
          unless remaining.empty?
            raise Error.new(
              "streaming decoder left #{remaining.size} input bytes " \
              "unconsumed in NeedsInput state")
          end
          break
        when Status::OutputFull
          next
        else # FrameComplete, continue with any remaining input
          break if remaining.empty?
          next
        end
      end
      collected.to_slice
    end

    private def chunk_scratch(size : Int32) : Bytes
      scratch = @chunk_scratch
      if scratch.size < size
        scratch = Bytes.new(size)
        @chunk_scratch = scratch
      end
      scratch[0, size]
    end

    private def reset_state : Nil
      if frame = @frame
        frame.discard_history
      end
      @state = State::FrameMagic
      @input_buffer = Bytes.empty
      @input_size = 0
      @input_offset = 0
      @pending = Bytes.empty
      @pending_size = 0
      @pending_offset = 0
      @frame = nil
      @frame_header = nil
      @block_last = false
      @block_type = 0_u8
      @block_size = 0_u64
      @current_block_ready = false
      @skippable_remaining = 0_u64
      @total_produced = 0_u64
      @total_before_frame = 0_u64
      @frames_completed = 0
      @finished = false
      @open_ended = false
      @last_block_non_final = false
      @frame_complete_pending = false
      nil
    end

    private def ensure_open : Nil
      if @finished
        raise Error.new("streaming decoder is finished; call reset to reuse")
      end
    end

    private def buffered_bytes : Bytes
      size = @input_size - @input_offset
      return Bytes.empty if size <= 0
      @input_buffer[@input_offset, size]
    end

    # Backing capacity of the input buffer retained between calls.
    # Larger backing stores are released when the buffer becomes
    # logically empty so a completed block or header does not pin its
    # allocation for the decoder's lifetime.
    # Retain at most one block-sized compressed-input scratch between
    # blocks (bounded memory; issue #97). Skippable payloads and raw
    # payloads available in the caller's slice never grow it.
    private INPUT_BUFFER_RETAIN_CAPACITY = MAX_BLOCK_SIZE

    private def release_empty_input_buffer : Nil
      if @input_buffer.size > INPUT_BUFFER_RETAIN_CAPACITY
        @input_buffer = Bytes.empty
      end
      @input_size = 0
      @input_offset = 0
      nil
    end

    private def consume_input(count : Int32) : Nil
      @input_offset += count
      if @input_offset >= @input_size
        release_empty_input_buffer
      end
      nil
    end

    # Grow the compressed-input scratch geometrically up to one block
    # (bounded, retained between blocks; issue #97), copying the buffered
    # bytes to the new backing store.
    private def ensure_input_capacity(needed : Int32) : Nil
      current = @input_buffer.size
      return if current >= needed
      new_cap = current == 0 ? 256 : current
      while new_cap < needed
        new_cap *= 2
      end
      new_cap = INPUT_BUFFER_RETAIN_CAPACITY if new_cap > INPUT_BUFFER_RETAIN_CAPACITY
      new_cap = needed if new_cap < needed
      grown = Slice(UInt8).new(
        GC.malloc_atomic(new_cap.to_u64).as(UInt8*), new_cap)
      if @input_size > 0
        grown[0, @input_size].copy_from(@input_buffer[0, @input_size])
      end
      @input_buffer = grown
      nil
    end

    private def top_up(input : Bytes, from : Int32) : Int32
      requirement = required_input_size
      buffered = buffered_input_size
      room = requirement - buffered
      available = input.size - from
      take = Math.min(room, available)
      return 0 if take <= 0
      if @input_offset > 0
        leftover = @input_size - @input_offset
        if leftover > 0
          @input_buffer[0, leftover].move_from(
            @input_buffer[@input_offset, leftover])
          @input_size = leftover
          @input_offset = 0
        else
          release_empty_input_buffer
        end
      end
      ensure_input_capacity(@input_size + take)
      @input_buffer[@input_size, take].copy_from(input[from, take])
      @input_size += take
      take
    end

    private def pending_empty? : Bool
      @pending_offset >= @pending_size
    end

    private def drain_pending(output : Bytes, pos : Int32) : Int32
      available = @pending_size - @pending_offset
      take = Math.min(available, output.size - pos)
      return 0 if take <= 0
      output[pos, take].copy_from(@pending[@pending_offset, take])
      @pending_offset += take
      if @pending_offset >= @pending_size
        @pending_size = 0
        @pending_offset = 0
      end
      take
    end

    private def drive(input : Bytes, output : Bytes,
                      mode : Mode, stop_at_frame : Bool = false) : Result
      input_copied = 0
      output_written = 0
      loop do
        unless pending_empty?
          if output_written < output.size
            output_written += drain_pending(output, output_written)
            next
          end
          break
        end
        # In single-frame mode (LibZstd Dctx), stop at the frame boundary
        # before parsing any following frame's bytes.
        break if stop_at_frame && @frame_complete_pending
        if input_copied < input.size
          direct, completed = consume_direct_input(input, input_copied)
          if direct > 0
            input_copied += direct
            @frame_complete_pending = true if completed
            next
          end
        end
        step = attempt_step
        if step.need_input?
          unless mode.continue?
            finish_at_boundary_or_raise(mode)
            break
          end
          if input_copied < input.size
            input_copied += refill_input(input, input_copied)
            next
          end
          break
        end
        @frame_complete_pending = true if step.frame_completed?
      end
      status = result_status
      Result.new(input_copied, output_written, status)
    end

    # Tops up the bounded input buffer when the parser needs more data;
    # failing to accept any offered byte while the parser still reports
    # `NeedInput` means the step requirement and `required_input_size`
    # drifted, which is a loud internal error rather than a silent stall
    # (or dropped input in `decompress_chunk`; issue #85).
    private def refill_input(input : Bytes, from : Int32) : Int32
      copied = top_up(input, from)
      if copied == 0
        raise Error.new(
          "streaming decoder internal error: parser needs more input " \
          "in state #{@state} with #{input.size - from} bytes " \
          "offered (requirement #{required_input_size}, " \
          "buffered #{buffered_input_size})")
      end
      copied
    end

    # Consumes input directly from the caller's slice when possible,
    # avoiding a copy into the bounded input buffer: skippable payloads
    # are discarded, and a block payload fully available in the slice is
    # decoded in place. Returns `{consumed, frame_completed}`.
    private def consume_direct_input(input : Bytes, from : Int32) : {Int32, Bool}
      if @state.skippable_payload? && buffered_input_size == 0
        direct = consume_skippable_from(input, from)
        return {direct, false} if direct > 0
      end
      if @state.block_payload? && buffered_input_size == 0
        direct, step = decode_block_payload_from(input, from)
        return {direct, step.frame_completed?} if direct > 0
      end
      {0, false}
    end

    private def consume_skippable_from(input : Bytes, from : Int32) : Int32
      return 0 if @skippable_remaining == 0
      available = (input.size - from).to_u64
      take = Math.min(@skippable_remaining, available).to_i32
      return 0 if take <= 0
      @skippable_remaining -= take.to_u64
      if @skippable_remaining == 0
        @frames_completed += 1
        @state = State::FrameMagic
      end
      take
    end

    private def result_status : Status
      if @finished
        @open_ended ? Status::OpenEnded : Status::FrameComplete
      elsif !pending_empty?
        Status::OutputFull
      elsif @frame_complete_pending
        @frame_complete_pending = false
        Status::FrameComplete
      else
        Status::NeedsInput
      end
    end

    # Accepts end-of-input at a boundary appropriate for `mode`:
    # strict `finish` needs a clean frame boundary; open `end_input`
    # additionally accepts the `BlockHeader` state with no buffered
    # bytes when the last completed block was non-final (a flushed
    # block boundary) or no block has arrived yet in a parsed frame.
    # Anything else is truncation. Raises `CorruptionError`.
    private def finish_at_boundary_or_raise(mode : Mode) : Nil
      at_frame_boundary = @state.frame_magic? && buffered_input_size == 0
      at_open_boundary = at_open_flush_boundary?(mode)
      unless at_frame_boundary || at_open_boundary
        raise CorruptionError.new(truncated_message(mode))
      end
      raise CorruptionError.new("empty zstd input") if empty_stream?(at_open_boundary)
      if at_open_boundary
        finish_open_frame
      else
        @finished = true
        @open_ended = false
      end
      nil
    end

    private def at_open_flush_boundary?(mode : Mode) : Bool
      mode.open? && @state.block_header? &&
        buffered_input_size == 0 && !@frame.nil? &&
        @last_block_non_final
    end

    private def empty_stream?(at_open_boundary : Bool) : Bool
      @frames_completed == 0 && !at_open_boundary &&
        @total_produced == 0 && @frame.nil?
    end

    # Terminates an accepted open (unterminated) frame: releases the
    # frame state -- deliberately without FCS validation and without
    # requiring a checksum, since no final block was sent (see
    # `end_input`) -- counts it as produced (not as a completed frame),
    # and marks the decoder finished/open-ended.
    private def finish_open_frame : Nil
      if frame = @frame
        @total_before_frame += frame.frame_decoded
        frame.discard_history
      end
      @frame = nil
      @frame_header = nil
      @current_block_ready = false
      @finished = true
      @open_ended = true
      nil
    end

    private def truncated_message(mode : Mode = Mode::Strict) : String
      case @state
      when State::FrameMagic  then "truncated zstd frame magic"
      when State::FrameHeader then "truncated zstd frame header"
      when State::SkippableSize, State::SkippablePayload
        "truncated skippable frame"
      when State::BlockHeader
        if mode.open? && buffered_input_size > 0
          "truncated zstd block header"
        elsif mode.open?
          "truncated zstd frame: no complete block before end of input"
        else
          "truncated zstd block header"
        end
      when State::BlockPayload then "truncated zstd block"
      else                          "truncated zstd content checksum"
      end
    end

    # One incremental parse step. Steps either make progress consuming
    # buffered input (a complete header, block, frame transition, ...)
    # or report `NeedInput`. A block payload is consumed only whole.
    private def attempt_step : Step
      case @state
      when State::FrameMagic
        step_frame_magic
      when State::FrameHeader
        step_frame_header
      when State::SkippableSize
        step_skippable_size
      when State::SkippablePayload
        step_skippable_payload
      when State::BlockHeader
        step_block_header
      when State::BlockPayload
        step_block_payload
      when State::Checksum
        step_checksum
      else
        Step::FrameCompleted
      end
    end

    private def step_frame_magic : Step
      return Step::NeedInput if buffered_input_size < input_requirement
      magic = Zstd.read_u32_le(buffered_bytes, 0)
      consume_input(4)
      if magic == MAGIC
        @state = State::FrameHeader
      elsif FrameHeader.skippable_magic?(magic)
        @state = State::SkippableSize
      else
        raise CorruptionError.new(
          "invalid zstd frame magic 0x#{magic.to_s(16)}")
      end
      Step::Progress
    end

    private def frame_header_tail_size(descriptor : UInt8) : Int32
      single_segment = (descriptor & 0x20_u8) != 0
      fcs_flag = (descriptor >> 6) & 0x03_u8
      did_flag = descriptor & 0x03_u8
      1 + (single_segment ? 0 : 1) +
        dictionary_id_field_size(did_flag) +
        content_size_field_size(fcs_flag, single_segment)
    end

    private def step_frame_header : Step
      return Step::NeedInput if buffered_input_size < 1
      descriptor = buffered_bytes[0]
      # Reject as soon as the descriptor byte arrives, matching
      # `FrameHeader.parse` in the complete-frame decoder.
      if (descriptor & 0x08_u8) != 0
        raise CorruptionError.new("reserved bit set in zstd frame header")
      end
      needed = frame_header_tail_size(descriptor)
      return Step::NeedInput if buffered_input_size < needed
      # Rebuild a slice that starts at the frame magic so the existing
      # whole-frame parser can be reused verbatim.
      magic_bytes = Bytes.new(4) do |i|
        # Magic was already consumed; recover its canonical bytes.
        ((Zstd::MAGIC >> (8 * i)) & 0xFF_u32).to_u8
      end
      header_input = Bytes.new(4 + needed) do |i|
        i < 4 ? magic_bytes[i] : buffered_bytes[i - 4]
      end
      header = FrameHeader.parse(header_input, 0)
      consume_input(header.header_size - 4)
      start_frame(header)
      @state = State::BlockHeader
      Step::Progress
    end

    # Field sizes of the frame header tail, shared by the resumable
    # header parser (mirrors `FrameHeader`'s private helpers).
    private def dictionary_id_field_size(flag : UInt8) : Int32
      case flag
      when 0_u8 then 0
      when 1_u8 then 1
      when 2_u8 then 2
      else           4
      end
    end

    private def content_size_field_size(flag : UInt8,
                                        single_segment : Bool) : Int32
      return single_segment ? 1 : 0 if flag == 0_u8
      case flag
      when 1_u8 then 2
      when 2_u8 then 4
      else           8
      end
    end

    private def step_skippable_size : Step
      return Step::NeedInput if buffered_input_size < input_requirement
      @skippable_remaining = Zstd.read_u32_le(buffered_bytes, 0).to_u64
      consume_input(4)
      @state = @skippable_remaining == 0 ? State::FrameMagic : State::SkippablePayload
      @frames_completed += 1 if @skippable_remaining == 0
      Step::Progress
    end

    private def step_skippable_payload : Step
      return Step::NeedInput if buffered_input_size == 0
      available = buffered_input_size.to_u64
      take = Math.min(@skippable_remaining, available)
      consume_input(take.to_i32)
      @skippable_remaining -= take
      if @skippable_remaining == 0
        @frames_completed += 1
        @state = State::FrameMagic
      end
      Step::Progress
    end

    private def step_block_header : Step
      return Step::NeedInput if buffered_input_size < input_requirement
      header = Zstd.read_u24_le(buffered_bytes, 0)
      last = (header & 1_u32) != 0
      block_type = ((header >> 1) & 3_u32).to_u8
      block_size = (header >> 3).to_u64
      # Validate as soon as the 3-byte header is complete, matching
      # `Decoder#decode_frame_block` in the complete-frame decoder.
      if block_type == BlockType::RESERVED
        raise CorruptionError.new("reserved zstd block type")
      end
      frame = @frame || raise CorruptionError.new("block outside frame")
      if block_size > frame.block_max
        raise CorruptionError.new("block size exceeds block maximum")
      end
      # A final block makes the frame complete; only then does a declared
      # FCS above the remaining max_size budget raise LimitError. Open
      # prefixes (non-final blocks) may over-declare their FCS.
      frame.check_declared_fcs_budget if last
      consume_input(3)
      @block_last = last
      @block_type = block_type
      @block_size = block_size
      @current_block_ready = true
      @state = State::BlockPayload
      Step::Progress
    end

    private def step_block_payload : Step
      needed = input_requirement.to_u64
      return Step::NeedInput if buffered_input_size.to_u64 < needed
      frame = @frame || raise CorruptionError.new("block outside frame")
      take = needed.to_i32
      # Decode straight from the bounded input buffer before consuming the
      # payload, avoiding a per-block copy. The decoder only reads the slice;
      # leftover input is retained in place.
      decode_block(frame, buffered_bytes[0, take])
      consume_input(take)
      finish_decoded_block(frame)
    end

    # Decodes a block payload that is fully available contiguously in the
    # caller's input slice, bypassing the bounded input buffer copy. Used
    # by `drive` when no bytes of the payload were previously buffered.
    private def decode_block_payload_from(input : Bytes, from : Int32) : {Int32, Step}
      needed = input_requirement.to_u64
      return {0, Step::Progress} if needed == 0
      return {0, Step::Progress} if needed > (input.size - from).to_u64
      frame = @frame || raise CorruptionError.new("block outside frame")
      take = needed.to_i32
      decode_block(frame, input[from, take])
      step = finish_decoded_block(frame)
      {take, step}
    end

    # Common block-completion bookkeeping after `decode_block`: update the
    # incremental checksum, transfer block output to the pending queue,
    # advance the parser state, and finish the frame when the block was
    # final.
    private def finish_decoded_block(frame : FrameState) : Step
      if checksum = frame.checksum_state
        output = frame.output
        checksum.update(output) unless output.empty?
      end
      done, done_size = frame.take_block_output(@pending)
      @pending = done
      @pending_size = done_size
      @pending_offset = 0
      @total_produced += done_size.to_u64
      @current_block_ready = false
      if @block_last
        @last_block_non_final = false
        @state = if @frame_header.try(&.content_checksum?) == true
                   State::Checksum
                 else
                   State::FrameDone
                 end
        if @state.frame_done?
          finish_frame(frame)
          return Step::FrameCompleted
        end
      else
        @last_block_non_final = true
        @state = State::BlockHeader
      end
      Step::Progress
    end

    private def step_checksum : Step
      return Step::NeedInput if buffered_input_size < input_requirement
      expected = Zstd.read_u32_le(buffered_bytes, 0)
      consume_input(4)
      frame = @frame || raise CorruptionError.new("checksum outside frame")
      verify_frame_checksum(frame, expected)
      finish_frame(frame)
      Step::FrameCompleted
    end

    private def verify_frame_checksum(frame : FrameState,
                                      expected : UInt32) : Nil
      return unless @verify_checksum
      state = frame.checksum_state
      actual = state ? (state.digest & 0xFFFFFFFF_u64).to_u32 : 0_u32
      if actual != expected
        raise CorruptionError.new("zstd content checksum mismatch")
      end
    end

    private def finish_frame(frame : FrameState) : Nil
      if expected_fcs = frame.fcs
        # Declared FCS above the remaining budget is rejected before the
        # actual-vs-declared mismatch check, matching the header-time
        # LimitError complete frames raised previously.
        frame.check_declared_fcs_budget
        if frame.frame_decoded != expected_fcs
          raise CorruptionError.new(
            "decoded frame size does not match frame content size")
        end
      end
      @total_before_frame += frame.frame_decoded
      @frames_completed += 1
      # Release the frame's retained history/window with the frame
      # state; `history_size` reports 0 between frames.
      frame.discard_history
      @frame = nil
      @frame_header = nil
      @current_block_ready = false
      @last_block_non_final = false
      @state = State::FrameMagic
      nil
    end

    private def start_frame(header : FrameHeader) : Nil
      window_size = header.window_size
      if window_size > @max_window_size
        raise LimitError.new(
          "window size #{window_size} exceeds maximum #{@max_window_size}")
      end
      Dictionary.validate_frame_id(header.dictionary_id, @parsed_dictionary)
      budget = frame_budget(@total_before_frame)
      fcs = header.frame_content_size
      # Streaming output and history are bounded incrementally (one
      # block plus the frame window), so the full UInt64 FCS range is
      # accepted here even when it exceeds Int32::MAX (the one-shot
      # Decoder's Bytes return still enforces that limit). The
      # declared-FCS-versus-budget check is deferred until the frame's
      # final block is seen (or strict completion validates the frame):
      # an open prefix need not satisfy its declared FCS, and actual
      # decoded output is capped incrementally against `budget`.
      max_block = MAX_BLOCK_SIZE.to_u64
      block_max = window_size < max_block ? window_size : max_block
      checksum_state = header.content_checksum? && @verify_checksum ? XXH64::State.new : nil
      @frame = FrameState.new(block_max, budget, fcs, window_size,
        checksum_state, @dictionary, @parsed_dictionary)
      @frame_header = header
      # A freshly parsed frame with no block yet also ended at its
      # header's flushed boundary admits an open end (see `end_input`).
      @last_block_non_final = true
      nil
    end

    private def frame_budget(total_before : UInt64) : UInt64?
      limit = @max_size
      return unless limit
      max = limit.to_u64
      if total_before > max
        raise LimitError.new("decompressed size exceeds max_size #{limit}")
      end
      max - total_before
    end

    # --- Per-block decoding (adapted from Decoder, one block at a time) --

    private def literals_scratch(size : Int32) : Bytes
      return Bytes.empty if size <= 0
      scratch = @literals_scratch
      if scratch.size < size
        scratch = Slice(UInt8).new(GC.malloc_atomic(size.to_u64).as(UInt8*), size)
        @literals_scratch = scratch
      end
      scratch[0, size]
    end

    private def decode_block(state : FrameState, payload : Bytes) : Nil
      if @block_size > state.block_max
        raise CorruptionError.new("block size exceeds block maximum")
      end
      state.start_block
      case @block_type
      when BlockType::RAW
        state.reserve_output(payload.size)
        state.append_slice(payload)
      when BlockType::RLE
        if payload.empty?
          raise CorruptionError.new("truncated RLE block")
        end
        state.reserve_output(@block_size.to_i32)
        state.append_fill(payload[0], @block_size.to_i32)
      when BlockType::COMPRESSED
        state.reserve_output(state.block_max.to_i32)
        decode_compressed_block(payload, state)
      else
        raise CorruptionError.new("reserved zstd block type")
      end
    end

    private def decode_compressed_block(content : Bytes,
                                        state : FrameState) : Nil
      if content.empty?
        raise CorruptionError.new("empty compressed block")
      end
      first_byte = content[0]
      lit_type = first_byte & 3_u8
      size_format = (first_byte >> 2) & 3_u8
      literals, lit_section_size = decode_literals_section(
        content, lit_type, size_format, state)
      seq_data = content[lit_section_size, content.size - lit_section_size]
      decode_sequences(seq_data, literals, state)
    end

    private def decode_literals_section(content : Bytes, lit_type : UInt8,
                                        size_format : UInt8,
                                        state : FrameState) : {Bytes, Int32}
      if lit_type <= 1_u8
        decode_raw_rle_literals(content, lit_type, size_format, state)
      else
        decode_huffman_literals(content, lit_type, size_format, state)
      end
    end

    private def raw_literals_header(content : Bytes, first_byte : UInt8,
                                    size_format : UInt8) : {Int32, Int32}
      case size_format
      when 0_u8, 2_u8
        {1, (first_byte >> 3).to_i32}
      when 1_u8
        if content.size < 2
          raise CorruptionError.new("truncated literals header")
        end
        {2, (Zstd.read_u16_le(content, 0).to_u32 >> 4).to_i32}
      else
        if content.size < 3
          raise CorruptionError.new("truncated literals header")
        end
        {3, (Zstd.read_u24_le(content, 0) >> 4).to_i32}
      end
    end

    private def decode_raw_rle_literals(content : Bytes, lit_type : UInt8,
                                        size_format : UInt8,
                                        state : FrameState) : {Bytes, Int32}
      lh_size, regen = raw_literals_header(content, content[0], size_format)
      if regen.to_u64 > state.block_max
        raise CorruptionError.new("literals size exceeds block maximum")
      end
      if lit_type == 0_u8
        if lh_size.to_i64 + regen.to_i64 > content.size.to_i64
          raise CorruptionError.new("truncated raw literals")
        end
        {content[lh_size, regen], lh_size + regen}
      else
        if lh_size >= content.size
          raise CorruptionError.new("truncated RLE literals")
        end
        byte = content[lh_size]
        literals = literals_scratch(regen)
        literals.fill(byte)
        {literals, lh_size + 1}
      end
    end

    private def compressed_literals_header(content : Bytes,
                                           size_format : UInt8) : {Int32, Int32, Int32, Int32}
      case size_format
      when 0_u8, 1_u8
        value = Zstd.read_u24_le(content, 0)
        regen = ((value >> 4) & 0x3FF_u32).to_i32
        comp_size = ((value >> 14) & 0x3FF_u32).to_i32
        streams = size_format == 0_u8 ? 1 : 4
        {3, regen, comp_size, streams}
      when 2_u8
        if content.size < 4
          raise CorruptionError.new("truncated literals header")
        end
        value = Zstd.read_u32_le(content, 0)
        regen = ((value >> 4) & 0x3FFF_u32).to_i32
        comp_size = ((value >> 18) & 0x3FFF_u32).to_i32
        {4, regen, comp_size, 4}
      else
        if content.size < 5
          raise CorruptionError.new("truncated literals header")
        end
        value = Zstd.read_u32_le(content, 0).to_u64 | (content[4].to_u64 << 32)
        regen = ((value >> 4) & 0x3FFFF_u64).to_i32
        comp_size = ((value >> 22) & 0x3FFFF_u64).to_i32
        {5, regen, comp_size, 4}
      end
    end

    private def resolve_huffman_table(lit_type : UInt8, lit_content : Bytes,
                                      state : FrameState) : {Huffman::DecodeTable, Bytes}
      if lit_type == 2_u8
        if hit = @huffman_cache.lookup(lit_content)
          parsed, consumed = hit
          state.huffman = parsed
          return {parsed, lit_content[consumed, lit_content.size - consumed]}
        end
        parsed, consumed = Huffman.read_table(lit_content)
        if consumed <= 0 || consumed > lit_content.size
          raise CorruptionError.new("invalid huffman table size")
        end
        @huffman_cache.store(lit_content[0, consumed].dup, parsed)
        state.huffman = parsed
        {parsed, lit_content[consumed, lit_content.size - consumed]}
      else
        previous = state.huffman
        if previous.nil?
          raise CorruptionError.new(
            "treeless literals without previous huffman table")
        end
        {previous, lit_content}
      end
    end

    private def decode_huffman_literals(content : Bytes, lit_type : UInt8,
                                        size_format : UInt8,
                                        state : FrameState) : {Bytes, Int32}
      if content.size < 3
        raise CorruptionError.new("truncated literals header")
      end
      lh_size, regen, comp_size, nb_streams = compressed_literals_header(
        content, size_format)
      if comp_size <= 0
        raise CorruptionError.new("invalid compressed literals size")
      end
      if regen.to_u64 > state.block_max
        raise CorruptionError.new("literals size exceeds block maximum")
      end
      if nb_streams == 4 && regen < 6
        raise CorruptionError.new("too few literals for four streams")
      end
      if lh_size.to_i64 + comp_size.to_i64 > content.size.to_i64
        raise CorruptionError.new("truncated compressed literals")
      end
      lit_content = content[lh_size, comp_size]
      table, streams_data = resolve_huffman_table(lit_type, lit_content, state)
      literals = decode_huffman_streams(table, streams_data, regen, nb_streams)
      {literals, lh_size + comp_size}
    end

    private def decode_huffman_streams(table : Huffman::DecodeTable,
                                       streams_data : Bytes,
                                       regen : Int32,
                                       nb_streams : Int32) : Bytes
      if nb_streams == 1
        decode_single_huffman_stream(table, streams_data, regen)
      else
        decode_four_huffman_streams(table, streams_data, regen)
      end
    end

    private def decode_single_huffman_stream(table : Huffman::DecodeTable,
                                             streams_data : Bytes,
                                             regen : Int32) : Bytes
      decoded = literals_scratch(regen)
      table.decode_stream_into(streams_data, decoded.to_unsafe, 0, regen)
      decoded
    end

    private def huffman_stream_lengths(streams_data : Bytes) : {Int32, Int32, Int32, Int32}
      if streams_data.size < 10
        raise CorruptionError.new("truncated huffman jump table")
      end
      len1 = Zstd.read_u16_le(streams_data, 0).to_i32
      len2 = Zstd.read_u16_le(streams_data, 2).to_i32
      len3 = Zstd.read_u16_le(streams_data, 4).to_i32
      remaining = streams_data.size - 6
      if len1 < 1 || len2 < 1 || len3 < 1
        raise CorruptionError.new("invalid huffman jump table")
      end
      total123 = len1.to_i64 + len2.to_i64 + len3.to_i64
      if total123 > remaining.to_i64
        raise CorruptionError.new("invalid huffman jump table")
      end
      len4 = remaining - total123.to_i32
      if len4 < 1
        raise CorruptionError.new("invalid huffman jump table")
      end
      {len1, len2, len3, len4}
    end

    private def decode_huffman_slice(table : Huffman::DecodeTable,
                                     data : Bytes, offset : Int32,
                                     length : Int32, expected : Int32,
                                     dest : Pointer(UInt8), out_offset : Int32) : Nil
      table.decode_stream_into(data[offset, length], dest, out_offset, expected)
    end

    private def decode_four_huffman_streams(table : Huffman::DecodeTable,
                                            streams_data : Bytes,
                                            regen : Int32) : Bytes
      len1, len2, len3, len4 = huffman_stream_lengths(streams_data)
      segment_size = (regen + 3) // 4
      last_size = regen - 3 * segment_size
      if last_size < 0
        raise CorruptionError.new("invalid huffman stream sizes")
      end
      result = literals_scratch(regen)
      out_ptr = result.to_unsafe
      pos = 6
      decode_huffman_slice(table, streams_data, pos, len1, segment_size, out_ptr, 0)
      pos += len1
      decode_huffman_slice(table, streams_data, pos, len2, segment_size, out_ptr, segment_size)
      pos += len2
      decode_huffman_slice(table, streams_data, pos, len3, segment_size, out_ptr, 2 * segment_size)
      pos += len3
      decode_huffman_slice(table, streams_data, pos, len4, last_size, out_ptr, 3 * segment_size)
      result
    end

    private def parse_sequence_count(seq_data : Bytes) : {Int32, Int32}
      first_byte = seq_data[0].to_i32
      cursor = 1
      if first_byte == 0
        if cursor != seq_data.size
          raise CorruptionError.new(
            "extraneous data in empty sequences section")
        end
        return {0, cursor}
      end
      if first_byte < 128
        {first_byte, cursor}
      elsif first_byte < 255
        if seq_data.size - cursor < 1
          raise CorruptionError.new("truncated sequence count")
        end
        count = ((first_byte - 128) << 8) + seq_data[cursor].to_i32
        {count, cursor + 1}
      else
        if seq_data.size - cursor < 2
          raise CorruptionError.new("truncated sequence count")
        end
        count = seq_data[cursor].to_i32 + (seq_data[cursor + 1].to_i32 << 8) +
                0x7F00
        {count, cursor + 2}
      end
    end

    private def parse_sequence_modes(seq_data : Bytes,
                                     cursor : Int32) : {UInt8, UInt8, UInt8, Int32}
      if seq_data.size - cursor < 1
        raise CorruptionError.new("missing sequence modes byte")
      end
      modes = seq_data[cursor]
      if (modes & 3_u8) != 0
        raise CorruptionError.new("reserved sequence mode bits set")
      end
      ll_mode = (modes >> 6) & 3_u8
      of_mode = (modes >> 4) & 3_u8
      ml_mode = (modes >> 2) & 3_u8
      {ll_mode, of_mode, ml_mode, cursor + 1}
    end

    private def sequence_reader(seq_data : Bytes,
                                cursor : Int32) : SequenceBitReader
      bitstream = sequence_bitstream(seq_data, cursor)
      buffer_size = bitstream.size + 8
      padded = @bitstream_scratch
      if padded.size < buffer_size
        padded = Bytes.new(buffer_size)
        @bitstream_scratch = padded
      end
      SequenceBitReader.new(bitstream, padded)
    end

    private def sequence_bitstream(seq_data : Bytes, cursor : Int32) : Bytes
      if cursor >= seq_data.size
        raise CorruptionError.new("missing sequence bitstream")
      end
      bitstream = seq_data[cursor, seq_data.size - cursor]
      if bitstream[bitstream.size - 1] == 0_u8
        raise CorruptionError.new("invalid sequence bitstream terminator")
      end
      bitstream
    end

    private def decode_sequences(seq_data : Bytes, literals : Bytes,
                                 state : FrameState) : Nil
      if seq_data.empty?
        raise CorruptionError.new("missing sequences section")
      end
      nb_seq, cursor = parse_sequence_count(seq_data)
      if nb_seq == 0
        state.append_slice(literals)
        return
      end
      ll_mode, of_mode, ml_mode, cursor = parse_sequence_modes(seq_data,
        cursor)
      ll_table, cursor = build_sequence_table(ll_mode, state.ll_table,
        :ll, seq_data, cursor)
      of_table, cursor = build_sequence_table(of_mode, state.of_table,
        :of, seq_data, cursor)
      ml_table, cursor = build_sequence_table(ml_mode, state.ml_table,
        :ml, seq_data, cursor)
      state.ll_table = ll_table
      state.of_table = of_table
      state.ml_table = ml_table
      reader = sequence_reader(seq_data, cursor)
      ll_state, of_state, ml_state = reader.read_initial_states(ll_table.accuracy_log, of_table.accuracy_log, ml_table.accuracy_log)
      ll_entries = ll_table.entries.to_unsafe
      of_entries = of_table.entries.to_unsafe
      ml_entries = ml_table.entries.to_unsafe
      ll_base = LL_BASE.to_unsafe
      ml_base = ML_BASE.to_unsafe
      ll_bits = LL_BITS.to_unsafe
      ml_bits = ML_BITS.to_unsafe
      r1 = state.r1
      r2 = state.r2
      r3 = state.r3
      has_dict = state.dictionary?
      window_size = state.window_size
      lit_cursor = 0
      literals_size = literals.size
      last_index = nb_seq - 1
      i = 0
      while i < nb_seq
        ll_entry = ll_entries[ll_state]
        of_entry = of_entries[of_state]
        ml_entry = ml_entries[ml_state]
        of_symbol = of_entry.symbol
        offset_value = (1_u64 << of_symbol) + reader.read_bits_fast(of_symbol).to_u64
        ml_symbol = ml_entry.symbol
        ml_len = (ml_base[ml_symbol] + reader.read_bits_fast(ml_bits[ml_symbol]).to_i64).to_i32
        ll_symbol = ll_entry.symbol
        ll_len = (ll_base[ll_symbol] + reader.read_bits_fast(ll_bits[ll_symbol]).to_i64).to_i32
        if reader.overread?
          raise CorruptionError.new("sequence bitstream overread")
        end
        offset, r1, r2, r3 = resolve_offset(offset_value, ll_len == 0, r1, r2, r3)
        if ll_len < 0 || lit_cursor + ll_len > literals_size
          raise CorruptionError.new("literals length exceeds literals buffer")
        end
        if ll_len > 0
          state.append_slice(literals[lit_cursor, ll_len])
          lit_cursor += ll_len
        end
        check_sequence_offset(offset, state, has_dict, window_size)
        state.append_match(offset.to_i32, ml_len)
        unless i == last_index
          ll_state = ll_entry.baseline + reader.read_bits_fast(ll_entry.nb_bits).to_i32
          ml_state = ml_entry.baseline + reader.read_bits_fast(ml_entry.nb_bits).to_i32
          of_state = of_entry.baseline + reader.read_bits_fast(of_entry.nb_bits).to_i32
          if reader.overread?
            raise CorruptionError.new("sequence bitstream overread")
          end
        end
        i += 1
      end
      unless sequence_bitstream_consumed?(reader)
        raise CorruptionError.new("sequence bitstream not fully consumed")
      end
      remaining = literals_size - lit_cursor
      if remaining > 0
        state.append_slice(literals[lit_cursor, remaining])
      end
      state.r1 = r1
      state.r2 = r2
      state.r3 = r3
    end

    private def sequence_bitstream_consumed?(reader : SequenceBitReader) : Bool
      reader.bits_remaining == 0 && !reader.overread?
    end

    private def check_sequence_offset(offset : UInt64, state : FrameState,
                                      has_dict : Bool, window_size : UInt64) : Nil
      if has_dict
        validate_offset(offset, state)
        available = state.available_history_size
        if offset > available
          raise CorruptionError.new(
            "match offset #{offset} exceeds dictionary and decoded data " \
            "(#{available} bytes available); " \
            "missing or wrong dictionary")
        end
      else
        check_plain_offset(offset, state, window_size)
      end
    end

    private def resolve_offset(offset_value : UInt64, ll_zero : Bool,
                               r1 : UInt64, r2 : UInt64,
                               r3 : UInt64) : {UInt64, UInt64, UInt64, UInt64}
      if offset_value > 3
        offset = offset_value - 3
        return {offset, offset, r1, r2}
      end
      case offset_value
      when 1_u64
        ll_zero ? {r2, r2, r1, r3} : {r1, r1, r2, r3}
      when 2_u64
        ll_zero ? {r3, r3, r1, r2} : {r2, r2, r1, r3}
      else
        if ll_zero
          if r1 <= 1
            raise CorruptionError.new("invalid repeat offset")
          end
          offset = r1 - 1
          {offset, offset, r1, r2}
        else
          {r3, r3, r1, r2}
        end
      end
    end

    @[AlwaysInline]
    private def check_plain_offset(offset : UInt64, state : FrameState, window_size : UInt64) : Nil
      if offset == 0 || offset > Int32::MAX.to_u64 || offset > window_size
        raise CorruptionError.new("invalid match offset #{offset}")
      end
      available = state.decoded_in_frame
      if offset > available
        raise CorruptionError.new(
          "match offset #{offset} exceeds decoded data " \
          "(#{available} bytes available); " \
          "missing dictionary")
      end
    end

    private def validate_offset(offset : UInt64, state : FrameState) : Nil
      if offset == 0 || offset > Int32::MAX.to_u64
        raise CorruptionError.new("invalid match offset #{offset}")
      end
      # Offsets into dictionary bytes are allowed beyond `window_size`
      # only while decoded output has not surpassed the window
      # (RFC 8878 section 5); see the class docs. Without a dictionary
      # the classic `offset <= window_size` bound applies unchanged.
      if state.dictionary?
        if offset > state.window_size &&
           state.decoded_in_frame > state.window_size
          raise CorruptionError.new(
            "match offset #{offset} references dictionary bytes after " \
            "decoded output surpassed window size #{state.window_size}")
        end
        if offset > state.window_size &&
           offset > state.available_history_size
          raise CorruptionError.new(
            "match offset #{offset} exceeds dictionary and decoded data " \
            "(#{state.available_history_size} bytes available); " \
            "missing or wrong dictionary")
        end
      elsif offset > state.window_size
        raise CorruptionError.new("invalid match offset #{offset}")
      end
    end

    private def build_sequence_table(mode : UInt8,
                                     previous : FSE::DecodeTable?,
                                     kind : Symbol, seq_data : Bytes,
                                     cursor : Int32) : {FSE::DecodeTable, Int32}
      max_symbol = max_symbol_for(kind)
      max_accuracy_log = kind == :of ? 8 : 9
      case mode
      when 0_u8
        {predefined_table(kind), cursor}
      when 1_u8
        build_rle_table(kind, max_symbol, seq_data, cursor)
      when 2_u8
        build_fse_table(kind, max_symbol, max_accuracy_log,
          seq_data, cursor)
      else
        {repeat_table(previous, kind), cursor}
      end
    end

    private def max_symbol_for(kind : Symbol) : Int32
      case kind
      when :ll then 35
      when :of then 31
      else          52
      end
    end

    private def predefined_table(kind : Symbol) : FSE::DecodeTable
      case kind
      when :ll then predefined_ll_table
      when :of then predefined_of_table
      else          predefined_ml_table
      end
    end

    private def build_rle_table(kind : Symbol, max_symbol : Int32,
                                seq_data : Bytes,
                                cursor : Int32) : {FSE::DecodeTable, Int32}
      if cursor >= seq_data.size
        raise CorruptionError.new("truncated RLE sequence table")
      end
      symbol = seq_data[cursor].to_i32
      if symbol < 0 || symbol > max_symbol
        raise CorruptionError.new("invalid #{kind} RLE symbol #{symbol}")
      end
      {FSE::DecodeTable.rle(symbol), cursor + 1}
    end

    private def build_fse_table(kind : Symbol, max_symbol : Int32,
                                max_accuracy_log : Int32, seq_data : Bytes,
                                cursor : Int32) : {FSE::DecodeTable, Int32}
      if cursor >= seq_data.size
        raise CorruptionError.new("truncated FSE sequence table")
      end
      slice = seq_data[cursor, seq_data.size - cursor]
      cache = table_cache_for(kind)
      if hit = cache.lookup(slice)
        table, consumed = hit
        return {table, cursor + consumed}
      end
      symbols_buf = table_symbols_buffer(max_accuracy_log)
      next_buf = table_next_buffer
      needed = 1 << max_accuracy_log
      entries_buf = Slice(FSE::Entry).new(
        GC.malloc_atomic(needed * sizeof(FSE::Entry)).as(FSE::Entry*), needed)
      table, consumed = FSE.read_table_description_into(slice, max_symbol,
        max_accuracy_log, entries_buf, symbols_buf, next_buf)
      if consumed <= 0 || consumed > slice.size
        raise CorruptionError.new("invalid #{kind} FSE table size")
      end
      cache.store(slice[0, consumed].dup, table)
      {table, cursor + consumed}
    end

    private def table_cache_for(kind : Symbol) : TableCache(FSE::DecodeTable)
      case kind
      when :ll then @ll_cache
      when :of then @of_cache
      else          @ml_cache
      end
    end

    private def table_symbols_buffer(max_accuracy_log : Int32) : Slice(Int32)
      needed = 1 << max_accuracy_log
      if @table_symbols_buf.size < needed
        @table_symbols_buf = Slice(Int32).new(needed)
      end
      @table_symbols_buf
    end

    private def table_next_buffer : Slice(Int32)
      if @table_next_buf.size < 64
        @table_next_buf = Slice(Int32).new(64)
      end
      @table_next_buf
    end

    private def repeat_table(previous : FSE::DecodeTable?,
                             kind : Symbol) : FSE::DecodeTable
      if previous.nil?
        raise CorruptionError.new("repeat mode without previous #{kind} table")
      end
      previous
    end

    private def validate_table(table : FSE::DecodeTable,
                               max_symbol : Int32,
                               max_accuracy_log : Int32,
                               kind : Symbol) : Nil
      accuracy_log = table.accuracy_log
      if accuracy_log < 0 || accuracy_log > max_accuracy_log
        raise CorruptionError.new(
          "invalid #{kind} FSE accuracy log #{accuracy_log}")
      end
      entries = table.entries
      expected = 1 << accuracy_log
      if entries.size != expected
        raise CorruptionError.new("invalid #{kind} FSE table size")
      end
      entries.each do |entry|
        if entry.symbol < 0 || entry.symbol > max_symbol
          raise CorruptionError.new(
            "invalid #{kind} FSE symbol #{entry.symbol}")
        end
        if entry.nb_bits < 0 || entry.nb_bits > accuracy_log
          raise CorruptionError.new("invalid #{kind} FSE bit count")
        end
        if entry.baseline < 0 || entry.baseline >= expected
          raise CorruptionError.new("invalid #{kind} FSE baseline")
        end
        if entry.baseline + (1 << entry.nb_bits) > expected
          raise CorruptionError.new("invalid #{kind} FSE state range")
        end
      end
    end

    private def predefined_ll_table : FSE::DecodeTable
      existing = @predefined_ll
      return existing if existing
      table = FSE::DecodeTable.predefined_literals_length
      validate_table(table, 35, 9, :ll)
      @predefined_ll = table
      table
    end

    private def predefined_of_table : FSE::DecodeTable
      existing = @predefined_of
      return existing if existing
      table = FSE::DecodeTable.predefined_offset
      validate_table(table, 31, 8, :of)
      @predefined_of = table
      table
    end

    private def predefined_ml_table : FSE::DecodeTable
      existing = @predefined_ml
      return existing if existing
      table = FSE::DecodeTable.predefined_match_length
      validate_table(table, 52, 9, :ml)
      @predefined_ml = table
      table
    end
  end
end
