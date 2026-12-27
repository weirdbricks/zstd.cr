# zstd.cr

A Zstandard (RFC 8878) compressor and decompressor written entirely in
pure Crystal — no C bindings, no `libzstd`, nothing to link or load at
runtime. `require "zstd"` is the whole integration, and every frame it
produces can be read by the reference `zstd` CLI (and vice versa).

What you get:

- One-shot compression and decompression (`Zstd.compress` /
  `Zstd.decompress`), plus writing decoded output straight to an `IO`.
- Streaming encoder/decoder with bounded output buffers, so you can
  feed input in any chunk sizes and stop writing output whenever your
  buffer fills up.
- Raw, RLE, and compressed blocks; Huffman-compressed literals; FSE
  sequence coding; repeat offsets; skippable and concatenated frames.
- Optional xxHash64 content checksums, decompression limits, and raw
  or formatted dictionaries (e.g. from `zstd --train`).
- A `Zstd::LibZstd` adapter that mirrors libzstd's streaming API shape
  for code ported from C (see [below](#libzstd-shaped-streaming-adapter)).

## Installation

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.2.0
```

Then run `shards install`. Requires Crystal `>= 1.10.0`. See
`CHANGELOG.md` for release notes.

## Quick start

```crystal
require "zstd"

compressed = Zstd.compress("hello hello hello")
original = Zstd.decompress(compressed) # => "hello hello hello"
```

Both functions accept `String` or `Bytes`. Compression takes a `level`
(default `3`) and a `checksum:` flag (on by default):

```crystal
data = File.read("input.bin").to_slice.dup
compressed = Zstd.compress(data, level: 3, checksum: true)
```

When decompressing untrusted input, set explicit limits. `max_size`
defaults to no limit and `max_window_size` to 128 MiB:

```crystal
original = Zstd.decompress(
  compressed,
  max_size: 16 * 1024 * 1024,
  max_window_size: 8_u64 * 1024 * 1024,
  verify_checksum: true)
```

To decode directly into an `IO` instead of returning a `Bytes` buffer:

```crystal
written = Zstd.decompress_to_io(compressed, IO::Memory.new) # => UInt64
```

`decompress_to_io` is still whole-frame buffered, not bounded-memory
streaming: each standard frame is decoded into a frame-sized buffer
(blocks plus match history), its checksum and declared content size are
validated, and only then is that frame's output written to the `IO`.
Concatenated frames do not build one aggregate buffer, but every
individual frame is buffered in full, so peak memory is O(frame size).
A corrupt checksum/content size or truncated frame raises before any of
that frame's bytes are written (complete frames earlier in the input
have already been written); there are no partial writes within a frame.
If you need bounded memory (one block plus the match window) or
incremental output, use `Zstd::StreamingDecoder` (see
[Streaming](#streaming)).

### Looking at a frame

`Zstd.frame_info` parses a frame header without decompressing it:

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

`Zstd.skippable_frame?(magic)` reports whether a `UInt32` is a
skippable-frame magic (`0x184D2A50`–`0x184D2A5F`). Skippable frames in
the input are skipped automatically, and concatenated frames decode
in order.

## Reusable encoder and decoder objects

If you compress or decompress many buffers with the same settings,
keep an object around instead of building one per call:

```crystal
encoder = Zstd::Encoder.new(level: 3, checksum: true)
decoder = Zstd::Decoder.new(
  max_size: 16 * 1024 * 1024,
  max_window_size: 8_u64 * 1024 * 1024,
  verify_checksum: true)

compressed = encoder.compress(data)
original = decoder.decompress(compressed)
decoder.decompress_to_io(compressed, io)
```

### Multithreaded compression

One-shot compression can opt into multiple Crystal `Thread` workers with
`workers:` (default `1`, the unchanged single-threaded path):

```crystal
compressed = Zstd.compress(data, level: 1, workers: 4)
encoder = Zstd::Encoder.new(level: 1, checksum: true, workers: 4)
```

The option is on `Zstd.compress` and `Zstd::Encoder`; the streaming
encoder/decoder and `LibZstd` adapter stay single-threaded. Inputs smaller
than two 128 KiB blocks (`262,144` bytes) always take the single-threaded
path, so their output is byte-identical regardless of `workers`. Larger
inputs are split deterministically for a given input and worker count:
whole 128 KiB blocks are distributed across exactly
`min(workers, total_blocks)` contiguous chunks in input order. Each chunk
gets `total_blocks / jobs` blocks and the first `total_blocks % jobs`
chunks get one extra block, so chunk sizes differ by at most one block.
Each chunk is compressed as standalone zstd blocks (raw
offset encodings, predefined/custom/RLE FSE tables, fresh LZ77 history;
the first chunk may also seed matches from a configured dictionary), and
the block payloads are concatenated under one standard frame header with
the total content size, dictionary id, and a single checksum over the
whole input. Output is therefore one normal frame decodable by
`Zstd.decompress` and the `zstd` CLI, deterministic for a fixed worker
count, and differs by worker count or from single-thread output only in
the block encodings and chunk-boundary match history. `workers < 1`
raises `ArgumentError`.

## Streaming

For large or incremental data, `Zstd::StreamingEncoder` and
`Zstd::StreamingDecoder` accept input in whatever chunks you have and
write output into a buffer you supply. Nothing is held in memory
beyond one block plus the match window, and chunk boundaries can fall
anywhere — even mid-header or mid-bitstream.

The rhythm is the same on both sides: offer input, write out whatever
came back, and check the result. If the output buffer filled up
(`output_full?`), call again with a fresh buffer (re-offering any
unconsumed input tail) until it drains. The encoder:

```crystal
encoder = Zstd::StreamingEncoder.new(level: 3, checksum: false)
out_buf = Bytes.new(16 * 1024)
wire = IO::Memory.new

chunks.each do |chunk|
  rest = chunk
  until rest.empty?
    result = encoder.feed(rest, out_buf)
    wire.write(out_buf[0, result.output_written]) if result.output_written > 0
    raise "encoder stalled" if result.input_consumed == 0 && result.output_written == 0
    rest = rest[result.resume_input_offset, rest.size - result.resume_input_offset]
  end
end

# Seal the frame: repeat with a fresh buffer until frame_complete?
loop do
  result = encoder.finish(out_buf)
  wire.write(out_buf[0, result.output_written]) if result.output_written > 0
  break if result.frame_complete?
  raise "finish stalled" if result.output_written == 0
end
encoder.reset # ready for the next frame
```

And the decoder:

```crystal
decoder = Zstd::StreamingDecoder.new(verify_checksum: true)
out_buf = Bytes.new(16 * 1024)
received = IO::Memory.new

chunks.each do |chunk|
  rest = chunk
  until rest.empty?
    result = decoder.feed(rest, out_buf)
    received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
    raise "decoder stalled" if result.input_consumed == 0 && result.output_produced == 0
    rest = rest[result.input_consumed, rest.size - result.input_consumed]
  end
  # Drain anything still pending before the next chunk.
  while decoder.pending_output_size > 0
    result = decoder.next_output(out_buf)
    received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
    raise "decoder drain stalled" if result.output_produced == 0
  end
end

loop do # strict finish: requires complete frames
  result = decoder.finish(out_buf)
  received.write(out_buf[0, result.output_produced]) if result.output_produced > 0
  break unless result.output_full?
  raise "finish stalled" if result.output_produced == 0
end
```

If you just want all the output a chunk produces without managing
buffers, `decoder.decompress_chunk(chunk, max_output:)` loops `feed`
for you and returns a `Bytes`.

### Ending a stream

How you end a streaming session matters:

| Operation | Effect |
| --- | --- |
| encoder `feed` | Absorb input; encode each full block as it fills (`Last_Block = 0` only). Raises `Error` without consuming input once finalization has started (a capped `finish` emitted the final block). |
| encoder `flush` | Emit buffered input as a non-final block right away; frame and state carry on, so the receiver can consume those bytes immediately. Raises `Error` without writing once finalization has started. |
| encoder `finish` | Write the final block (and checksum, if enabled). The frame is complete; `reset` before reuse. Under a capped output buffer the final block may be emitted before all output drains (`NeedMoreOutput`): finalization is latched from that point, so repeat `finish` until `FrameComplete`. |
| encoder `close` | Flush buffered input as a non-final block, drain it, and seal the frame *without* a final block or checksum. Once fully drained (`closed?`, `Status::Closed`), the emitted bytes are a valid open (unterminated) frame prefix decodable by the streaming decoder's `end_input`. A capped call returning `NeedMoreOutput` has not delivered its flushed block yet; keep calling until `closed?` before treating the bytes as a prefix. If a capped `finish` already emitted the final block and is draining, `close` drains that finish and returns `FrameComplete` instead of open-sealing the finalized frame. |
| encoder `abandon` | Cancel immediately *without* emitting anything further: discard buffered input and any undrained pending output, with no final block or checksum. Not prefix-preserving: previously delivered bytes may end mid-header, mid-block, or mid-checksum (whenever an earlier call returned `NeedMoreOutput` with pending output undrained), so the decoder's `end_input` rejects them as truncated. Only a fully drained `close` guarantees a decodable open prefix. Abandoning while a capped `finish` is draining still cancels: it discards the undrained tail and reports `Closed`. |
| decoder `finish` | Strict: the stream must hold complete frames. Raises `CorruptionError` on an open frame, truncation, partial checksum, or empty input. |
| decoder `end_input` / `close` | Lenient: accepts an open frame that ends exactly at a block boundary, reporting `Status::OpenEnded`. Still rejects empty streams and truncated headers/blocks/checksums, including partially delivered bytes left by `abandon`. Actual decoded output is capped incrementally by `max_size`; a declared frame content size above the remaining budget is rejected with `LimitError` once a final block completes the frame, not for an open prefix. Declared frame content sizes are accepted across the full `UInt64` range; only actual decoded output is checked incrementally against them, the budget, and the window. |

Once a capped `finish` has emitted the final block but not yet drained
its output (it returned `NeedMoreOutput`), finalization is latched until
`reset`: `feed`, `flush`, and `compress_to_io` raise `Error` without
consuming input or writing output, `close` drains the pending finish and
returns `FrameComplete` rather than sealing an already-finalized frame
open, and `abandon` still cancels as described above. This prevents any
additional block from being emitted after the final block and preserves
the decoder's content/checksum accounting.

After a successful `finish`/`end_input`, call `reset` before reusing
a decoder. One-shot `Zstd.decompress` only accepts complete frames —
use `finish` on the encoder, or the streaming decoder's `end_input`,
for open-frame prefixes produced by a fully drained `close` (or a
drained `flush` ending at a block boundary).

### Reading results

Every streaming call returns a `Result` with a `status` and byte
counts (`input_consumed`, plus `output_written` on the encoder and
`output_produced` on the decoder). The predicates are shared between
both directions:

- `need_more_input?` — everything was drained; offer the next chunk.
- `output_full?` — the buffer filled with output still pending; drain
  it and call again.
- `flush_complete?` — an encoder `flush` finished emitting its block.
- `frame_complete?` — a frame ended cleanly.
- `open_ended?` — decoder `end_input` accepted an unterminated frame.
- `closed?` — encoder `close`/`abandon` sealed the frame; only a fully drained `close` guarantees an open decodable prefix (`abandon` may leave previously delivered bytes truncated).
- `operation_complete?` / `drained?` — not `output_full?` (the
  drained/rest state). `terminal?` covers the end states above.

Errors are raised, never returned as a status (see
[Errors](#errors-and-limits)). Useful state is also available as
getters, e.g. `pending_output_size`, `history_size`, and on the
encoder `window_size` (1 KiB–8 MiB, default 8 MiB, via `window_size:`
or `window_log:`), `repeat_offsets`, and `total_input_size` /
`total_output_size`. The `feed_into` / `flush_into` / `finish_into` /
`close_into` variants take an explicit per-call output cap smaller
than the buffer, and `IO` overloads (`feed(input, io)`,
`compress_to_io(input, output, chunk_size:)`) stream without you
managing slices at all. Because output is always a prefix of the
unlimited-buffer byte stream, results don't depend on how you chunk
input or size your buffers — down to 1-byte input and 1-byte output.

The streaming encoder keeps persistent match history and hash chains
across blocks (inserting only newly appended positions, bounded by the
declared window), and falls back to raw blocks for incompressible or
unprofitable blocks just like the one-shot encoder; history, repeat
offsets, and previous-block FSE tables still reset per frame as above.

## Dictionaries

Pass `dictionary:` (a `Bytes?`) to `Zstd.compress`/`decompress`, the
`Encoder`/`Decoder` classes, the streaming classes, and
`LibZstd.create_cctx`/`create_dctx`. Two forms are accepted:

- **Raw content** — any bytes, treated as match history preceding the
  frame's data. The dictionary itself is never emitted, counted in
  output sizes or `max_size`, or included in the checksum.
- **Formatted** (magic `0xEC30A437`, e.g. from `zstd --train`) — also
  carries a dictionary ID, Huffman/FSE tables, and initial repeat
  offsets. Decoders seed per-frame state from these; encoders seed
  history and emit the dictionary ID.

A frame declaring a nonzero dictionary ID requires a formatted
dictionary with the matching ID (`CorruptionError` on mismatch,
`UnsupportedError` if none was supplied). Inspect a dictionary with
`Zstd::Dictionary.parse(bytes)` or the `parsed_dictionary` /
`dictionary_id` getters.

## Errors and limits

Errors derive from `Zstd::Error`:

| Error | When |
| --- | --- |
| `CorruptionError` | Malformed, truncated, or checksum-mismatched input; invalid magic; trailing garbage after a frame. |
| `UnsupportedError` | Unimplemented features, such as a nonzero dictionary ID with no dictionary supplied. |
| `LimitError` | `max_size` or `max_window_size` exceeded. |
| `ArgumentError` | Invalid arguments, e.g. an out-of-range compression level. |

```crystal
begin
  Zstd.decompress(compressed, max_size: 1024)
rescue ex : Zstd::LimitError
  # output would exceed the requested limit
end
```

## Levels and capabilities

Levels select match-search effort (default `3`). The accepted range
is `-131072..22`; unlike libzstd, out-of-range levels are **not**
clamped — they raise `ArgumentError`. Level *meaning* also differs
from libzstd's scale, so ratios at a given level aren't directly
comparable.

Availability is a constant, not a probe — there is no library to load:

```crystal
Zstd.available?        # => true (always)
Zstd.min_level         # => -131072
Zstd.max_level         # => 22
Zstd.default_level     # => 3
Zstd.version           # => Zstd::VERSION (this shard's version)
Zstd::SUPPORTS_STREAMING      # => true
Zstd::SUPPORTS_LIBZSTD_COMPAT # => true
```

One default worth knowing: checksums are **on** by default here
(`checksum: true`), whereas libzstd defaults them off. Pass
`checksum: false` to match libzstd behavior.

## libzstd-shaped streaming adapter

`Zstd::LibZstd` wraps the streaming encoder/decoder in libzstd's C
API shape — contexts, `InBuffer`/`OutBuffer` structs with `pos`
cursors, and `Continue`/`Flush`/`End` directives — for porting code
written against libzstd with minimal changes. Everything stays pure
Crystal; contexts are ordinary objects, and errors raise (and are
recorded in `ctx.last_error`) instead of returning error codes.

```crystal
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
result.suggested_input_size # => 0 at frame completion (and open-ended end), like the C return; nonzero parser hint otherwise
dctx.free
```

The name mapping is mechanical: `ZSTD_createCCtx` →
`LibZstd.create_cctx`, `ZSTD_compressStream2` →
`CCtx#compress_stream2`, `ZSTD_decompressStream` →
`Dctx#decompress_stream`, `ZSTD_e_continue`/`_e_flush`/`_e_end` →
`EndDirective::Continue/Flush/End`, `ZSTD_minCLevel`/`_maxCLevel` →
`LibZstd.min_clevel`/`max_clevel`, and `ZSTD_isError` /
`ZSTD_getErrorName` → `LibZstd.is_error(err)` /
`LibZstd.get_error_name(err)`. `compress_stream2` returns bytes still
to flush (`0` when drained/complete); both `Flush` and `End` absorb
any offered input first, exactly like `ZSTD_e_flush`/`ZSTD_e_end`.
`decompress_stream` reports
`suggested_input_size` as `0` for terminal states (`FrameComplete`
and `OpenEnded`) and a nonzero parser-specific input hint for
nonterminal states (`Hint` and `OutputFull`). Contexts are reusable after
`reset` (required after `End`, `finish`, or an error); `set_level`
applies from the next frame. Suggested buffer sizes:
`cstream_out_size` is 131,591 and `dstream_out_size` is 131,072 —
though any buffer size works. For new code, the native
`StreamingEncoder`/`StreamingDecoder` above are the more idiomatic
Crystal API.

## Support at a glance

| Feature | Decoder | Encoder |
| --- | --- | --- |
| Standard frames (RFC 8878), concatenated frames | Yes | Yes (single frame) |
| Skippable frames | Skipped | — |
| Raw / RLE / compressed blocks | Yes | Yes |
| Raw / RLE / Huffman literals | Yes | Yes |
| FSE sequences (predefined, RLE, custom, repeat) | Yes | Yes, cheapest mode chosen per block |
| Repeat offsets | Yes | Yes |
| Frame content size | Parsed and checked | Emitted (one-shot); streaming frames use unknown size |
| xxHash64 content checksum | Verified when enabled | Optional, on by default |
| Dictionaries (raw and formatted) | Yes | Yes |
| Streaming, bounded output | `StreamingDecoder` | `StreamingEncoder`, plus `compress_to_io` |
| Open (never-finalized) frames | `end_input`/`close` → `OpenEnded` | `flush`, `close`, `abandon` |

The encoder favours a small, clear implementation over squeezing out
the last byte: its output is always a valid standard frame. At the
default level 3 its compressed sizes are slightly smaller than the
stock CLI's on text-like data (about 0.5% at 64 KiB and 6.5% at 1 MiB
in the fixtures below) and comparable on the other fixtures; higher
levels are less tuned than libzstd's. Streaming frames declare
an unknown content size with a window descriptor (1 KiB–8 MiB, default
8 MiB); one-shot frames carry the known size. Only complete frames can
go through one-shot `Zstd.decompress`.

## Performance

### Compared with the stock zstd CLI

`just bench-compare` (`bench/compare.cr`) benchmarks zstd.cr against
the stock `zstd` CLI (v1.5.7) at level 3 on shared fixtures, with the CLI
pinned to one worker (`-T1`). The zstd.cr columns are in-process library
timings (the compress/decompress calls including result allocation); the
stock columns are end-to-end CLI invocations and include process startup
and stdin/stdout pipe transport. Both are means over repeated runs with
no overhead subtracted, so the stock columns are not codec-only and the
process/transport cost flatters small-file rows:

| pattern | input | zstd.cr bytes | stock bytes | ratio | zstd.cr compress | stock compress | zstd.cr decompress | stock decompress |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text-like | 65,536 | 10,603 | 10,663 | 0.1618x | 0.65ms | 2.76ms | 0.08ms | 1.68ms |
| repetitive | 65,536 | 38 | 37 | 0.0006x | 0.35ms | 2.28ms | 0.02ms | 1.82ms |
| random | 65,536 | 65,550 | 65,549 | 1.0002x | 0.25ms | 2.65ms | 0.02ms | 1.79ms |
| zeros | 65,536 | 15 | 23 | 0.0002x | 0.18ms | 2.48ms | 0.02ms | 1.84ms |
| text-like | 1,048,576 | 157,105 | 168,071 | 0.1498x | 1.98ms | 7.05ms | 1.01ms | 4.04ms |
| repetitive | 1,048,576 | 117 | 121 | 0.0001x | 0.23ms | 4.19ms | 0.34ms | 3.13ms |
| random | 1,048,576 | 1,048,613 | 1,048,610 | 1.0000x | 0.62ms | 5.71ms | 0.15ms | 4.35ms |
| zeros | 1,048,576 | 45 | 51 | 0.0000x | 0.18ms | 4.32ms | 0.14ms | 3.25ms |

At 1 MiB, zstd.cr's output is smaller than the CLI's on text-like data
(6.5%) and its decompression is faster on every fixture. Incompressible
data is detected with a bounded scan and emitted raw. Run
`just bench-throughput` for MB/s figures on large inputs; every column
there reports the best of the same number of repetitions with no
overhead subtraction, comparing in-process zstd.cr calls against full
end-to-end zstd CLI invocations (process startup and stdin/stdout
transport included for stock), so neither column is a codec-only
measurement. Pass `--size`/`--level`/`--workers` to `bench/compare.cr`
and `bench/throughput.cr` (negative levels are passed to the stock CLI
as `--fast=N`); the multithreaded columns use the stock CLI's default
worker count and zstd.cr's opt-in `workers:` (default 4). On 16 MiB
text-like data at level 3, zstd.cr's in-process call reaches ~550 MB/s
compress and ~1,270 MB/s decompress versus ~300 MB/s and ~640 MB/s for
the end-to-end single-threaded CLI. With 4 workers at level 1 on that
fixture, zstd.cr compresses at ~1,440 MB/s versus ~720 MB/s for the
stock CLI in its default multithreaded mode (single-threaded: ~383
MB/s), producing one standard frame.

`just bench-incompressible` (`bench/incompressible.cr`) is a release-mode
microbenchmark guard for large random/incompressible one-shot
compression: it reports MB/s and per-compress allocation ratio, verifies
the roundtrip, and exits non-zero if the output buffer grows repeatedly
(allocating more than 1.5x the input).

`just bench-streaming` (`bench/streaming.cr`) is an opt-in release-mode
benchmark for the streaming paths, separate from the specs: it measures
`StreamingEncoder`/`StreamingDecoder` throughput across configured
window sizes (64 KiB, 1 MiB, and the default 8 MiB) on long streams that
span multiple windows, random/incompressible input, small-flush and
flush-every-chunk/block patterns, checksum-enabled vs checksum-disabled
decode, and per-operation GC allocation totals plus RSS/peak-RSS
(from `/proc/self/status` on Linux; unavailable metrics print `n/a`).
Every row verifies the roundtrip and the process exits non-zero on any
mismatch. `StreamingDecoder` keeps its sliding window in a circular
history ring, so block boundaries evict oldest bytes in constant time
and copy only the new block's bytes instead of the whole window
(issue #52). Pass `--help` for `--size`/`--windows`/`--patterns`/`--reps`/
`--section` options; build with
`crystal build bench/streaming.cr --release -o /tmp/zstd-streaming-bench`
for repeated runs.

### Compared with didactic-drunk/zstd.cr

`benchmarks/` compares zstd.cr with
[`didactic-drunk/zstd.cr`](https://github.com/didactic-drunk/zstd.cr)
(libzstd 1.5.7 bindings) in-process using identical fixtures, checksum
enabled on both sides, reusable codec contexts (`Zstd::Encoder`/`Decoder`
vs `Zstd::Compress::Context`/`Decompress::Context`), best of 5 reps after
a warmup call, and minimum over 3 alternating process runs. All
roundtrips are verified. Level 3 results:

| pattern | input | zstd.cr bytes | libzstd bytes | zstd.cr compress | libzstd compress | zstd.cr decompress | libzstd decompress |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text-like | 65,536 | 10,603 | 10,664 | 530.6 MB/s | 423.2 MB/s | 1299.4 MB/s | 856.2 MB/s |
| repetitive | 65,536 | 38 | 38 | 10775.9 MB/s | 3980.9 MB/s | 8012.8 MB/s | 4562.0 MB/s |
| random | 65,536 | 65,550 | 65,550 | 6443.3 MB/s | 3592.0 MB/s | 9058.0 MB/s | 9191.2 MB/s |
| zeros | 65,536 | 15 | 24 | 9920.6 MB/s | 6313.1 MB/s | 9920.6 MB/s | 6578.9 MB/s |
| text-like | 1,048,576 | 157,105 | 168,074 | 599.7 MB/s | 504.7 MB/s | 1455.8 MB/s | 1341.6 MB/s |
| repetitive | 1,048,576 | 117 | 124 | 12804.1 MB/s | 4135.6 MB/s | 10373.4 MB/s | 4448.4 MB/s |
| random | 1,048,576 | 1,048,613 | 1,048,613 | 7358.4 MB/s | 3816.8 MB/s | 11614.4 MB/s | 6553.1 MB/s |
| zeros | 1,048,576 | 45 | 54 | 10183.3 MB/s | 3897.1 MB/s | 13477.1 MB/s | 8658.0 MB/s |
| text-like | 16,777,216 | 2,444,595 | 2,685,806 | 582.9 MB/s | 466.3 MB/s | 1397.4 MB/s | 1207.6 MB/s |
| repetitive | 16,777,216 | 1,438 | 1,565 | 10008.1 MB/s | 3427.4 MB/s | 7082.2 MB/s | 3475.5 MB/s |
| random | 16,777,216 | 16,777,614 | 16,777,614 | 5769.9 MB/s | 2564.3 MB/s | 6475.4 MB/s | 4396.7 MB/s |
| zeros | 16,777,216 | 526 | 535 | 8657.1 MB/s | 2763.8 MB/s | 7054.4 MB/s | 4732.3 MB/s |

Across all three sizes and four patterns, zstd.cr's geometric-mean time
relative to didactic-drunk (values below 1 mean zstd.cr is faster) is
0.54x compress and 0.71x decompress at level 1; 0.50x and 0.66x at
level 3; and 0.25x and 0.64x at level 9. zstd.cr now leads the C binding
on the compute-heavy text-like fixture (582.9 vs 466.3 MB/s compress and
1397.4 vs 1207.6 MB/s decompress at level 3, 16 MiB); with reusable
preallocated output buffers instead of the default per-call allocation,
libzstd reaches ~481.8 MB/s compress and ~1,332.8 MB/s decompress on that
fixture. zstd.cr wins repetitive, zeros, random, and most decompression
cells; level-1 64 KiB text-like decompression is the only cell that can
trail libzstd, and only within benchmark noise. See
`benchmarks/README.md` for the harnesses, CSV layout,
and full level tables; `benchmarks/results/` is git-ignored.

## Development

```sh
shards install
just test            # build once, run specs in parallel
just test-serial     # build once, run specs serially
just lint            # ameba
just format          # crystal tool format src spec bench scripts benchmarks
just format-check    # crystal tool format --check src spec bench scripts benchmarks
just bench           # crystal run bench/bench.cr --release
just bench-compare   # vs the stock zstd CLI
just bench-throughput # crystal run bench/throughput.cr --release (MB/s vs CLI)
just bench-streaming # crystal run bench/streaming.cr --release (streaming/memory)
just bench-incompressible # crystal run bench/incompressible.cr --release (random guard)
just interop         # scripts/interop.cr — CLI interoperability specs
```

Specs use the `weirdbricks/minitest.cr` fork (`describe`/`it`) and
cover roundtrips, error cases, streaming, dictionaries, capabilities,
and interoperability with the `zstd` CLI in both directions
(concatenated and skippable frames included). CLI-dependent specs
skip when `zstd` isn't installed — CI installs it — and
`ZSTD_SKIP_CLI=1` disables them explicitly.

Enable the tracked pre-commit hook with
`git config core.hooksPath .githooks`: it scans staged lines for
credential-shaped strings, runs ameba, and typechecks the library,
specs, benchmarks, and scripts with warnings as errors.

## License

MIT. See `LICENSE`.
