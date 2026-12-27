module Zstd
  # Shared status/result vocabulary for `StreamingEncoder::Result` and
  # `StreamingDecoder::Result` (issue #11).
  #
  # Both result structs include this module and implement the abstract
  # `status`, `input_consumed`, `bytes_produced`, and per-status
  # predicate methods. The module supplies the uniform aliases so a
  # generic caller can drive either direction with one vocabulary:
  #
  # | Unified predicate      | Encoder status   | Decoder status   | Meaning |
  # |------------------------|------------------|------------------|---------|
  # | `need_more_input?`     | `NeedMoreInput`  | `NeedsInput`     | All produced output drained; rested awaiting more input. |
  # | `output_full?`         | `NeedMoreOutput` | `OutputFull`     | Output cap filled with output still pending; drain and re-call. |
  # | `flush_complete?`      | `FlushComplete`  | (never)          | `flush` drained; partial block fully emitted. Encoder-only. |
  # | `frame_complete?`      | `FrameComplete`  | `FrameComplete`  | A frame ended cleanly (`Last_Block = 1` + tail delivered). |
  # | `open_ended?`          | (never)          | `OpenEnded`      | Decoder `end_input` accepted an unterminated frame at a flushed block boundary. |
  # | `closed?`              | `Closed`         | (never)          | Encoder `close`/`abandon` sealed the frame (`close` fully drained leaves an open prefix; `abandon` is cancellation and may leave delivered bytes truncated). |
  #
  # Aliases (kept for backward compatibility and cross-direction code):
  # `needs_input?`/`needs_more_input?` == `need_more_input?`,
  # `need_more_output?`/`needs_more_output?` == `output_full?`,
  # `bytes_consumed` == `input_consumed`, and `bytes_produced` ==
  # `output_written` (encoder) / `output_produced` (decoder).
  #
  # `operation_complete?` (alias `drained?`) is true exactly when the
  # call is *not* backpressured (`!output_full?`): either it rested
  # awaiting input, finished a flush, completed a frame, ended open,
  # or closed. It is the openrsync "drained/rest" signal: after a
  # `feed`, `operation_complete?` means no output remains to drain
  # before offering the next chunk; when it is false, drain with a
  # fresh buffer (re-offering the unconsumed input tail at
  # `resume_input_offset` on the encoder, or empty input on the
  # decoder) until it becomes true.
  #
  # Errors are never statuses: corruption, unsupported features, and
  # limit violations raise the typed `Zstd::Error` subclasses
  # (`CorruptionError`, `UnsupportedError`, `LimitError`) instead of
  # returning a `Result`.
  module StreamingResult
    # The direction-specific status enum of the including result.
    abstract def status

    # Bytes consumed from the input slice offered to the call.
    abstract def input_consumed : Int32

    # Bytes written into the output buffer offered to the call:
    # `output_written` on `StreamingEncoder::Result`,
    # `output_produced` on `StreamingDecoder::Result`.
    abstract def bytes_produced : Int32

    # True when all output was drained and more input is required
    # (the drained/rest state awaiting the next chunk).
    abstract def need_more_input? : Bool

    # True when the output cap filled while output remains pending.
    # Call again with a fresh output buffer (and the unconsumed input
    # tail / empty input, per direction) to drain.
    abstract def output_full? : Bool

    # True when an encoder `flush` fully drained its partial block.
    # Always false on the decoder, which has no flush operation
    # (its flushed-boundary terminal state is `open_ended?`).
    abstract def flush_complete? : Bool

    # True when a standard frame completed cleanly in this call.
    abstract def frame_complete? : Bool

    # True when the decoder accepted an open (unterminated) frame at
    # a flushed block boundary via `end_input`/`close`.
    # Always false on the encoder.
    abstract def open_ended? : Bool

    # True when the encoder `close`/`abandon` sealed the current frame.
    # A fully drained `close` leaves a decodable open-frame prefix;
    # `abandon` is cancellation and may leave previously delivered bytes
    # ending mid-header, mid-block, or mid-checksum. Always false on the
    # decoder.
    abstract def closed? : Bool

    # Alias of `input_consumed`, uniform across both directions.
    def bytes_consumed : Int32
      input_consumed
    end

    # Alias of `need_more_input?` (decoder's historical name).
    def needs_input? : Bool
      need_more_input?
    end

    # Alias of `need_more_input?` (encoder's historical name).
    def needs_more_input? : Bool
      need_more_input?
    end

    # Alias of `output_full?`.
    def need_more_output? : Bool
      output_full?
    end

    # Alias of `output_full?` (encoder's historical name).
    def needs_more_output? : Bool
      output_full?
    end

    # True when the call is not backpressured: no generated output
    # remains to drain (`!output_full?`). Covers the rested awaiting
    # -input state, a completed flush, frame completion, an open end,
    # and sealing. See the module docs for the openrsync mapping.
    def operation_complete? : Bool
      !output_full?
    end

    # Alias of `operation_complete?`: the call drained all output it
    # generated into the caller's buffer (the drained/rest signal).
    def drained? : Bool
      operation_complete?
    end

    # True for terminal statuses: `frame_complete?`, `open_ended?`,
    # or `closed?`. After a terminal result the object must be
    # `reset` before reuse (or, for `frame_complete?` on the decoder,
    # the next frame of a concatenated stream may be fed).
    def terminal? : Bool
      frame_complete? || open_ended? || closed?
    end
  end
end
