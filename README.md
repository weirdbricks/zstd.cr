# zstd.cr

Native Zstandard (RFC 8878) compression and decompression in pure Crystal.
The implementation is written from the public format specification and has no
C bindings or runtime dependency on libzstd.

## Highlights

- Pure Crystal encoder and decoder for standard Zstandard frames.
- Frame parsing and `frame_info` inspection, including skippable frames.
- Raw, RLE, and compressed blocks.
- Decoder supports raw, RLE, and Huffman-compressed literals, FSE sequence
  decoding (predefined, RLE, FSE-compressed, and repeat table modes), repeat
  offsets, frame content size checks, and xxHash64 content checksums.
- Encoder emits standard frames with raw, RLE, and LZ77 compressed blocks
  (raw, RLE, or Huffman-compressed literals plus LZ77 sequences encoded with
  per-symbol-type FSE table selection — repeat of the previous block's table,
  RLE for single-symbol streams, predefined tables, or custom normalized
  tables written as FSE table descriptions — including repeat-offset codes
  1..3 whenever they resolve to the match offset), with optional content
  checksum. Frames from the encoder are readable by the reference `zstd` CLI.
- `decompress_to_io` writes decoded output to any `IO` instead of returning a
  single buffer.
- Bounded-output streaming encoder/decoder (`Zstd::StreamingEncoder`,
  `Zstd::StreamingDecoder`) with resumable output caps, arbitrary input
  chunking, flush boundaries, and open (never-finalized) frames, plus a
  libzstd-shaped compatibility adapter (`Zstd::LibZstd`) for porting
  openrsync-style `ZstdEncoder`/`ZstdDecoder` loops. See
  [Streaming](#usage) and the lifecycle/open-frame contract below.

## Installation

Add the shard to `shard.yml`. Pin the released tag `v0.1.1` (which matches
`version: 0.1.1` in this repo's `shard.yml`) for reproducible installs:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.1.1
```

Or accept compatible releases with a version constraint instead:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    version: ~> 0.1.1
```

Then run `shards install`. See `CHANGELOG.md` for release notes.

## Usage

```crystal
require "zstd"

compressed = Zstd.compress("hello hello hello")
original = Zstd.decompress(compressed)
```

Compress with an explicit level and checksum setting:

```crystal
data = File.read("input.bin").to_slice.dup
compressed = Zstd.compress(data, level: 3, checksum: true)
```

Decompress with limits and checksum verification:

```crystal
original = Zstd.decompress(
  compressed,
  max_size: 16 * 1024 * 1024,
  max_window_size: 8_u64 * 1024 * 1024,
  verify_checksum: true)
```

Write decoded bytes directly to an `IO`:

```crystal
io = IO::Memory.new
written = Zstd.decompress_to_io(compressed, io)
```

Inspect a frame header:

```crystal
info = Zstd.frame_info(compressed)
info.window_size         # => UInt64
info.dictionary_id       # => UInt32?
info.frame_content_size  # => UInt64?
info.single_segment?     # => Bool
info.content_checksum?   # => Bool
info.descriptor          # => UInt8
info.header_size         # => Int32
```

Check for a skippable frame magic:

```crystal
Zstd.skippable_frame?(0x184D2A50_u32) # => true
```

Reusable encoder and decoder objects:

```crystal
encoder = Zstd::Encoder.new(level: 3, checksum: true)
decoder = Zstd::Decoder.new(
  max_size: 16 * 1024 * 1024,
  max_window_size: 8_u64 * 1024 * 1024,
  verify_checksum: true)

compressed = encoder.compress(data)
original = decoder.decompress(compressed)

io = IO::Memory.new
decoder.decompress_to_io(compressed, io)
```

Streaming compression with bounded output buffers (arbitrary input
chunking, flush boundaries, backpressure). The loop below is complete:
it feeds a whole transfer of files in at most 16,383-byte
(`MAX_DATA_COUNT`, openrsync's chunk cap) input chunks into a
16,383-byte output buffer, flushes after each file, and never resets
the encoder between files:

```crystal
require "zstd"

MAX_DATA_COUNT = 16_383 # openrsync's per-chunk cap

encoder = Zstd::StreamingEncoder.new(level: 3, checksum: false)
wire = IO::Memory.new
out_buf = Bytes.new(MAX_DATA_COUNT)

files.each do |file| # Array(Bytes), in transfer order
  offset = 0
  while offset < file.size
    take = Math.min(MAX_DATA_COUNT, file.size - offset)
    chunk = file[offset, take]
    consumed = 0
    while consumed < chunk.size
      # Re-offer the unconsumed tail at `resume_input_offset`
      # (== `input_consumed`) until the chunk is taken. While output is
      # pending, `feed` consumes no input and only drains, so
      # re-offering the unchanged tail is correct (`Bytes.empty` to
      # drain is equally accepted).
      result = encoder.feed(chunk[consumed, chunk.size - consumed], out_buf)
      wire.write(out_buf[0, result.output_written]) if result.output_written > 0
      consumed += result.resume_input_offset
      if result.input_consumed == 0 && result.output_written == 0
        raise "encoder stalled"
      end
    end
    offset += take
  end

  # Per-file flush boundary: emit buffered input as a non-final block
  # (`Last_Block = 0`) and drain it now, without ending the frame or
  # resetting state -- LZ77 history, repeat offsets, sequence tables,
  # and checksum carry into the next file. Repeat while
  # `output_full?`/`need_more_output?` (completed flush: `flush_complete?`);
  # flushing with nothing buffered is a no-op `FlushComplete`.
  loop do
    result = encoder.flush(out_buf)
    wire.write(out_buf[0, result.output_written]) if result.output_written > 0
    break unless result.needs_more_output?
    raise "flush stalled" if result.output_written == 0
  end
end
```

To instead end the transfer with a standalone complete frame, `finish`
writes the final block (`Last_Block = 1`) plus the optional checksum;
repeat it with a fresh buffer while `needs_more_output?` until
`result.frame_complete?`, then call `encoder.reset` to reuse the
encoder for another frame:

```crystal
loop do
  result = encoder.finish(out_buf)
  wire.write(out_buf[0, result.output_written]) if result.output_written > 0
  break if result.frame_complete?
  raise "finish stalled" if result.output_written == 0
end
encoder.reset
```

Per-call fields and further controls:

```crystal
encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
out_buf = Bytes.new(16 * 1024)

# "continue": absorbs input, encoding each full 128 KiB block.
# The output slice size is this call's cap: at most that many bytes are
# written, always a prefix of the unlimited-cap byte stream. When
# `result.needs_more_output?`, resume at `result.resume_input_offset`
# (== `result.input_consumed`): re-offer
# `chunk[result.resume_input_offset, ...]` -- while output is pending a
# `feed` consumes no input and only drains, so re-offer the tail
# unchanged (or pass empty input) until the drain completes.
result = encoder.feed(chunk, out_buf)
result.input_consumed       # => bytes taken from `chunk`
result.bytes_consumed        # => same (uniform alias)
result.resume_input_offset  # => resume cursor into `chunk` (== input_consumed)
result.output_written       # => bytes written into `out_buf` (<= out_buf.size)
result.bytes_produced        # => same (uniform alias)
result.status               # => Zstd::StreamingEncoder::Status
                              #    NeedMoreInput (= NeedsInput) |
                              #    NeedMoreOutput (= OutputFull) |
                              #    FlushComplete | FrameComplete | Closed
result.need_more_input?     # => true when all input was taken and nothing is pending (drained/rest)
result.needs_more_input?    # => historical alias of need_more_input?
result.output_full?         # => true when the cap filled with output pending (backpressure)
result.need_more_output?    # => alias of output_full?
result.needs_more_output?   # => historical alias of output_full?
result.flush_complete?      # => true when a `flush` drained its partial block
result.frame_complete?      # => true when `finish` completed the frame
result.closed?              # => true when `close`/`abandon` sealed an open frame
result.open_ended?          # => always false on the encoder (decoder-only state)
result.operation_complete?  # => true unless output_full? (the drained/rest signal)
result.drained?             # => alias of operation_complete?
result.terminal?            # => true for FrameComplete / Closed
encoder.pending_output_size # => bytes still buffered internally
encoder.pending_input_size  # => input buffered but not yet encoded
encoder.history_size        # => retained LZ77 history (<= window_size)
encoder.repeat_offsets      # => {Int32, Int32, Int32} repeat-offset slots
encoder.finished?           # => frame finished (via `finish`) or sealed
encoder.closed?             # => sealed open by `close`/`abandon`
encoder.total_input_size    # => UInt64 bytes accepted in this frame
encoder.total_output_size   # => UInt64 bytes delivered in this frame

# Explicit per-call cap smaller than the buffer (leaves the rest of
# `out_buf` untouched; `ArgumentError` if outside `0..out_buf.size`, raised
# before anything is consumed or written):
encoder.feed_into(chunk, out_buf, 4096)  # flush_into / finish_into / close_into likewise

# `flush`/`finish`/`close` consume no input (resume offset always 0);
# repeat the same call while `needs_more_output?`.
encoder.flush(out_buf)
encoder.finish(out_buf)
encoder.reset
```

Compressing a large incompressible input through a 16,383-byte (or even
1-byte) cap produces byte-identical output to an unlimited buffer;
partial writes never duplicate or drop bytes. Output is delivered into
the caller's slice from the encoder's internal pending-output buffer,
which holds at most one block until drained; input is copied into
internal pending-input state as it is consumed, so callers may reuse
their input slice once a call returns.

```crystal
encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
encoder.window_size # => 8388608_u64 by default
# Smaller declared window (history/offsets bounded by it):
# Zstd::StreamingEncoder.new(window_size: 65_536_u64) # or window_log: 16
```

End a session *without* finalizing the frame — no `Last_Block = 1`
block and no checksum are written — with `close`/`abandon`:

```crystal
# "close": flushes any buffered input as a non-final block, drains
# pending output into `out_buf` (repeat while `needs_more_output?`), then
# seals the encoder. The emitted bytes are an open frame prefix that
# a `Zstd::StreamingDecoder` can decode incrementally via `feed`;
# framing stays unterminated, so a decoder `finish` still reports
# truncation (use the decoder's `end_input`/`close` instead, below).
# After sealing, `feed`/`flush`/`finish` raise `Zstd::Error`; `reset`
# to reuse. Repeating `close` after sealing is a no-op returning
# `Closed` with zero counts; `close` after `finish` is a no-op
# returning `FrameComplete`.
encoder.close(out_buf) # => Closed once drained (see `result.closed?`)

# "abandon": seals immediately, discarding buffered input and any
# undrained pending output, emitting nothing further. The bytes
# already delivered end at the last completed block boundary.
# Abandoning an already-finished encoder is a no-op returning
# `FrameComplete`.
encoder.abandon
```

The encoder keeps LZ77 history (a sliding window spanning blocks and
`feed` calls), repeat-offset,
checksum, and frame-header state across calls, so feeding one byte at a
time produces byte-identical output to feeding large chunks. Matches
may reach back across 128 KiB block boundaries into earlier blocks,
but the retained history is trimmed after each block to the most
recent `window_size` bytes — never more than the declared window
(memory stays bounded by the window; see `encoder.history_size`) —
and emitted offsets never exceed that window. History is per frame:
`reset` clears it (as do `close`/`abandon` when sealing), so matches
never reference a previous frame. Frame
headers use an unknown content size (non-single-segment with a window
descriptor; FCS flag 0 and no Frame_Content_Size field). By default the
window descriptor declares an 8 MiB (8388608-byte) window, the largest
this encoder supports; `window_size:` (bytes) or `window_log:`
(base-2 exponent) configure a smaller declared window (1 KiB to 8 MiB;
exactly one may be given), rounded up to the nearest representable
window-descriptor value and exposed as `encoder.window_size`. Match
emission never exceeds the declared window. IO overloads (`feed(input, io)`,
`flush(io)`, `finish(io)`, `close(io)`) and `compress_to_io(input, output, chunk_size:)` stream
without holding either side in memory.

Streaming decompression with arbitrary input chunks and bounded output.
The loop below is complete: it re-chunks a received wire stream into
at most 16,383-byte input pieces, decodes into a 16,383-byte output
buffer, re-offers each chunk's unconsumed tail, and drains pending
output after every file boundary:

```crystal
require "zstd"

MAX_DATA_COUNT = 16_383

decoder = Zstd::StreamingDecoder.new(verify_checksum: true)
received = IO::Memory.new
out_buf = Bytes.new(MAX_DATA_COUNT)

# Feed one received wire slice (e.g. one flushed file's bytes, or any
# re-chunking of the stream -- chunk boundaries may fall inside a
# frame header, block header, literals/sequences section, bitstream,
# or trailing checksum):
def decode_slice(decoder, received, slice, buffer)
  offset = 0
  while offset < slice.size
    take = Math.min(MAX_DATA_COUNT, slice.size - offset)
    chunk = slice[offset, take]
    consumed = 0
    while consumed < chunk.size
      result = decoder.feed(chunk[consumed, chunk.size - consumed], buffer)
      received.write(buffer[0, result.output_produced]) if result.output_produced > 0
      consumed += result.input_consumed
      if result.input_consumed == 0 && result.output_produced == 0
        raise "decoder stalled"
      end
    end
    offset += take
  end
  # Drain decoded output still pending after the last input byte.
  while decoder.pending_output_size > 0
    result = decoder.next_output(buffer)
    received.write(buffer[0, result.output_produced]) if result.output_produced > 0
    raise "decoder drain stalled" if result.output_produced == 0
  end
end

slices.each { |slice| decode_slice(decoder, received, slice, out_buf) }
```

At end of connection, terminate the decode in one of two ways (repeat
the ending call with a fresh buffer while its status is `OutputFull`):

```crystal
# Strict: requires complete frames. Raises `CorruptionError` on an
# unterminated (open) frame, a truncated header/block/bitstream, a
# partial checksum, an empty stream, or any trailing partial frame.
# Returns `Status::FrameComplete` (`result.frame_complete?`).
loop do
  result = decoder.finish(out_buf)
  received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
  break unless result.output_full?
  raise "finish stalled" if result.output_produced == 0
end

# On a fresh decoder fed the same bytes, the open-frame form instead:
loop do
  result = decoder.end_input(out_buf) # `close(out_buf)` is an alias
  received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
  break unless result.output_full?
  raise "end_input stalled" if result.output_produced == 0
end
result.status        # => Status::OpenEnded when the stream's last
                     #    block was a flushed non-final block, or
                     #    Status::FrameComplete at a clean frame end
result.open_ended?   # => predicate form; also `decoder.open_ended?`
decoder.finished?    # => true after either ending succeeds
decoder.reset        # required before reuse after finish/end_input/error
```

`decompress_chunk(input, max_output:)` is a convenience wrapper that
loops `feed` internally over bounded buffers and returns all output a
chunk produces (raising on malformed input, like `feed`):

```crystal
decoder.decompress_chunk(chunk, max_output: 4096) # => Bytes
```

`StreamingDecoder::Result` fields and predicates: `input_consumed`
(`bytes_consumed` alias), `output_produced` (`bytes_produced` alias),
`status` (`NeedsInput` (= `NeedMoreInput`) / `OutputFull`
(= `NeedMoreOutput`) / `FrameComplete` / `OpenEnded`), `need_more_input?`
(alias `needs_input?` / `needs_more_input?`), `output_full?` (alias
`need_more_output?` / `needs_more_output?`), `frame_complete?`,
`open_ended?`, `operation_complete?`/`drained?`, `terminal?`, plus
`flush_complete?`/`closed?` (always false on the decoder, for generic
both-directions code). When `OutputFull`, call
`next_output(out_buf)` (or `feed(Bytes.empty, out_buf)`) with a fresh buffer
before offering more input; `NeedsInput` means all produced output was
drained and more compressed bytes are required; `FrameComplete` means
a standard frame just ended cleanly (more frames may follow in the
same stream).

#### Streaming status/result model (both directions)

Every `feed`/`flush`/`finish`/`close` (encoder) and
`feed`/`next_output`/`finish`/`end_input` (decoder) call returns a
`Result` pairing a `status` with byte counts (`input_consumed`,
`output_written` on the encoder / `output_produced` on the decoder;
uniform aliases `bytes_consumed`/`bytes_produced` on both). The two
`Result` structs include the shared `Zstd::StreamingResult` module,
so one predicate vocabulary drives either direction:

| Unified predicate | Encoder status | Decoder status | Meaning |
| --- | --- | --- | --- |
| `need_more_input?` (aliases `needs_input?`, `needs_more_input?`) | `NeedMoreInput` | `NeedsInput` | Drained/rest: no output pending, awaiting more input. |
| `output_full?` (aliases `need_more_output?`, `needs_more_output?`) | `NeedMoreOutput` | `OutputFull` | Backpressure: cap filled, output still pending; drain and re-call. |
| `flush_complete?` | `FlushComplete` | -- (always false) | Encoder `flush` drained its partial block. |
| `frame_complete?` | `FrameComplete` | `FrameComplete` | A frame ended cleanly (final block + tail delivered). |
| `open_ended?` | -- (always false) | `OpenEnded` | Decoder `end_input` accepted an unterminated frame at a flushed block boundary. |
| `closed?` | `Closed` | -- (always false) | Encoder `close`/`abandon` sealed an open frame. |
| `operation_complete?` / `drained?` | `!output_full?` | `!output_full?` | Not backpressured: rested, flushed, framed, open-ended, or closed. |
| `terminal?` | `FrameComplete`/`Closed` | `FrameComplete`/`OpenEnded` | Reset (encoder) / next frame or reset (decoder) before reuse. |

The status enums alias each other's names (`StreamingEncoder::Status::OutputFull == NeedMoreOutput`,
`StreamingDecoder::Status::NeedMoreInput == NeedsInput`, etc.), so
`result.status.output_full?` compiles on either side. Historical
predicate names (`needs_more_input?`, `needs_more_output?`,
`needs_input?`) remain as aliases. Errors are never statuses:
corruption, unsupported features, and limits raise
`Zstd::CorruptionError` / `Zstd::UnsupportedError` /
`Zstd::LimitError`.

Mapping to openrsync's drained/rest semantics: openrsync's loops
drain output until the libzstd call reports nothing left to flush,
then rest until the next chunk. Here that is
`operation_complete?`/`drained?`:

- After `feed`, `output_full?` (== `need_more_output?`) means
  *not* drained: write the produced bytes, then re-call with a fresh
  buffer -- on the encoder re-offering the unconsumed tail at
  `result.resume_input_offset` (no input is consumed until pending
  output drains), on the decoder offering empty input /
  `next_output` -- until `operation_complete?`.
- `need_more_input?` (encoder `NeedMoreInput` / decoder `NeedsInput`)
  is the rested state: offer the next chunk.
- `flush_complete?` marks one flushed block (one openrsync file)
  fully emitted; `frame_complete?` marks the final frame boundary;
  decoder `open_ended?` marks an openrsync-style transfer whose
  sender simply stopped after flushing.

Complete both-directions loop (note `out` is a Crystal keyword, so
the buffer is `out_buf`):

```crystal
# Encode: feed -> drain while output_full? -> rest at need_more_input?
encoder = Zstd::StreamingEncoder.new(checksum: false)
out_buf = Bytes.new(16_383)
chunks.each do |chunk|
  rest = chunk
  until rest.empty?
    result = encoder.feed(rest, out_buf)
    wire.write(out_buf[0, result.output_written]) if result.output_written > 0
    raise "encoder stalled" if result.input_consumed == 0 && result.output_written == 0 && !rest.empty?
    rest = rest[result.resume_input_offset, rest.size - result.resume_input_offset]
    break if result.need_more_input? # drained/rest: chunk fully taken
  end
end
loop do # per-file flush boundary
  result = encoder.flush(out_buf)
  wire.write(out_buf[0, result.output_written]) if result.output_written > 0
  break if result.flush_complete?
  raise "flush stalled" if result.output_written == 0
end

# Decode: feed -> drain while output_full? -> rest at need_more_input?
decoder = Zstd::StreamingDecoder.new(checksum: false)
slices.each do |slice|
  rest = slice
  until rest.empty?
    result = decoder.feed(rest, out_buf)
    received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
    raise "decoder stalled" if result.input_consumed == 0 && result.output_produced == 0
    rest = rest[result.input_consumed, rest.size - result.input_consumed]
    break if result.frame_complete? # boundary; remaining bytes are the next frame
  end
  while decoder.pending_output_size > 0
    result = decoder.next_output(out_buf)
    received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
    raise "decoder drain stalled" if result.output_produced == 0
  end
end
loop do # openrsync-style end: sender flushed and stopped
  result = decoder.end_input(out_buf)
  received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
  break unless result.output_full?
  raise "end_input stalled" if result.output_produced == 0
end
raise "expected open end" unless result.open_ended?
```

Headers, block payloads, and output are handled incrementally
(byte-at-a-time input and tiny output buffers work), history is
bounded by the frame window (`decoder.history_size`, alias
`buffered_history_size`; `decoder.current_window_size`,
`decoder.current_frame_decoded`, `decoder.pending_output_size`,
`decoder.buffered_input_size`, `decoder.total_produced`,
`decoder.frames_completed`, `decoder.parser_state`,
`decoder.current_block_last?`/`current_block_type`/`current_block_size`),
and checksums/FCS limits are tracked per frame. `frame_header` /
`frame_info` expose the in-progress frame's parsed header fields
(`nil` before the header completes, between frames, and after the
frame completes).

#### Frame lifecycle: `flush` vs `finish` vs `close`

| Operation | Encoder effect | Wire effect | Decoder counterpart |
| --- | --- | --- | --- |
| `feed` / `Continue` | Absorb input; encode each full block as it fills | `Last_Block = 0` blocks only | `feed` (`NeedsInput`/`OutputFull`/`FrameComplete`) |
| `flush` / `Flush` | End the current block at a partial boundary; frame and all per-frame state continue | One non-final block (`Last_Block = 0`) | Receiver can consume that file's bytes immediately via `feed`/`next_output` |
| `finish` / `End` | Write final block + optional checksum; frame complete; `reset` before reuse (`finish` again is a no-op `FrameComplete`) | `Last_Block = 1` (+ 4-byte checksum if enabled) | `finish` (strict) / `end_input` at a clean boundary both accept |
| `close` (encoder) | Flush buffered input as a non-final block, drain, then seal; no final block, no checksum; `feed`/`flush`/`finish` then raise `Error` | Open frame prefix ending at a block boundary | `end_input`/`close` accepts (`OpenEnded`); `finish` rejects as truncated |
| `abandon` (encoder) | Seal immediately, discarding buffered input and undrained output; emits nothing further | Prefix ending at the last completed block boundary | `end_input`/`close` accepts if that boundary is a flushed block boundary (`OpenEnded`) |
| `reset` | Discard any in-progress frame/output and start fresh (same level/checksum/window); required after `finish`/`close`/`abandon` before reuse | -- | `reset` likewise required after `finish`/`end_input`/`close`/errors before reuse |

Open-frame decoder behaviour, explicitly:

- A freshly fed open frame is indistinguishable from a frame still in
  progress while decoding: `feed` returns `NeedsInput`/
  `OutputFull`, and at a clean frame end `FrameComplete`. Only
  `end_input`/`close` at end-of-stream can conclude the stream ended
  open, returning `Status::OpenEnded` (and `decoder.open_ended?` /
  `decoder.finished?` become true).
- `end_input`/`close` accept an open frame only when input ends
  exactly at a flushed block boundary: the decoder is awaiting the
  next block header with no buffered bytes, all complete blocks are
  decoded and drained, and the frame's last completed block had
  `Last_Block = 0` (or it is a header-only open frame / a frame whose
  content begins with an empty non-final block). No checksum and no
  FCS equality are required for an open end, even when the header sets
  the checksum flag or declares a frame content size (decoding *more*
  than a declared FCS still raises immediately, while blocks decode).
- `end_input`/`close` still raise `CorruptionError` for an empty
  stream (no input ever fed), partial frame magic/header/skippable
  frame, a partial block header (1-2 bytes), a block payload shorter
  than its header declares (including internally truncated compressed
  bitstreams), and a partial content checksum after a final block.
- Strict `finish` accepts only complete frames: it raises
  `CorruptionError` for every open/truncated case above, including a
  well-formed open frame from `StreamingEncoder#flush`/`#close`. Use
  `finish` when the sender is expected to have sent `End`;
  `end_input`/`close` when the sender is an openrsync-style encoder
  that flushes and simply stops.
- After a successful `finish`/`end_input`/`close`, `feed`/`next_output`
  raise `Zstd::Error` until `reset`; repeating the ending call is a
  no-op returning the same terminal status with zero counts.

#### openrsync-compatible wire contract

openrsync keeps one persistent compression context for a whole
transfer: it feeds file contents in chunks of at most `MAX_DATA_COUNT`
(16,383) bytes, calls `ZSTD_e_flush` after every file so the receiver
can consume that file's data immediately, and never sends `ZSTD_e_end`
-- the frame stays open (`Last_Block = 0` blocks only), with the
header, LZ77 history, repeat offsets, FSE tables, and checksum state
carried across files (no per-file reset or new frame). This shard
reproduces that contract:

- Encoder: one `Zstd::StreamingEncoder` for the whole transfer. Feed
  each file in <= 16,383-byte chunks (see the bounded loop above),
  `flush` after each file and drain it into <= 16,383-byte output
  buffers, and do **not** `reset` between files. At transfer end,
  either leave the frame open: `close(out_buf)` (flush + seal, no final
  block/checksum) or simply stop emitting after the last `flush`
  (`abandon` if discarding a buffered tail); or, if the peer expects a
  standalone frame, `finish(out_buf)` (final block + checksum) and
  `reset`. A `close`-terminated stream is an open frame prefix: do
  not hand it to one-shot `Zstd.decompress` expecting success --
  `finish`-terminate first, or decode it with the streaming decoder's
  `end_input`.
- Decoder: one `Zstd::StreamingDecoder` for the whole transfer. Feed
  wire bytes in any chunking (down to 1 byte), drain with
  `next_output` when `OutputFull`, and do **not** `reset` between
  files. When the connection closes, `end_input`/`close` and expect
  `Status::OpenEnded` (`result.open_ended?`, `decoder.open_ended?`);
  a peer that did `finish` instead yields `Status::FrameComplete`
  from the same calls. Strict `finish` on the open stream raises
  `CorruptionError` -- that is the expected signal that the frame was
  never finalized, not data loss (every flushed block was already
  delivered by `feed`/`next_output`).
- Backpressure either side: input chunks and output buffers may be as
  small as 1 byte and as the resume cursors dictate (`feed_into` /
  `flush_into` / `finish_into` / `close_into` with an explicit cap;
  on the decoder, an output buffer smaller than the decoded block
  just yields `OutputFull` repeatedly). Output is a prefix of the
  unlimited-cap stream, so re-chunking the wire at 16,383 bytes (or
  any size) never changes the decoded bytes.
- `spec/openrsync_wire_spec.cr` pins this contract (shared context
  across files, flush boundaries, never-finalized transfers, arbitrary
  re-chunking, tiny caps, `LibZstd` persistent contexts, reset reuse
  between transfers).

Errors derive from `Zstd::Error`:

- `CorruptionError` for malformed, truncated, or checksum-mismatched input,
  including invalid magic and trailing garbage after a frame.
- `UnsupportedError` for features that are not implemented, such as frames
  declaring a nonzero dictionary id.
- `LimitError` for `max_size` or `max_window_size` violations.

```crystal
begin
  Zstd.decompress(compressed, max_size: 1024)
rescue ex : Zstd::LimitError
  # output would exceed the requested limit
end
```

## Support matrix

| Feature | Decoder | Encoder |
| --- | --- | --- |
| Standard frames (RFC 8878) | Yes | Yes |
| Concatenated frames | Yes | n/a |
| Skippable frames | Yes (skipped) | n/a |
| Raw blocks | Yes | Yes |
| RLE blocks | Yes | Yes |
| Compressed blocks | Yes | Yes |
| Raw literals | Yes | Yes |
| RLE literals | Yes | Yes |
| Huffman-compressed literals | Yes | Yes (direct tree headers <=128 symbols, FSE-compressed weight headers up to 256 symbols, 1 or 4 streams) |
| Sequences with FSE tables | Yes (predefined, RLE, compressed, repeat) | Yes (predefined, RLE, custom compressed, and repeat modes, chosen per symbol type per block by encoded cost) |
| Repeat offsets | Yes | Yes (codes 1..3 emitted when they resolve to the match offset) |
| Frame content size field | Parsed and checked | Emitted |
| xxHash64 content checksum | Verified when enabled | Optional (`checksum: true` by default) |
| Dictionaries | Raw content and formatted (`0xEC30A437`) dictionaries via `dictionary:`: formatted dictionaries seed Huffman/FSE tables and repeat offsets, validate dictionary IDs, and expose metadata via `Zstd::Dictionary.parse` / `parsed_dictionary` / `dictionary_id` | Raw and formatted dictionaries: history and repeat offsets seeded from dictionary; formatted dictionaries emit the matching frame dictionary ID; frames stay self-describing apart from ID/content matches |
| Streaming input (compress) / output (decompress) | Yes (`StreamingDecoder`: `feed`/`next_output`/`decompress_chunk`/`finish`/`end_input`/`close`, resumable headers/blocks, bounded history) | Yes (`StreamingEncoder`: `feed`/`feed_into`/`flush`/`flush_into`/`finish`/`finish_into`/`close`/`close_into`/`abandon`/`reset`, bounded output cap + resume cursor, IO overloads, `compress_to_io`) |
| Open (never-finalized) frames | Yes (`end_input`/`close` => `Status::OpenEnded` at a flushed block boundary; strict `finish` rejects) | Yes (`flush` per boundary; `close`/`abandon` seal without final block/checksum) |
| Streaming frame header / configurable window | n/a (parses any header; history bounded by declared window, capped by `max_window_size`) | Yes (unknown content size, non-single-segment; `window_size:`/`window_log:` 1 KiB..8 MiB, default 8 MiB, exposed as `#window_size`/`#window_descriptor`/`#window_log`) |
| libzstd-shaped streaming adapter (`Zstd::LibZstd`) | Yes (`Dctx#decompress_stream`/`next_output`/`finish`/`end_input`/`close`) | Yes (`CCtx#compress_stream2` with `EndDirective::Continue/Flush/End`) |
| Capability negotiation (`available?`, level range, `version`/`VERSION`, `SUPPORTS_*`) | Yes | Yes (always available; pure Crystal, no libzstd to load) |
| Incremental checksum / FCS tracking (streaming) | Yes (per-frame XXH64 state + FCS checks; not required at an open end) | Yes (incremental XXH64 across `feed` calls; emitted by `finish` only when `checksum: true`) |
| `decompress_to_io` output streaming | Yes | n/a |

Notes and limitations:

- Raw content dictionaries are supported via `dictionary : Bytes? = nil` on `Zstd.compress`/`decompress`/`decompress_to_io`, `Encoder`/`Decoder`, `StreamingEncoder`/`StreamingDecoder`, and `LibZstd.create_cctx`/`create_dctx` (`CCtx`/`Dctx`). Dictionary bytes are treated as history preceding the frame output: they are never emitted, never counted in output/`max_size`/FCS, and never checksummed. Decoders accept offsets into the dictionary including overlapping copies across the dictionary/output boundary; while decoded output is at or below the frame window, offsets may address the whole dictionary, and the sliding history retains its last `window_size` bytes (after output exceeds the window, dictionary-only offsets raise `CorruptionError`). Encoders seed history from the window-bounded dictionary tail and emit only offsets within the declared window. A missing or wrong dictionary yields a clear `CorruptionError` (e.g. unmatched offset or checksum failure), never out-of-bounds behavior. Dictionary bytes are copied at construction, and `StreamingEncoder#reset` re-seeds them for the next frame. Formatted dictionaries (magic `0xEC30A437`) are parsed by `Zstd::Dictionary.parse` into dictionary ID, Huffman tree, offset/match-length/literal-length FSE tables, three repeat offsets, and content; decoders seed Huffman/FSE tables and repeat offsets per frame so treeless literal blocks, repeat-mode sequence tables, and repeat-offset codes work from the first block, and validate the frame dictionary ID (absent/zero frame ID accepts any supplied dictionary; a nonzero frame ID requires a formatted dictionary with the matching ID; wrong ID raises `CorruptionError`; missing dictionary raises `UnsupportedError`). Encoders accept raw or formatted dictionaries (using content as history and repeat offsets, and emitting the formatted dictionary ID) but do not reuse dictionary entropy tables for emission. `parsed_dictionary`/`dictionary_id` expose metadata; `#dictionary` returns dictionary content.
- The encoder favours a small, clear implementation over ratio: for
  sequences it picks, per symbol type and block, the cheapest of repeat,
  RLE, predefined, or custom normalized FSE tables (accuracy logs up to
  9 for LL/ML and 8 for offsets), in both the one-shot and streaming
  encoders. Huffman-compressed literals cover the full 0-255 byte
  range: alphabets ending at or below symbol 128 use direct tree
  headers and larger alphabets (up to 256 symbols) use FSE-compressed
  weight headers (accuracy log 6), in 1 or 4 streams, selected against
  raw/RLE by actual section size in both encoders (raw literals are
  the fallback). Its output is a valid standard frame and decompresses
  with libzstd/zstd CLI, but compressed sizes are typically larger
  than libzstd's, especially at higher levels.
- Levels select match-search effort; the default is `3`, and the spec
  suite exercises `-5`, `0`, `1`, `3`, `9`, and `19`. Level tuning is
  not identical to libzstd's level scale. Levels outside
  `-131072..22` raise `ArgumentError` when constructing an encoder
  (levels are **not clamped** the way libzstd clamps -- see the
  `Differences from libzstd` section below).
- `max_size` defaults to `nil` (no output size limit) and
  `max_window_size` defaults to 128 MiB. Pass explicit limits when
  decoding untrusted input.
- The one-shot API operates on in-memory `Bytes`; `Zstd::StreamingEncoder`
  additionally streams compression with bounded output buffers, and
  `Zstd::StreamingDecoder` streams decompression from arbitrarily
  chunked input into bounded output buffers. Only complete frames can
  be consumed by one-shot `Zstd.decompress` (it rejects open-frame
  prefixes); use the streaming decoder's `end_input`/`close` for an
  open frame, or `finish` the encoder first.

## Differences from libzstd

This is a pure-Crystal reimplementation of the RFC 8878 wire format,
not a binding:

- No C bindings, no vendored C code, and no dynamic loading
  (`dlopen`/`LibZstd`-style symbol resolution): `require "zstd"` is
  the whole integration, and `Zstd.available?` is always `true` --
  there is no "libzstd not found" failure mode, link step, or unload
  path. `Zstd.version`/`Zstd::VERSION` is this shard's version, not a
  libzstd version.
- Mirrored streaming API, different language mechanics: contexts are
  ordinary Crystal objects (`StreamingEncoder`/`StreamingDecoder`, or
  the libzstd-shaped `Zstd::LibZstd::CCtx`/`Dctx`); calls raise
  `Zstd::Error` subclasses (and record them in `LibZstd`'s
  `last_error`) instead of returning negative error codes; there are
  no pointers and no `ZSTD_CCtx_setParameter` enum parameters
  (level/checksum/window are constructor keywords or `set_level`),
  and `free`/`destroy` are plain idempotent marks, not memory
  management.
- Checksum default differs: `Encoder`/`StreamingEncoder`/
  `LibZstd.create_cctx` default `checksum: true`, whereas libzstd
  defaults the frame content checksum off. Pass `checksum: false` to
  mirror libzstd defaults (the openrsync port does this).
- Levels are not clamped: libzstd silently clamps out-of-range
  levels; here any level outside `-131072..22`
  (`Zstd.min_level..Zstd.max_level`,
  `Zstd::LibZstd.min_clevel..max_clevel`) raises `ArgumentError` at
  construction/`set_level`. Clamp explicitly
  (`level.clamp(Zstd.min_level, Zstd.max_level)`) if C-style clamping
  is wanted. Level *meaning* (match-search effort) also differs from
  libzstd's scale, so ratios/speeds at a given level are not
  comparable.
- Open frames are a first-class, documented state here (matching
  senders that flush and stop, such as openrsync), rather than an
  accident of never calling `ZSTD_e_end`: encoder `close`/`abandon`
  seal without a final block or checksum, and the decoder reports
  `Status::OpenEnded` only from `end_input`/`close` at a flushed block
  boundary while strict decoder `finish` still rejects the same bytes
  as truncated. See the lifecycle table above.
- Streaming headers are constrained: `StreamingEncoder` always emits
  an unknown-content-size, non-single-segment frame header with a
  window descriptor (1 KiB..8 MiB, default 8 MiB) -- total size is
  not known up front. The one-shot `Encoder` emits a known frame
  content size. Neither encoder supports parameters such as pledged
  source size or dictionaries.
- Output-size recommendations mirror the shape but not the numbers:
  `LibZstd.cstream_out_size` is 131,591 and `dstream_out_size` is
  131,072 (one 128 KiB block) here; any caller buffer size, down to
  1 byte, is accepted by the streaming APIs regardless.

## libzstd-shaped streaming compatibility adapter

`src/zstd/libzstd_compat.cr` provides `Zstd::LibZstd`, a small adapter
over `StreamingEncoder`/`StreamingDecoder` that mirrors the libzstd C
streaming API (issue #14), for porting code written against libzstd —
notably openrsync's `ZstdEncoder`/`ZstdDecoder` — with minimal
mechanical changes. It is pure Crystal: contexts are ordinary objects,
not C allocations.

```crystal
require "zstd" # pulls in zstd/libzstd_compat via src/zstd.cr

cctx = Zstd::LibZstd.create_cctx(level: 3)
out_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(Zstd::LibZstd.cstream_out_size))
inn = Zstd::LibZstd::InBuffer.new(chunk)
remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::Continue)
remaining = cctx.compress_stream2(out_buf, Zstd::LibZstd::InBuffer.new(Bytes.empty),
  Zstd::LibZstd::EndDirective::Flush) # repeat while > 0
remaining = cctx.compress_stream2(out_buf, inn, Zstd::LibZstd::EndDirective::End)
cctx.free

dctx = Zstd::LibZstd.create_dctx
dout_buf = Zstd::LibZstd::OutBuffer.new(Bytes.new(Zstd::LibZstd.dstream_out_size))
dinn = Zstd::LibZstd::InBuffer.new(compressed)
result = dctx.decompress_stream(dout_buf, dinn) # repeat while !result.frame_complete?
result.suggested_input_size # => 0 at frame completion, like the C return
dctx.free
```

Name mapping: `ZSTD_createCCtx`/`ZSTD_freeCCtx`/`ZSTD_CCtx_setParameter`
→ `LibZstd.create_cctx`/`CCtx#free`/`CCtx#set_level`;
`ZSTD_createDCtx`/`ZSTD_freeDCtx` → `LibZstd.create_dctx`/`Dctx#free`;
`ZSTD_compressStream2(ctx, out, in, directive)` →
`CCtx#compress_stream2(dst, src, directive)`;
`ZSTD_decompressStream(ctx, out, in)` → `Dctx#decompress_stream(dst, src)`;
`ZSTD_inBuffer`/`ZSTD_outBuffer` → `LibZstd::InBuffer`/`OutBuffer`;
`ZSTD_e_continue`/`_e_flush`/`_e_end` → `EndDirective::Continue/Flush/End`;
`ZSTD_minCLevel`/`ZSTD_maxCLevel` → `LibZstd.min_clevel`/`max_clevel`
(`-131072..22`, matching this library's validation);
`ZSTD_DStreamOutSize`/`ZSTD_CStreamOutSize` → `LibZstd.dstream_out_size`
(131072, also `Dctx#dstream_out_size`)/`cstream_out_size` (131591);
`ZSTD_isError`/`ZSTD_getErrorName` → `LibZstd.is_error(err)`/
`LibZstd.get_error_name(err)` over the exception recorded in
`ctx.last_error` (mapping: `CorruptionError` → "Corrupted block
 detected", `UnsupportedError` → "Unsupported frame parameter",
`LimitError` → "Frame requires too much memory for decoding",
other `Zstd::Error` → "Unknown frame descriptor", `nil` → "No error
detected").

Semantics mapping (matching libzstd):

- `compress_stream2` consumes `src.data[src.pos...src.size]` and writes
  into `dst.data[dst.pos...dst.size]`, advancing both `pos` fields.
  It returns bytes remaining to flush: `> 0` while any flush/end output
  is still buffered internally (repeat the call with a fresh/rewound
  output window), `0` when the directive is fully drained — for
  `End`, when the final block and checksum have been emitted and the
  frame is complete. `End` may be called with input still in `src`;
  it absorbs it first (respecting backpressure) and only finishes
  once `src` is drained, exactly like `ZSTD_e_end`. `Flush` ignores
  `src` (re-offer any input passed with it afterwards). Nonzero
  `pos` is honored: a call never writes before `dst.pos` or reads
  before `src.pos`.
- `decompress_stream` returns a `Dctx::Result` instead of the single
  C return value: `status` distinguishes `FrameComplete` (clean frame
  end; `suggested_input_size == 0` mirrors the C `0` return),
  `OutputFull` (window filled — call again with empty `src`),
  `Hint` (more input needed; `suggested_input_size` is the next-size
  hint, `Dctx::FRAME_INPUT_HINT` before any input), and `OpenEnded`
  (only from `end_input`/`close`). Unconsumed input stays in `src`
  (`src.pos` stops at the consumed prefix) for re-offering.
- Contexts are reusable: `reset` starts a new frame/stream with the
  same level/limits (required after `End`, after `Dctx#finish`, and
  after errors); `set_level` applies to the next frame and raises
  `Error` mid-frame (call `reset` first). `free`/`destroy` release a
  context; operations on a freed context raise `Zstd::Error`.
  Malformed input *raises* the `Zstd::Error` subclass and records it
  in `last_error` (instead of returning an error code), so C-style
  `if (ZSTD_isError(ret))` checks become
  `if (LibZstd.is_error(ctx.last_error))` in a `rescue` block.
- Convenience `Bytes` overloads of both stream functions build
  temporary pos-0 buffers; partial progress is then in
  `ctx.last_input_consumed`/`last_output_written`. Prefer the struct
  form when cursors must persist across calls.
- Level bounds are *not* clamped like libzstd: `create_cctx`/`set_level`
  raise `ArgumentError` outside `min_clevel..max_clevel` (check the
  helpers first if C clamping behavior matters), and the checksum
  defaults *on* here (pass `checksum: false` to mirror libzstd).

### Porting openrsync's `ZstdEncoder`/`ZstdDecoder`

openrsync's wrappers are thin loops over `ZSTD_compressStream2` /
`ZSTD_decompressStream`, so the port is mechanical:

- Replace `ZSTD_createCCtx()` + `ZSTD_CCtx_setParameter(level)` setup
  with `Zstd::LibZstd.create_cctx(level: level, checksum: false)`
  (checksum off to match libzstd's default-off; `set_level` covers
  later parameter changes).
- Replace the `ZSTD_inBuffer`/`ZSTD_outBuffer` locals with
  `Zstd::LibZstd::InBuffer.new(bytes)` / `OutBuffer.new(buffer)`;
  the `.pos`/`.size` advances map 1:1, and the existing
  "loop while return > 0 / frame not complete" structure carries
  over unchanged (for decode, test `result.frame_complete?` where
  the C code tested `ret == 0`, and `result.output_full?` for the
  empty-input drain).
- Replace `ZSTD_e_continue`/`ZSTD_e_flush`/`ZSTD_e_end` arguments with
  `Zstd::LibZstd::EndDirective::Continue/Flush/End`; note the adapter
  (like this engine) accepts input together with `End`, so the
  final chunk needs no separate `Continue` pass first.
- openrsync's sender-side shape maps 1:1 onto the native streaming
  API too, with no adapter at all: one persistent
  `Zstd::StreamingEncoder` (`checksum: false` to match libzstd's
  default-off), `feed` in <= 16,383-byte chunks with the
  `resume_input_offset` cursor, `flush` after each file, no `reset`
  between files, and `close` (open seal) instead of `finish` at
  transfer end unless a standalone complete frame is wanted. The
  receiver-side shape likewise maps onto one persistent
  `Zstd::StreamingDecoder`: `feed`/`next_output` per wire slice and
  `end_input`/`close` at connection close, expecting
  `Status::OpenEnded`. Prefer the adapter only when existing
  `ZstdEncoder`/`ZstdDecoder` loop bodies (buffer `pos` cursors,
  `compress_stream2` return counts) should stay verbatim; prefer the
  native types for new code.
- Replace `ZSTD_freeCCtx`/`ZSTD_freeDCtx` with `ctx.free` in the
  wrapper's close/destructor path.
- Replace `ZSTD_isError(ret)` guards with a `rescue ex : Zstd::Error`
  around the stream calls using `Zstd::LibZstd.get_error_name(ex)`
  for the log message; call `ctx.reset` before reuse after an error.
- openrsync's encoder never sends `ZSTD_e_end` (it flushes blocks and
  stops); the matching decode end is `Dctx#end_input`/`#close`
  (`Status::OpenEnded`) instead of the strict `Dctx#finish`, which
  still requires complete frames. `Dctx` also exposes `next_output`,
  `frame_info`, `history_size`, and `pending_output_size`
  pass-throughs, and its `Result` carries `input_consumed` /
  `output_produced` counts plus `needs_input?` alongside
  `suggested_input_size`.

Deterministic specs for all of the above live in
`spec/libzstd_compat_spec.cr`; the openrsync wire contract (native
*and* adapter forms) is pinned in `spec/openrsync_wire_spec.cr`.

## Capability negotiation and migrating from a dynamic libzstd loader

Consumers that used to probe for a system libzstd at runtime (for
example via `openrsync-crystal-core`'s dynamic lib loader) can
negotiate unconditionally with this library — there is nothing to
load, so availability is a constant answer, not a probe result:

```crystal
Zstd.available?        # => true (always; pure Crystal, no libzstd)
Zstd.min_level         # => -131072 (inclusive)
Zstd.max_level         # => 22 (inclusive)
Zstd.default_level     # => 3
Zstd.version           # => Zstd::VERSION (this shard's version, not libzstd's)
Zstd::SUPPORTS_STREAMING      # => true (compiled in, not feature-detected)
Zstd::SUPPORTS_LIBZSTD_COMPAT # => true
```

`min_level`/`max_level` are derived from the shared
`Zstd::MIN_LEVEL`/`MAX_LEVEL` constants in `src/zstd/constants.cr`
(the same constants `Encoder`/`StreamingEncoder` validate against
and `LibZstd.min_clevel`/`max_clevel` report), so the helpers can
never drift from the accepted range. Specs live in
`spec/capabilities_spec.cr`.

### openrsync migration notes

openrsync-crystal-core currently resolves libzstd dynamically and
skips its zstd tests/behaviour when the library is absent. Against
this shard the migration is:

- Delete the dynamic lib loader (`LibZstd`/`dlopen`-style binding
  resolution, `ZSTD_isError`-on-load checks, and any
  "libzstd not found" fallback path); add `zstd` as a normal shard
  dependency pinned to the released tag and `require "zstd"`:

  ```yaml
  dependencies:
    zstd:
      github: weirdbricks/zstd.cr
      tag: v0.1.1
  ```

  (The dependency pin above targets the released tag; update the
  consumer's `shard.yml` accordingly.)
- Replace the loader's availability probe with `Zstd.available?`
  (always `true`), and remove every skip conditioned on libzstd
  presence (`skip "libzstd not available" unless ...` and friends):
  the zstd specs now run unconditionally.
- Replace `ZSTD_minCLevel()`/`ZSTD_maxCLevel()` queries with
  `Zstd.min_level`/`Zstd.max_level` (or the adapter's
  `Zstd::LibZstd.min_clevel`/`max_clevel` — same values). Where the
  old code clamped a user level into the libzstd range, clamp with
  those helpers, e.g. `level.clamp(Zstd.min_level, Zstd.max_level)`;
  where it passed levels straight to libzstd, out-of-range levels
  now raise `ArgumentError` from `Encoder.new` instead of being
  silently clamped by the C library.
- Replace `ZSTD_versionString()`/`ZSTD_versionNumber()` logging with
  `Zstd.version`/`Zstd::VERSION` (the shard version of this
  library — reports are about zstd.cr, not a libzstd build, since
  there is none).
- Keep the streaming port (`Zstd::LibZstd`, see above) for the
  `ZSTD_compressStream2`/`ZSTD_decompressStream` loops in
  `ZstdEncoder`/`ZstdDecoder`; no C symbols, no `libzstd` link or
  runtime dependency remains.

## CLI interoperability

`Zstd.compress` produces standard frames that the reference `zstd` CLI
can decompress, and `Zstd.decompress` decodes frames produced by the
`zstd` CLI (including frames using compressed blocks, Huffman literals, and
FSE sequences, and frames concatenated with skippable frames).

Run the CLI interoperability specs with:

```sh
scripts/interop.cr
```

The script runs `crystal spec spec/interop_spec.cr`. If the `zstd` CLI is not
installed it prints a warning and the CLI-dependent specs report as skipped.
CI installs the `zstd` package before running specs.

`spec/streaming_differential_spec.cr` adds differential streaming tests
against the `zstd` CLI (flush/open-frame byte oracles, arbitrary chunk splits,
large windows); they skip when the CLI is absent and can be disabled
explicitly with `ZSTD_SKIP_CLI=1`. `spec/openrsync_wire_spec.cr` pins
the openrsync-style contract in-process (persistent contexts, per-file
flush boundaries, never-finalized open frames, 16,383-byte and smaller
chunks/caps, `LibZstd` persistent contexts) and needs no CLI. Tests
that would require calling libzstd directly are deliberately skipped
and documented, since the library has no C bindings.

## Performance

`just bench-compare` (a Crystal tool, `bench/compare.cr`) measures zstd.cr
against the stock `zstd` CLI (v1.5.7 here) on shared deterministic
fixtures at level 3, using release builds:

| pattern | input | zstd.cr bytes | stock bytes | ratio | zstd.cr compress | stock compress | zstd.cr decompress | stock decompress |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text-like | 65,536 | 10,518 | 10,663 | 0.1605x | 0.83ms | 3.11ms | 0.13ms | 2.17ms |
| repetitive | 65,536 | 38 | 37 | 0.0006x | 0.30ms | 2.71ms | 0.04ms | 1.90ms |
| random | 65,536 | 65,550 | 65,549 | 1.0002x | 0.27ms | 3.30ms | 0.04ms | 2.17ms |
| zeros | 65,536 | 15 | 23 | 0.0002x | 0.23ms | 2.96ms | 0.02ms | 1.92ms |
| text-like | 1,048,576 | 165,225 | 168,071 | 0.1576x | 8.16ms | 7.48ms | 1.95ms | 3.99ms |
| repetitive | 1,048,576 | 117 | 121 | 0.0001x | 1.39ms | 4.77ms | 0.29ms | 3.62ms |
| random | 1,048,576 | 1,048,613 | 1,048,610 | 1.0000x | 1.62ms | 6.35ms | 0.15ms | 4.36ms |
| zeros | 1,048,576 | 45 | 51 | 0.0000x | 0.34ms | 4.94ms | 0.31ms | 3.61ms |

Stock timings include `zstd` CLI process startup, so small-file rows flatter
zstd.cr. At 1 MiB zstd.cr compression on text-like data is close to the CLI's
total time (roughly 2ms of which is process startup), and decompression is
faster than the CLI on every fixture here. Incompressible (`random`) blocks are
detected with a bounded scan and emitted raw, so they compress faster than the
CLI and decompress at memory speed. zstd.cr keeps a slightly better compression
ratio on text-like data (1.7% smaller at 1 MiB). On large text-like inputs the
gap widens -- at 16 MiB, level 3 compresses at ~142 MB/s against the CLI's
~465 MB/s while producing 1.6% smaller output, and decompression runs at
~627 MB/s against ~702 MB/s (`bench/throughput.cr`); the CLI still wins raw
compression throughput on highly compressible text because the pure Crystal
match search deliberately buys ratio with probes. The pure Crystal
implementation favours a small, clear codebase over speed; see
`bench/compare.cr` to reproduce (override sizes/levels with `--size` / `--level`).

## Development

```sh
shards install
just test          # build once, run specs in parallel
just test-serial   # build once, run specs serially
just lint          # ameba
just format-check  # crystal tool format --check src spec bench scripts
just format        # crystal tool format src spec bench scripts
just bench         # crystal run bench/bench.cr --release
just bench-compare # crystal run bench/compare.cr --release (vs stock zstd CLI)
just interop       # ./scripts/interop.cr (runs spec/interop_spec.cr)
```

Enable the tracked pre-commit hook with:

```sh
git config core.hooksPath .githooks
```

The hook checks for credential-shaped strings in staged lines, runs ameba, and
typechecks the library plus every spec file, `bench/bench.cr`,
`bench/compare.cr`, `scripts/interop.cr`, and `scripts/pre_commit.cr` with
`--warnings all --error-on-warnings`. All repo tooling (interop runner,
benchmark comparison, pre-commit hook) is written in Crystal.

## Testing

Specs use the `weirdbricks/minitest.cr` fork of minitest with
`describe`/`it`. Shared helpers in `spec/spec_helper.cr` include `bytes_of`,
`random_bytes`, `zstd_cli`, `zstd_cli_compress`, and `zstd_cli_decompress`.

- `spec/interop_spec.cr` cross-checks frames and checksum flags against the
  `zstd` CLI in both directions, plus concatenated and skippable frames.
  CLI-dependent tests skip when `zstd` is unavailable.
- `spec/roundtrip_spec.cr` covers in-process roundtrips across sizes, patterns,
  checksum flags, and levels, plus deterministic truncation/mutation and random
  garbage resilience checks.
- `spec/error_spec.cr` covers invalid magic, truncated prefixes, reserved
  descriptor bits and block types, checksum mismatches, limits, dictionary ids,
  and trailing garbage.
- Module-level specs cover xxHash64, bitstreams, FSE, Huffman, frame headers,
  decoder, and encoder internals.
- `spec/streaming_encoder_spec.cr` / `spec/streaming_decoder_spec.cr`
  cover the streaming state machines: bounded output caps (including
  16,383-byte and 1-byte caps over large incompressible input),
  resume cursors, arbitrary/byte-at-a-time chunking, IO overloads,
  history/repeat-offset/FSE-table carry-over, incremental
  checksum/FCS, header getters, and open-ended `end_input`/`close`
  acceptance vs strict `finish` rejection.
- `spec/openrsync_wire_spec.cr` covers the openrsync wire contract:
  one persistent context across files, `flush` after each file, no
  final block/checksum in open transfers, arbitrary wire re-chunking,
  tiny-buffer backpressure, and the `Zstd::LibZstd` adapter form.
- `spec/libzstd_compat_spec.cr` covers the `Zstd::LibZstd` adapter
  (buffer cursors, directives, error names, level bounds, open-ended
  ends); `spec/capabilities_spec.cr` covers `available?`,
  `min_level`/`max_level`/`default_level`/`version`, and the
  `SUPPORTS_*` constants.
- `spec/streaming_differential_spec.cr` differentially tests streaming
  output (including flush and open-frame bytes) against the `zstd`
  CLI; skip the whole file with `ZSTD_SKIP_CLI=1`.

## License

MIT. See `LICENSE`.
