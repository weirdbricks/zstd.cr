require "./errors"
require "./constants"
require "./binary"
require "./xxhash64"
require "./bitstream"
require "./fse"
require "./huffman"
require "./frame_header"
require "./dictionary"
require "./decoder"
require "./streaming_decoder"
require "./encoder"
require "./streaming_encoder"

module Zstd
  # `libzstd`-shaped streaming compatibility adapter (issue #14).
  #
  # This namespace lets code written against the libzstd C streaming API
  # (as in openrsync's `ZstdEncoder`/`ZstdDecoder` wrappers) run on the
  # pure-Crystal `StreamingEncoder`/`StreamingDecoder` engine with a
  # small, mechanical port. It mirrors the C API's buffer structs,
  # end directives, context objects, progress semantics, level bounds,
  # and error-name helpers; it is not a C binding and allocates no C
  # memory (contexts are ordinary Crystal objects).
  #
  # ## Name mapping
  #
  # | libzstd C                              | here                                  |
  # |----------------------------------------|---------------------------------------|
  # | `ZSTD_CCtx` / `ZSTD_createCCtx()`      | `LibZstd::CCtx` / `LibZstd.create_cctx` |
  # | `ZSTD_DCtx` / `ZSTD_createDCtx()`      | `LibZstd::Dctx` / `LibZstd.create_dctx` |
  # | `ZSTD_freeCCtx` / `ZSTD_freeDCtx`      | `CCtx#free` / `Dctx#free` (alias `destroy`) |
  # | `ZSTD_CCtx_setParameter(level)`        | `CCtx#set_level` (constructor `level:`) |
  # | `ZSTD_compressStream2(ctx, out, in, directive)` | `CCtx#compress_stream2(out, inn, directive)` |
  # | `ZSTD_decompressStream(ctx, out, in)`  | `Dctx#decompress_stream(out, inn)`  |
  # | `ZSTD_CStreamOutSize()`                | `LibZstd.cstream_out_size`          |
  # | `ZSTD_DStreamOutSize()`                | `LibZstd.dstream_out_size`          |
  # | `ZSTD_minCLevel()` / `ZSTD_maxCLevel()` | `LibZstd.min_clevel` / `max_clevel` |
  # | `ZSTD_isError(code)`                   | `LibZstd.is_error(err)` / `Dctx#last_error` |
  # | `ZSTD_getErrorName(code)`              | `LibZstd.get_error_name(err)`       |
  # | `ZSTD_inBuffer` / `ZSTD_outBuffer`     | `LibZstd::InBuffer` / `OutBuffer`   |
  # | `ZSTD_e_continue` / `_flush` / `_end`  | `LibZstd::EndDirective::Continue/Flush/End` |
  #
  # ## Buffer contract
  #
  # Like the C structs, `InBuffer` and `OutBuffer` wrap a caller-owned
  # `Bytes` slice plus `size` (total bytes in the slice) and `pos`
  # (cursor). A `compress_stream2`/`decompress_stream` call reads
  # `src.data[src.pos...src.size]`, writes into
  # `dst.data[dst.pos...dst.size]`, and advances both `pos` fields to
  # the new cursors, so the caller's loop is the familiar C shape:
  # call, check the return value, repeat. `data` and `size` are
  # read-only getters; to move to fresh bytes, construct a new
  # `InBuffer.new(next_chunk)` / `OutBuffer.new(next_buffer)` over the
  # new slice (or call `reset` to rewind `pos` to 0 for the same
  # slice). Buffers are reference types (like the C structs passed by
  # pointer): `pos` mutations are visible to the caller with no
  # return-value plumbing, and one backing slice can be shared by
  # several buffer objects. The convenience `data` overloads build
  # temporary buffers positioned at 0, equivalent to the struct form
  # with fresh positions; use the struct form when `pos` must be
  # preserved across calls (partial output space, input tails,
  # draining).
  module LibZstd
    # Compression levels accepted by this library, as reported by
    # libzstd's `ZSTD_minCLevel()`/`ZSTD_maxCLevel()`. Matches the
    # range `Zstd::Encoder`/`StreamingEncoder` validate (`MIN_LEVEL`/
    # `MAX_LEVEL` in `constants.cr`); the adapter itself never clamps.
    def self.min_clevel : Int32
      MIN_LEVEL
    end

    def self.max_clevel : Int32
      MAX_LEVEL
    end

    # `ZSTD_CStreamOutSize()`: recommended output buffer size for
    # compression calls (128 KiB + small header slack), matching the
    # block size this engine emits.
    def self.cstream_out_size : Int32
      131_591
    end

    # `ZSTD_DStreamOutSize()`: recommended output buffer size for
    # decompression calls (one 128 KiB block). Mirrored as a constant
    # (and by `#dstream_out_size` on `Dctx`, like the C helper).
    def self.dstream_out_size : Int32
      131_072
    end

    # Directive for `compress_stream2`, mirroring `ZSTD_EndDirective`.
    enum EndDirective
      # `ZSTD_e_continue`: consume input, emit each completed block.
      Continue
      # `ZSTD_e_flush`: absorb any offered input, then emit the current
      # partial block (`Last_Block = 0`) so a decoder can consume it now;
      # the frame continues.
      Flush
      # `ZSTD_e_end`: emit the buffered input as the final block
      # (`Last_Block = 1`) plus the optional checksum, ending the frame.
      End
    end

    # `ZSTD_inBuffer`: an input cursor over a caller-owned slice.
    #
    # `data` is the backing slice, `size` the total bytes offered
    # (`data.size` by default, clamped to the slice), and `pos` the
    # read cursor. Calls consume `data[pos...size]` and advance `pos`.
    # Construct with `InBuffer.new(bytes)` (pos 0), or drive an
    # existing cursor with `InBuffer.new(bytes, size, pos)`.
    class InBuffer
      getter data : Bytes
      getter size : Int32
      property pos : Int32

      def initialize(@data : Bytes, size : Int32? = nil, @pos : Int32 = 0)
        @size = size || @data.size
        validate_cursor!(@data.size, @size, @pos, "input")
      end

      # Bytes not yet consumed: `data[pos...size]`.
      def remaining : Bytes
        @data[@pos, @size - @pos]
      end

      # Bytes left unconsumed (`size - pos`).
      def remaining_size : Int32
        @size - @pos
      end

      # Rewind for reuse with the same slice (`pos = 0`).
      def reset : Nil
        @pos = 0
        nil
      end

      private def validate_cursor!(data_size : Int32, size : Int32,
                                   pos : Int32, which : String) : Nil
        if size < 0 || size > data_size
          raise ArgumentError.new(
            "#{which} buffer size #{size} outside 0..#{data_size}")
        end
        if pos < 0 || pos > size
          raise ArgumentError.new(
            "#{which} buffer pos #{pos} outside 0..#{size}")
        end
        nil
      end
    end

    # `ZSTD_outBuffer`: an output cursor over a caller-owned slice.
    #
    # `data` is the backing slice, `size` the total bytes writable
    # (`data.size` by default, clamped to the slice), and `pos` the
    # write cursor. Calls write into `data[pos...size]` and advance
    # `pos`. Construct with `OutBuffer.new(bytes)` (pos 0), or drive
    # an existing cursor with `OutBuffer.new(bytes, size, pos)`; a
    # nonzero `pos` reserves a prefix the call leaves untouched
    # (e.g. a buffered header) exactly like the C struct.
    class OutBuffer
      getter data : Bytes
      getter size : Int32
      property pos : Int32

      def initialize(@data : Bytes, size : Int32? = nil, @pos : Int32 = 0)
        @size = size || @data.size
        validate_cursor!(@data.size, @size, @pos, "output")
      end

      # Bytes writable by the next call (`size - pos`).
      def remaining_size : Int32
        @size - @pos
      end

      # Rewind for reuse with the same slice (`pos = 0`).
      def reset : Nil
        @pos = 0
        nil
      end

      private def validate_cursor!(data_size : Int32, size : Int32,
                                   pos : Int32, which : String) : Nil
        if size < 0 || size > data_size
          raise ArgumentError.new(
            "#{which} buffer size #{size} outside 0..#{data_size}")
        end
        if pos < 0 || pos > size
          raise ArgumentError.new(
            "#{which} buffer pos #{pos} outside 0..#{size}")
        end
        nil
      end
    end

    # Maps a `Zstd::Error` (or a plain `Exception`) to a libzstd-style
    # error *name* string, in the spirit of `ZSTD_getErrorName` (the
    # exact texts in libzstd evolve between releases; the adapter
    # guarantees a stable, documented mapping for its own failures):
    #
    # | Crystal exception            | libzstd-style name                          |
    # |------------------------------|---------------------------------------------|
    # | `CorruptionError`            | `"Corrupted block detected"`                |
    # | `UnsupportedError`           | `"Unsupported frame parameter"`             |
    # | `LimitError`                 | `"Frame requires too much memory for decoding"` |
    # | other `Zstd::Error`          | `"Unknown frame descriptor"`                |
    # | any other exception          | `"Unknown frame descriptor"`                |
    # | `nil` (no error)             | `"No error detected"`                       |
    #
    # The `ArgumentError` from level validation is *not* mapped here:
    # like invalid usage in C, it stays a programming error and is
    # raised immediately rather than recorded as a streaming error.
    def self.get_error_name(error : Exception?) : String
      case error
      when CorruptionError
        "Corrupted block detected"
      when UnsupportedError
        "Unsupported frame parameter"
      when LimitError
        "Frame requires too much memory for decoding"
      when Error
        "Unknown frame descriptor"
      when nil
        "No error detected"
      else
        "Unknown frame descriptor"
      end
    end

    # `ZSTD_isError(code)`: true when *error* represents a recorded
    # streaming error (any non-nil exception passed here). Contexts
    # record their last error so callers can ask `is_error(ctx.last_error)`
    # after a call that left an error recorded; a clean context has
    # `last_error == nil` and `is_error(nil) == false`.
    def self.is_error(error : Exception?) : Bool # ameba:disable Naming/PredicateName
      !error.nil?
    end

    # Creates a compression context, mirroring `ZSTD_createCCtx`.
    # *level* must lie in `min_clevel..max_clevel` (else
    # `ArgumentError`, like `StreamingEncoder`); *checksum* controls
    # the frame content checksum (the pure-Crystal default, `true`,
    # differs from libzstd's default-off — pass `checksum: false` to
    # mirror libzstd defaults).
    def self.create_cctx(level : Int32 = DEFAULT_LEVEL,
                         checksum : Bool = true,
                         dictionary : Bytes? = nil) : CCtx
      CCtx.new(level: level, checksum: checksum, dictionary: dictionary)
    end

    # Creates a decompression context, mirroring `ZSTD_createDCtx`.
    # *max_size* / *max_window_size* / *verify_checksum* pass through
    # to `StreamingDecoder` unchanged.
    def self.create_dctx(max_size : Int32? = nil,
                         max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                         verify_checksum : Bool = true,
                         dictionary : Bytes? = nil) : Dctx
      Dctx.new(max_size: max_size, max_window_size: max_window_size,
        verify_checksum: verify_checksum, dictionary: dictionary)
    end

    # Compression context adapter over `StreamingEncoder`, mirroring
    # `ZSTD_CCtx` + `ZSTD_compressStream2`.
    #
    # Lifecycle: `LibZstd.create_cctx` (or `CCtx.new`), drive with
    # `compress_stream2`, `free` when done (idempotent; operations on a
    # freed context raise `Error`). After an `End` directive completes
    # (returns 0), the next `compress_stream2` call transparently starts
    # a new frame (matching libzstd's internal session reset); `reset`
    # remains available to abandon a partial frame at any time and is
    # still required after an error. `set_level` revalidates like
    # `ZSTD_CCtx_setParameter`
    # (out-of-range raises `ArgumentError` here instead of clamping:
    # check `LibZstd.min_clevel..max_clevel` first if mirroring C
    # clamping behavior matters) and applies from the next frame:
    # level changes mid-frame are refused, as in libzstd.
    class CCtx
      getter level : Int32
      getter? checksum_enabled : Bool
      # Dictionary content bytes configured for this context, if any
      # (raw content for formatted dictionaries; copied; re-seeded by
      # `reset`, retained across `set_level`).
      getter dictionary : Bytes?
      # Parsed dictionary (raw content for formatted dictionaries);
      # see `Dictionary`. The underlying encoder emits the formatted
      # dictionary ID and seeds repeat offsets from it.
      getter parsed_dictionary : Dictionary?
      # The last streaming error recorded by this context, or `nil`
      # when the last call(s) succeeded. Mirrors the C error-code
      # return: check `LibZstd.is_error(ctx.last_error)` /
      # `LibZstd.get_error_name(ctx.last_error)` after a call.
      getter last_error : Exception?

      def initialize(level : Int32 = DEFAULT_LEVEL, checksum : Bool = true,
                     dictionary : Bytes? = nil)
        validate_level!(level)
        @level = level
        @checksum_enabled = checksum
        @parsed_dictionary = Dictionary.parse(dictionary)
        @dictionary = @parsed_dictionary.try(&.content)
        @encoder = StreamingEncoder.new(level: level, checksum: checksum,
          parsed_dictionary: @parsed_dictionary)
        @freed = false
        @last_error = nil
        @end_in_progress = false
        @end_completed = false
      end

      # Dictionary ID in effect (formatted dictionaries only, else 0).
      def dictionary_id : UInt32
        parsed = @parsed_dictionary
        parsed && parsed.formatted? ? parsed.id : 0_u32
      end

      # True while the underlying encoder has undrained output (an
      # earlier `Flush`/`End` call's remainder is still buffered).
      def has_pending_output? : Bool
        @encoder.pending_output_size > 0
      end

      # True once `free` has been called; every operation except
      # `free`/`destroy` then raises `Error`.
      def freed? : Bool
        @freed
      end

      # `ZSTD_CCtx_setParameter(ZSTD_c_compressionLevel, level)`:
      # sets the level for the next frame. Raises `ArgumentError`
      # outside `LibZstd.min_clevel..max_clevel`, and `Error` whenever
      # a frame is in progress (any input fed or frame bytes emitted
      # since the last `reset`, before the frame is sealed) — call
      # `reset` first. Also refuses while sealed output is still
      # undrained, so no emitted bytes are ever orphaned.
      def set_level(level : Int32) : Nil # ameba:disable Naming/AccessorMethodName
        ensure_live!
        validate_level!(level)
        sealed = (@encoder.finished? || @encoder.closed?) &&
                 @encoder.pending_output_size == 0
        untouched = @encoder.total_input_size == 0 &&
                    @encoder.total_output_size == 0 &&
                    @encoder.pending_input_size == 0 &&
                    @encoder.pending_output_size == 0
        unless sealed || untouched
          raise Error.new(
            "cannot set level mid-frame; call reset to start a new frame")
        end
        @level = level
        @encoder = StreamingEncoder.new(level: level,
          checksum: @checksum_enabled,
          parsed_dictionary: @parsed_dictionary)
        @end_in_progress = false
        @end_completed = false
        nil
      end

      # Mirrors `ZSTD_compressStream2`:
      #
      # * consumes `src.data[src.pos...src.size]` (subject to the
      #   engine's backpressure: while output from an earlier call is
      #   still pending, no new input is consumed) and writes into
      #   `dst.data[dst.pos...dst.size]`, advancing both cursors;
      # * `End` opens an explicit end-in-progress phase: until the
      #   final block and frame tail are fully delivered and all
      #   offered input has been consumed, the return value stays
      #   nonzero. While an `End` is pending, `Continue` is rejected
      #   (raising `Error` without advancing either cursor); `Flush`
      #   is accepted and drains the pending end exactly like `End`
      #   (libzstd allows `ZSTD_e_end` or `ZSTD_e_flush` in this
      #   phase), but frame completion is still reported as `0` only by
      #   an `End` call. Repeat `End` to make progress; a call
      #   returning 0 completes the frame. Partial input absorption
      #   under output backpressure is reported through `src.pos` and
      #   the nonzero remainder. After a completed `End`, the next
      #   `compress_stream2` call auto-resets the session and starts a
      #   new frame (matching libzstd).
      # * `Flush` feeds the offered `src` first (like libzstd, which
      #   consumes input before flushing) and then flushes any pending
      #   input as a non-final block. Under output backpressure it
      #   consumes a partial prefix of `src`, advances `src.pos`, and
      #   returns nonzero until both the offered input is absorbed and
      #   the flushed output is drained. During a pending `End`,
      #   `Flush` instead drains that pending end.
      def compress_stream2(dst : OutBuffer, src : InBuffer,
                           directive : EndDirective) : Int32
        ensure_live!
        auto_reset = @end_completed && @last_error.nil?
        @last_error = nil
        if auto_reset
          @encoder.reset
          @end_in_progress = false
          @end_completed = false
        end
        begin
          validate_directive!(directive)
          input = src.remaining
          window = dst.data[dst.pos, dst.remaining_size]
          result = case directive
                   when EndDirective::Continue
                     @encoder.feed(input, window)
                   when EndDirective::Flush
                     if @end_in_progress
                       end_step(window, input, clear_on_complete: false)
                     else
                       flush_step(window, input)
                     end
                   when EndDirective::End
                     end_step(window, input)
                   else
                     raise ArgumentError.new("unknown end directive #{directive}")
                   end
        rescue ex : Zstd::Error
          @last_error = ex
          @end_completed = false
          raise ex
        end
        src.pos += result.input_consumed
        dst.pos += result.output_written
        remaining = remaining_to_flush(result, directive)
        if directive == EndDirective::End && remaining == 0 &&
           @encoder.finished?
          @end_completed = true
        end
        remaining
      end

      # Convenience overload: builds temporary buffers at pos 0 (see the
      # module docs). The advancement is visible in the *counts*: return
      # value `> 0` means flush/end output remains, `0` means the
      # directive completed and everything was emitted.
      def compress_stream2(dst : Bytes, src : Bytes,
                           directive : EndDirective) : Int32
        out_buffer = OutBuffer.new(dst)
        in_buffer = InBuffer.new(src)
        ret = compress_stream2(out_buffer, in_buffer, directive)
        # Re-propose unconsumed input is the caller's job; the cursors
        # lived only in the temporaries, so surface partial consumption
        # via `last_input_consumed`/`last_output_written` below.
        @last_input_consumed = in_buffer.pos
        @last_output_written = out_buffer.pos
        ret
      end

      # Bytes consumed from the input slice of the most recent
      # convenience (`Bytes`) `compress_stream2` overload. The
      # struct overload advances `src.pos` instead.
      getter last_input_consumed : Int32 = 0
      # Bytes written into the output slice of the most recent
      # convenience (`Bytes`) `compress_stream2` overload.
      getter last_output_written : Int32 = 0

      # Starts a new frame with the same level/checksum, discarding any
      # partial frame or undrained output. Mirrors
      # `ZSTD_CCtx_reset(cctx, ZSTD_reset_session_only)`. A completed
      # `EndDirective::End` auto-resets on the next `compress_stream2`
      # call, so an explicit `reset` is only required to abandon a
      # partial frame or after an error.
      def reset : Nil
        ensure_live!
        @encoder.reset
        @last_error = nil
        @last_input_consumed = 0
        @last_output_written = 0
        @end_in_progress = false
        @end_completed = false
        nil
      end

      # Releases the context (mirrors `ZSTD_freeCCtx`). Idempotent;
      # afterwards every operation except `free` raises `Error`.
      def free : Nil
        @freed = true
        nil
      end

      # Alias of `free`, mirroring `ZSTD_freeCCtx` naming variants.
      def destroy : Nil
        free
      end

      private def validate_level!(level : Int32) : Nil
        if level < LibZstd.min_clevel || level > LibZstd.max_clevel
          raise ArgumentError.new(
            "invalid zstd compression level #{level}: must be within " \
            "#{LibZstd.min_clevel}..#{LibZstd.max_clevel}")
        end
        nil
      end

      private def ensure_live! : Nil
        raise Error.new("libzstd compat context has been freed") if @freed
        nil
      end

      # Rejects directive transitions that are invalid while an `End`
      # phase is pending: `Continue` would restart block streaming before
      # the requested frame completion; libzstd permits only `End` or
      # `Flush` in this phase. Runs before any buffer cursor is touched
      # so a rejected call leaves both `src.pos` and `dst.pos` unchanged.
      private def validate_directive!(directive : EndDirective) : Nil
        return unless @end_in_progress
        return if directive == EndDirective::End
        return if directive == EndDirective::Flush
        raise Error.new(
          "cannot issue #{directive} while an End directive is in progress; " \
          "use End (or Flush) until the frame is complete")
      end

      # One `Flush` step: feed the offered input (draining any earlier
      # pending output as the engine's `feed` goes) before flushing
      # pending input as a non-final block. If the output cap fills
      # before all offered input is absorbed, report `NeedMoreOutput`
      # with the consumed prefix so the caller re-offers the tail on
      # the next `Flush`. When the input is absorbed, the remaining
      # output window is used for the flush so both phases share the
      # call's output cap; the returned remainder stays nonzero until
      # the flush completes.
      private def flush_step(window : Bytes, input : Bytes) : StreamingEncoder::Result
        consumed = 0
        written = 0
        unless input.empty?
          feed_result = @encoder.feed(input, window)
          consumed = feed_result.input_consumed
          written = feed_result.output_written
          if consumed < input.size
            # Output filled (or input is still unabsorbed): keep
            # collecting input before flushing the pending tail.
            return StreamingEncoder::Result.new(
              StreamingEncoder::Status::NeedMoreOutput, consumed, written,
              consumed)
          end
        end

        tail_window = written >= window.size ? Bytes.empty : window[written, window.size - written]
        flush_result = @encoder.flush(tail_window)
        StreamingEncoder::Result.new(flush_result.status,
          consumed, written + flush_result.output_written, consumed)
      end

      # One `End` step, maintaining the explicit end-in-progress phase.
      #
      # `End` first absorbs offered input (draining any pending output
      # as `feed` goes, so backpressured output and unconsumed input are
      # accounted for across calls), and only once every offered input
      # byte has been consumed does it call `finish` to emit the final
      # block and frame tail. A partial drain or a feed that stops at a
      # full block keeps the phase active and reports `NeedMoreOutput`;
      # the caller repeats `End` with the remaining `src` tail and a
      # fresh output window. The phase clears only when `finish` reports
      # `FrameComplete` (all final bytes delivered, frame sealed), so
      # `remaining_to_flush` can never report 0 with input left over or
      # with the final block still unemitted.
      private def end_step(window : Bytes, input : Bytes,
                           clear_on_complete : Bool = true) : StreamingEncoder::Result
        if @encoder.finished?
          @end_in_progress = false if clear_on_complete
          # Frame already complete: a repeat End with no input just
          # reports completion; leftover input is a caller error
          # surfaced by the engine (`feed` on a finished encoder).
          return input.empty? ? @encoder.finish(window) : @encoder.feed(input, window)
        end

        @end_in_progress = true
        if input.empty?
          finish_result = @encoder.finish(window)
          @end_in_progress = false if clear_on_complete && finish_result.frame_complete?
          return finish_result
        end

        feed_result = @encoder.feed(input, window)
        consumed = feed_result.input_consumed
        written = feed_result.output_written
        if feed_result.needs_more_output? || consumed < input.size
          # Output filled or the input tail was not absorbed yet; the
          # frame is deliberately not finished here.
          return StreamingEncoder::Result.new(
            StreamingEncoder::Status::NeedMoreOutput, consumed, written, consumed)
        end

        tail_window = written >= window.size ? Bytes.empty : window[written, window.size - written]
        finish_result = @encoder.finish(tail_window)
        if clear_on_complete && finish_result.frame_complete?
          @end_in_progress = false
        end
        StreamingEncoder::Result.new(finish_result.status,
          consumed, written + finish_result.output_written, consumed)
      end

      # libzstd return value: bytes remaining to flush. 0 once the
      # directive is fully drained (for End: frame complete with the
      # end phase cleared; for Flush: `FlushComplete` with all offered
      # input absorbed); otherwise a nonzero value (the encoder's
      # internally buffered remainder, or 1 as a progress hint while the
      # remaining work is not yet buffered output). For Continue the C
      # API also returns a non-zero hint while blocks are pending; here
      # that is exactly `pending_output_size`, 0 when all produced output
      # was emitted this call. A completed `flush` now reports
      # `Status::FlushComplete` (`operation_complete?` true,
      # `flush_complete?` true); it still maps to a `0` return here
      # because nothing remains to flush. `flush_step` reports
      # `NeedMoreOutput` whenever offered input is still unconsumed, so
      # Flush cannot return 0 with unabsorbed input.
      private def remaining_to_flush(result : StreamingEncoder::Result,
                                     directive : EndDirective) : Int32
        pending = @encoder.pending_output_size
        if @end_in_progress
          # An End (or a Flush draining one) is still pending: only a
          # completed End call reports 0 (frame completion requires End).
          pending > 0 ? pending : 1
        elsif directive == EndDirective::End
          result.frame_complete? ? 0 : (pending > 0 ? pending : 1)
        elsif result.needs_more_output?
          pending > 0 ? pending : 1
        else
          pending
        end
      end
    end

    # Decompression context adapter over `StreamingDecoder`, mirroring
    # `ZSTD_DCtx` + `ZSTD_decompressStream` + `ZSTD_DStreamOutSize`.
    #
    # Lifecycle: `LibZstd.create_dctx` (or `Dctx.new`), drive with
    # `decompress_stream`, `free` when done (idempotent). `reset`
    # starts a new stream (required after `finish`/errors before
    # reuse). The strict `finish` (complete frames only) is exposed
    # directly; `end_input`/`close` additionally accept an open frame
    # ending at a flushed block boundary, matching openrsync's
    # never-finalized encoder output.
    class Dctx
      # Outcome of one `decompress_stream` call, letting callers
      # distinguish the cases libzstd's single return value encodes:
      #
      # * `Hint` — more output could be produced / more input is
      #   needed (`StreamingDecoder` `NeedsInput`, i.e.
      #   `need_more_input?` in the unified `Zstd::StreamingResult`
      #   vocabulary); `suggested_input_size` is a nonzero input hint
      #   for the decoder's current parser state.
      # * `FrameComplete` — a frame ended cleanly in this call;
      #   equivalent to the C return value `0` (`suggested_input_size`
      #   is 0).
      # * `OutputFull` — the output window filled with decoded output
      #   still pending (`output_full?`/`need_more_output?`); call again
      #   with empty input (or `next_output`) and a fresh window.
      #   `suggested_input_size` is nonzero (the remaining `src` tail
      #   if any, else a parser hint).
      # * `OpenEnded` — `end_input` accepted an unterminated frame at
      #   a flushed block boundary (`open_ended?`); terminal, so
      #   `suggested_input_size` is 0 like `FrameComplete`.
      enum Status
        Hint
        FrameComplete
        OutputFull
        OpenEnded
      end

      # Result of one `decompress_stream` call. Includes the unified
      # `Zstd::StreamingResult` vocabulary so generic streaming code can
      # drive the adapter alongside `StreamingDecoder::Result` and
      # `StreamingEncoder::Result`.
      struct Result
        include Zstd::StreamingResult
        getter status : Status
        # Suggested next input size, mirroring the libzstd return
        # value: nonzero for nonterminal states (`Hint`, `OutputFull`),
        # a parser-specific input hint (remaining header/block bytes,
        # or `Dctx::FRAME_INPUT_HINT`), and `0` for terminal states
        # (`FrameComplete`, `OpenEnded`).
        getter suggested_input_size : Int32
        # Bytes consumed from the input offered to this call.
        getter input_consumed : Int32
        # Bytes written into the output window offered to this call.
        getter output_produced : Int32

        def initialize(@status : Status, @suggested_input_size : Int32,
                       @input_consumed : Int32, @output_produced : Int32)
        end

        # True when a frame completed cleanly in this call.
        def frame_complete? : Bool
          @status.frame_complete?
        end

        # True when the output window filled with output pending.
        def output_full? : Bool
          @status.output_full?
        end

        # True only for `Status::Hint` (more input is needed and all
        # output was drained). False on `OutputFull` (drain pending
        # output first), `FrameComplete`, and `OpenEnded`. Alias of
        # `need_more_input?` from `Zstd::StreamingResult`.
        def needs_input? : Bool
          @status.hint?
        end

        # Uniform `Zstd::StreamingResult` predicate: `Hint` is the
        # libzstd-shaped `NeedsInput` (`need_more_input?`), true only
        # when more input is required; false on `OutputFull`.
        def need_more_input? : Bool
          @status.hint?
        end

        # True when `status` is `OpenEnded`.
        def open_ended? : Bool
          @status.open_ended?
        end

        # Bytes written into the output window offered to this call
        # (uniform `StreamingResult` count name).
        def bytes_produced : Int32
          @output_produced
        end

        # The decoder adapter has no flush operation, so this is always
        # false (`StreamingResult` vocabulary completeness).
        def flush_complete? : Bool
          false
        end

        # The decoder adapter has no open-seal/close operation, so this
        # is always false (`StreamingResult` vocabulary completeness).
        def closed? : Bool
          false
        end

        # Bytes of `src` still unconsumed after this call
        # (`src.size - src.pos` at return); re-offer them next call.
        def remaining_input(src : InBuffer) : Int32
          src.remaining_size
        end
      end

      # Suggested input size before any data has been fed or when the
      # parser state has no precise remaining-size hint (mirrors
      # libzstd's `ZSTD_DStreamInSize()` = 131075 bytes: one block
      # plus header slack). Otherwise `Result#suggested_input_size` is
      # the parser-specific remaining bytes (header fields, block
      # payload, checksum) and is nonzero for every nonterminal state.
      FRAME_INPUT_HINT = 131_075

      getter last_error : Exception?
      # Raw-content dictionary configured for this context, if any
      # (copied; retained across `reset`).
      getter dictionary : Bytes?
      # Parsed dictionary; see `Dictionary`. The underlying decoder
      # initializes entropy/repeat state from it per frame.
      getter parsed_dictionary : Dictionary?
      getter last_input_consumed : Int32 = 0

      # Dictionary ID in effect (formatted dictionaries only, else 0).
      def dictionary_id : UInt32
        parsed = @parsed_dictionary
        parsed && parsed.formatted? ? parsed.id : 0_u32
      end

      getter last_output_written : Int32 = 0

      def initialize(max_size : Int32? = nil,
                     max_window_size : UInt64 = DEFAULT_MAX_WINDOW_SIZE,
                     verify_checksum : Bool = true,
                     dictionary : Bytes? = nil)
        @parsed_dictionary = Dictionary.parse(dictionary)
        @dictionary = @parsed_dictionary.try(&.content)
        @decoder = StreamingDecoder.new(max_size: max_size,
          max_window_size: max_window_size,
          verify_checksum: verify_checksum,
          parsed_dictionary: @parsed_dictionary)
        @freed = false
        @last_error = nil
      end

      # True once `free` has been called; every operation except
      # `free`/`destroy` then raises `Error`.
      def freed? : Bool
        @freed
      end

      # `ZSTD_DStreamOutSize()`: recommended output window (128 KiB).
      def dstream_out_size : Int32
        LibZstd.dstream_out_size
      end

      class_getter dstream_out_size : Int32 = 131_072

      # Mirrors `ZSTD_decompressStream`:
      #
      # * consumes `src.data[src.pos...src.size]`, writes into
      #   `dst.data[dst.pos...dst.size]`, advancing both cursors;
      # * never writes past `dst.size`; when the window fills with
      #   output pending the status is `OutputFull` — call again with
      #   empty input and a fresh window (the struct cursors make the
      #   loop identical to C);
      # * unconsumed input is left in `src` (`src.pos` stops at the
      #   consumed prefix) and must be re-offered;
      # * consumption stops at the current frame's end: when a standard
      #   frame completes, any following frame's bytes remain
      #   unconsumed in `src` and the status is `FrameComplete`
      #   (`suggested_input_size` 0, exactly the C return); the next
      #   call starts the next concatenated frame (issue #78);
      # * terminal `OpenEnded` also reports 0; every nonterminal state
      #   (`Hint`, `OutputFull`) reports a nonzero parser-specific hint
      #   (the remaining header/block/checksum bytes, remaining `src`
      #   tail, or `FRAME_INPUT_HINT`).
      #
      # Malformed input raises the `Zstd::Error` subclass *and*
      # records it in `last_error` (query with `LibZstd.is_error` /
      # `LibZstd.get_error_name`, mirroring the C `ZSTD_isError` /
      # `ZSTD_getErrorName` checks on the return value); call `reset`
      # before reusing the context after an error.
      def decompress_stream(dst : OutBuffer, src : InBuffer) : Result
        ensure_live!
        @last_error = nil
        begin
          result = @decoder.feed_one_frame(src.remaining,
            dst.data[dst.pos, dst.remaining_size])
        rescue ex : Zstd::Error
          @last_error = ex
          raise ex
        end
        src.pos += result.input_consumed
        dst.pos += result.output_produced
        map_result(result, src)
      end

      # Convenience overload: temporary buffers at pos 0 (see module
      # docs); consumed/produced counts are in `last_input_consumed` /
      # `last_output_written`.
      def decompress_stream(dst : Bytes, src : Bytes) : Result
        out_buffer = OutBuffer.new(dst)
        in_buffer = InBuffer.new(src)
        result = decompress_stream(out_buffer, in_buffer)
        @last_input_consumed = in_buffer.pos
        @last_output_written = out_buffer.pos
        result
      end

      # Drains pending output with no new input (the C loop calls
      # `ZSTD_decompressStream` again with an empty `src`).
      def next_output(dst : OutBuffer) : Result
        ensure_live!
        @last_error = nil
        begin
          result = @decoder.next_output(dst.data[dst.pos, dst.remaining_size])
        rescue ex : Zstd::Error
          @last_error = ex
          raise ex
        end
        dst.pos += result.output_produced
        map_result(result, nil)
      end

      # Strict end-of-stream (mirrors draining a libzstd stream to
      # 0-return completion): requires complete frames; an open frame
      # ending at a flushed block raises `CorruptionError`. Repeat
      # while `output_full?`.
      def finish(dst : OutBuffer) : Result
        ensure_live!
        @last_error = nil
        begin
          result = @decoder.finish(dst.data[dst.pos, dst.remaining_size])
        rescue ex : Zstd::Error
          @last_error = ex
          raise ex
        end
        dst.pos += result.output_produced
        map_result(result, nil)
      end

      # Open end-of-input: also accepts an unterminated frame ending
      # at a flushed block boundary (`Status::OpenEnded`), for
      # openrsync-style streams that never send a final block.
      def end_input(dst : OutBuffer) : Result
        ensure_live!
        @last_error = nil
        begin
          result = @decoder.end_input(dst.data[dst.pos, dst.remaining_size])
        rescue ex : Zstd::Error
          @last_error = ex
          raise ex
        end
        dst.pos += result.output_produced
        map_result(result, nil)
      end

      # Alias of `end_input`, mirroring `StreamingDecoder#close`.
      def close(dst : OutBuffer) : Result
        end_input(dst)
      end

      # Starts a new stream with the same limits, discarding any
      # partial frame, buffered input, or pending output. Required
      # after `finish` and after errors before reuse.
      def reset : Nil
        ensure_live!
        @decoder.reset
        @last_error = nil
        @last_input_consumed = 0
        @last_output_written = 0
        nil
      end

      # Releases the context (mirrors `ZSTD_freeDCtx`). Idempotent.
      def free : Nil
        @freed = true
        nil
      end

      # Alias of `free`.
      def destroy : Nil
        free
      end

      # Pass-throughs so wrappers can introspect without reaching for
      # the inner decoder (see `StreamingDecoder` docs).
      def frame_info : StreamingDecoder::FrameInfo?
        @decoder.frame_info
      end

      def history_size : Int32
        @decoder.history_size
      end

      def pending_output_size : Int32
        @decoder.pending_output_size
      end

      private def ensure_live! : Nil
        raise Error.new("libzstd compat context has been freed") if @freed
        nil
      end

      private def map_result(result : StreamingDecoder::Result,
                             src : InBuffer?) : Result
        status = case result.status
                 when StreamingDecoder::Status::NeedsInput
                   Status::Hint
                 when StreamingDecoder::Status::OutputFull
                   Status::OutputFull
                 when StreamingDecoder::Status::FrameComplete
                   Status::FrameComplete
                 when StreamingDecoder::Status::OpenEnded
                   Status::OpenEnded
                 else
                   raise Error.new("unknown streaming decoder status #{result.status}")
                 end
        hint = suggested_input_size(result, src)
        Result.new(status, hint, result.input_consumed,
          result.output_produced)
      end

      # C return-value hint: 0 for terminal states (`FrameComplete` and
      # `OpenEnded`), and a nonzero parser-specific hint for every
      # nonterminal state (`Hint` and `OutputFull`) mirroring the
      # libzstd contract where zero means the frame is complete. When
      # `src` still holds unconsumed bytes (e.g. output backpressure),
      # their remaining tail is returned so a caller can re-offer them
      # without a 0-progress spin.
      private def suggested_input_size(result : StreamingDecoder::Result,
                                       src : InBuffer?) : Int32
        return 0 if result.terminal?
        if src && src.remaining_size > 0
          return src.remaining_size
        end
        hint = parser_input_hint
        hint > 0 ? hint : FRAME_INPUT_HINT
      end

      # Nonzero input hint for the decoder's current parser state.
      # Partial fixed-size fields report how many bytes remain to
      # complete them; block payloads report the remaining declared
      # payload (one byte for RLE blocks); states without a precise
      # known size fall back to `FRAME_INPUT_HINT`.
      private def parser_input_hint : Int32
        buffered = @decoder.buffered_input_size
        case @decoder.parser_state
        when StreamingDecoder::ParserState::FrameMagic
          buffered > 0 ? Math.max(1, 4 - buffered) : FRAME_INPUT_HINT
        when StreamingDecoder::ParserState::FrameHeader
          Math.max(1, 14 - buffered)
        when StreamingDecoder::ParserState::SkippableSize
          Math.max(1, 4 - buffered)
        when StreamingDecoder::ParserState::SkippablePayload
          FRAME_INPUT_HINT
        when StreamingDecoder::ParserState::BlockHeader
          Math.max(1, 3 - buffered)
        when StreamingDecoder::ParserState::BlockPayload
          block_payload_hint(buffered)
        when StreamingDecoder::ParserState::Checksum
          Math.max(1, 4 - buffered)
        else
          FRAME_INPUT_HINT
        end
      end

      private def block_payload_hint(buffered : Int32) : Int32
        block = @decoder.current_block_size
        return FRAME_INPUT_HINT unless block
        needed = @decoder.current_block_type == BlockType::RLE ? 1_u64 : block
        return FRAME_INPUT_HINT if needed <= buffered.to_u64
        remaining = needed - buffered.to_u64
        remaining > Int32::MAX.to_u64 ? Int32::MAX : remaining.to_i32
      end
    end
  end
end
