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
    tag: v0.1.2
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

To stream decoded bytes to an `IO` instead of building one big buffer:

```crystal
written = Zstd.decompress_to_io(compressed, IO::Memory.new) # => UInt64
```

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
| encoder `feed` | Absorb input; encode each full block as it fills (`Last_Block = 0` only). |
| encoder `flush` | Emit buffered input as a non-final block right away; frame and state carry on, so the receiver can consume those bytes immediately. |
| encoder `finish` | Write the final block (and checksum, if enabled). The frame is complete; `reset` before reuse. |
| encoder `close` / `abandon` | Seal the frame *without* a final block or checksum. The bytes emitted so far are a valid open (unterminated) frame prefix; `abandon` also discards undrained output. |
| decoder `finish` | Strict: the stream must hold complete frames. Raises `CorruptionError` on an open frame, truncation, partial checksum, or empty input. |
| decoder `end_input` / `close` | Lenient: accepts an open frame that ends exactly at a block boundary, reporting `Status::OpenEnded`. |

After a successful `finish`/`end_input`, call `reset` before reusing
a decoder. One-shot `Zstd.decompress` only accepts complete frames —
use `finish` on the encoder, or the streaming decoder's `end_input`,
for open-frame prefixes.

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
- `closed?` — encoder `close`/`abandon` sealed an open frame.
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
result.suggested_input_size # => 0 at frame completion, like the C return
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
to flush (`0` when drained/complete); `End` absorbs any remaining
input first, exactly like `ZSTD_e_end`. Contexts are reusable after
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
default level 3 its compressed sizes are ~1.5-2% smaller than the
stock CLI's on text-like data and comparable on the other fixtures;
higher levels are less tuned than libzstd's. Streaming frames declare
an unknown content size with a window descriptor (1 KiB–8 MiB, default
8 MiB); one-shot frames carry the known size. Only complete frames can
go through one-shot `Zstd.decompress`.

## Performance

### Compared with the stock zstd CLI

`just bench-compare` (`bench/compare.cr`) benchmarks zstd.cr against
the stock `zstd` CLI (v1.5.7) at level 3 on shared fixtures. Stock
timings include CLI process startup, which flatters small-file rows:

| pattern | input | zstd.cr bytes | stock bytes | ratio | zstd.cr compress | stock compress | zstd.cr decompress | stock decompress |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text-like | 65,536 | 10,518 | 10,663 | 0.1605x | 0.73ms | 3.02ms | 0.11ms | 1.79ms |
| repetitive | 65,536 | 38 | 37 | 0.0006x | 0.28ms | 3.02ms | 0.02ms | 1.75ms |
| random | 65,536 | 65,550 | 65,549 | 1.0002x | 0.30ms | 3.08ms | 0.02ms | 2.16ms |
| zeros | 65,536 | 15 | 23 | 0.0002x | 0.27ms | 2.85ms | 0.02ms | 1.75ms |
| text-like | 1,048,576 | 165,225 | 168,071 | 0.1576x | 7.07ms | 7.69ms | 1.51ms | 4.47ms |
| repetitive | 1,048,576 | 117 | 121 | 0.0001x | 1.12ms | 4.39ms | 0.20ms | 3.37ms |
| random | 1,048,576 | 1,048,613 | 1,048,610 | 1.0000x | 1.54ms | 6.22ms | 0.22ms | 4.40ms |
| zeros | 1,048,576 | 45 | 51 | 0.0000x | 0.23ms | 4.60ms | 0.16ms | 3.46ms |

At 1 MiB, zstd.cr's output is slightly smaller than the CLI's on
text-like data (1.7%) and its decompression is faster on every
fixture; on large text-like inputs the CLI wins raw compression
throughput (~500 MB/s vs ~165 MB/s at 16 MiB, level 3; decompression
~730 vs ~655 MB/s) because the pure-Crystal match search trades speed
for ratio. Incompressible data is detected with a bounded scan and
emitted raw. Run `just bench-throughput` for MB/s figures on large
inputs, or pass `--size`/`--level` to `bench/compare.cr`.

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
| text-like | 65,536 | 10,518 | 10,664 | 148.0 MB/s | 433.7 MB/s | 480.0 MB/s | 1296.7 MB/s |
| repetitive | 65,536 | 38 | 38 | 803.3 MB/s | 4464.3 MB/s | 4251.7 MB/s | 4111.8 MB/s |
| random | 65,536 | 65,550 | 65,550 | 1262.6 MB/s | 3063.7 MB/s | 7183.9 MB/s | 7022.5 MB/s |
| zeros | 65,536 | 15 | 24 | 5482.5 MB/s | 6443.3 MB/s | 8223.7 MB/s | 7812.5 MB/s |
| text-like | 1,048,576 | 165,225 | 168,074 | 168.5 MB/s | 500.7 MB/s | 716.7 MB/s | 1333.9 MB/s |
| repetitive | 1,048,576 | 117 | 124 | 1021.0 MB/s | 4692.6 MB/s | 8984.7 MB/s | 4293.7 MB/s |
| random | 1,048,576 | 1,048,613 | 1,048,613 | 1068.6 MB/s | 3933.9 MB/s | 10427.5 MB/s | 7047.2 MB/s |
| zeros | 1,048,576 | 45 | 54 | 9074.4 MB/s | 4159.7 MB/s | 11441.6 MB/s | 11520.7 MB/s |
| text-like | 16,777,216 | 2,642,019 | 2,685,806 | 167.1 MB/s | 469.6 MB/s | 660.4 MB/s | 1238.1 MB/s |
| repetitive | 16,777,216 | 1,438 | 1,565 | 1034.7 MB/s | 3380.1 MB/s | 4330.4 MB/s | 3528.7 MB/s |
| random | 16,777,216 | 16,777,614 | 16,777,614 | 1053.9 MB/s | 2536.1 MB/s | 4319.8 MB/s | 4329.1 MB/s |
| zeros | 16,777,216 | 526 | 535 | 8794.6 MB/s | 2788.4 MB/s | 4487.1 MB/s | 4769.6 MB/s |

Across all three sizes and four patterns, zstd.cr's geometric-mean time
is 2.57x slower to compress and 1.06x slower to decompress at level 1;
2.10x and 1.08x at level 3; and 0.85x and 0.99x at level 9 (zstd.cr is
slightly faster on average to compress at level 9). The C binding wins
the compute-heavy text-like fixture (about 3x faster compression and
2x faster decompression at level 3, 16 MiB); with reusable preallocated
output buffers instead of the default per-call allocation, libzstd
reaches ~497 MB/s compress and ~1,390 MB/s decompress on that fixture.
zstd.cr holds parity or wins on repetitive/random/zeros where libzstd's
per-call buffer allocation dominates. See `benchmarks/README.md` for the
harnesses, CSV layout, and full level tables; `benchmarks/results/` is
git-ignored.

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
