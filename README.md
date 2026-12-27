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

## Installation

Add the shard to `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    version: ~> 0.1.0
```

Then run `shards install`.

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
chunking, flush boundaries, backpressure):

```crystal
encoder = Zstd::StreamingEncoder.new(level: 3, checksum: true)
out = Bytes.new(16 * 1024)

# "continue": absorbs input, encoding each full 128 KiB block.
# The output slice size is this call's cap: at most that many bytes are
# written, always a prefix of the unlimited-cap byte stream. When
# `result.needs_more_output?`, resume at `result.resume_input_offset`
# (== `result.input_consumed`): re-offer
# `chunk[result.resume_input_offset, ...]` — while output is pending a
# `feed` consumes no input and only drains, so re-offer the tail
# unchanged (or pass empty input) until the drain completes.
result = encoder.feed(chunk, out)
result.input_consumed       # => bytes taken from `chunk`
result.resume_input_offset  # => resume cursor into `chunk` (== input_consumed)
result.output_written       # => bytes written into `out` (<= out.size)
result.status               # => Zstd::StreamingEncoder::Status
result.needs_more_output?   # => true when the cap filled with output pending
result.needs_more_input?    # => true when all input was taken and nothing is pending
encoder.pending_output_size # => bytes still buffered internally

# Explicit per-call cap smaller than the buffer (leaves the rest of
# `out` untouched; `ArgumentError` if outside `0..out.size`):
encoder.feed_into(chunk, out, 4096)  # flush_into / finish_into / close_into likewise

# "flush": ends the current block (`Last_Block = 0`) so a streaming
# decoder can emit the data so far, without ending the frame.
# Flushing with no pending input is a no-op reporting complete.
# `flush`/`finish`/`close` consume no input (resume offset always 0);
# repeat the same call while `needs_more_output?`.
encoder.flush(out)

# "finish": writes the final block (`Last_Block = 1`), the optional
# checksum, and completes the frame. Call `reset` to reuse the encoder
# for another frame.
encoder.finish(out)
encoder.reset
```

Compressing a large incompressible input through a 16,383-byte (or even
1-byte) cap produces byte-identical output to an unlimited buffer;
partial writes never duplicate or drop bytes. Output is delivered
directly into the caller's slice (no copy beyond the encoder's internal
pending-output buffer, which holds at most one block until drained);
input is copied into internal pending-input state as it is consumed, so
callers may reuse their input slice once a call returns.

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
# pending output into `out` (repeat while `needs_more_output?`), then
# seals the encoder. The emitted bytes are an open frame prefix that
# a `Zstd::StreamingDecoder` can decode incrementally via `feed`;
# framing stays unterminated, so a decoder `finish` still reports
# truncation. After sealing, `feed`/`flush`/`finish` raise; `reset`
# to reuse.
encoder.close(out) # => Closed once drained (see `result.closed?`)

# "abandon": seals immediately, discarding buffered input and any
# undrained pending output, emitting nothing further.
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

Streaming decompression with arbitrary input chunks and bounded output:

```crystal
decoder = Zstd::StreamingDecoder.new(verify_checksum: true)
out = Bytes.new(4096)

# Feed arbitrary compressed chunks; output fits the caller slice.
# Each result reports input_consumed, output_produced, and status:
#   NeedsInput (drain pending, feed more), OutputFull (call
#   next_output(out) or feed(Bytes.empty, out)), FrameComplete.
result = decoder.feed(chunk, out)
result.output_produced # => bytes written into `out`
result.status         # => Zstd::StreamingDecoder::Status

# End of input:
decoder.finish(out)    # strict: complete frames only; raises
                       # CorruptionError on unterminated/truncated input
decoder.end_input(out) # or close(out): accepts an open frame that ended
                       # after a flushed non-final block (Status::OpenEnded),
                       # matching StreamingEncoder#close/flush output; still
                       # rejects truncated headers/blocks/bitstreams.
decoder.reset          # reuse for a new stream
```

Headers, block payloads, and output are handled incrementally
(byte-at-a-time input and tiny output buffers work), history is
bounded by the frame window (`decoder.history_size`,
`decoder.current_window_size`, `decoder.current_frame_decoded`),
and checksums/FCS limits are tracked per frame. `frame_header` /
`frame_info` expose the in-progress frame's parsed header fields.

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
| Dictionaries / trained dictionaries | No | No |
| Streaming input (compress) | n/a | Yes (`StreamingEncoder`) |
| Streaming output (decompress) | Yes | n/a |
| libzstd-shaped streaming adapter (`Zstd::LibZstd`) | Yes | Yes |
| Capability negotiation (`available?`, level range, `VERSION`) | Yes | Yes (always available; pure Crystal, no libzstd to load) |
| `decompress_to_io` output streaming | Yes | n/a |

Notes and limitations:

- Dictionaries are not supported. A frame declaring a nonzero dictionary id
  raises `Zstd::UnsupportedError`.
- The encoder favours a small, clear implementation over ratio: for
  sequences it picks, per symbol type and block, the cheapest of repeat,
  RLE, predefined, or custom normalized FSE tables (accuracy logs up to
  9 for LL/ML and 8 for offsets). Huffman-compressed literals cover the
  full 0-255 byte range: alphabets ending at or below symbol 128 use
  direct tree headers and larger alphabets use FSE-compressed weight
  headers, selected against raw/RLE by actual section size in both
  encoders (raw literals are the fallback). Its output is a valid standard frame and decompresses with
  libzstd/zstd CLI, but compressed sizes are typically larger than libzstd's,
  especially at higher levels.
- Levels select match-search effort; the default is `3`, and the spec suite
  exercises `-5`, `0`, `1`, `3`, `9`, and `19`. Level tuning is not identical to
  libzstd's level scale. Levels outside `-131072..22` raise `ArgumentError`
  when constructing an encoder.
- `max_size` defaults to `nil` (no output size limit) and `max_window_size`
  defaults to 128 MiB. Pass explicit limits when decoding untrusted input.
- The one-shot API operates on in-memory `Bytes`; `Zstd::StreamingEncoder`
  additionally streams compression with bounded output buffers.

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
out = Zstd::LibZstd::OutBuffer.new(Bytes.new(Zstd::LibZstd.cstream_out_size))
inn = Zstd::LibZstd::InBuffer.new(chunk)
remaining = cctx.compress_stream2(out, inn, Zstd::LibZstd::EndDirective::Continue)
remaining = cctx.compress_stream2(out, Zstd::LibZstd::InBuffer.new(Bytes.empty),
  Zstd::LibZstd::EndDirective::Flush) # repeat while > 0
remaining = cctx.compress_stream2(out, inn, Zstd::LibZstd::EndDirective::End)
cctx.free

dctx = Zstd::LibZstd.create_dctx
dout = Zstd::LibZstd::OutBuffer.new(Bytes.new(Zstd::LibZstd.dstream_out_size))
dinn = Zstd::LibZstd::InBuffer.new(compressed)
result = dctx.decompress_stream(dout, dinn) # repeat while !result.frame_complete?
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
(131072)/`cstream_out_size`;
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
- Replace `ZSTD_freeCCtx`/`ZSTD_freeDCtx` with `ctx.free` in the
  wrapper's close/destructor path.
- Replace `ZSTD_isError(ret)` guards with a `rescue ex : Zstd::Error`
  around the stream calls using `Zstd::LibZstd.get_error_name(ex)`
  for the log message; call `ctx.reset` before reuse after an error.
- openrsync's encoder never sends `ZSTD_e_end` (it flushes blocks and
  stops); the matching decode end is `Dctx#end_input`/`#close`
  (`Status::OpenEnded`) instead of the strict `Dctx#finish`, which
  still requires complete frames.

Deterministic specs for all of the above live in
`spec/libzstd_compat_spec.cr`.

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
  dependency and `require "zstd"`.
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
scripts/interop.sh
```

The script runs `crystal spec spec/interop_spec.cr`. If the `zstd` CLI is not
installed it prints a warning and the CLI-dependent specs report as skipped.
CI installs the `zstd` package before running specs.

`spec/streaming_differential_spec.cr` adds differential streaming tests
against the `zstd` CLI (flush/open-frame byte oracles, arbitrary chunk splits,
large windows); they skip when the CLI is absent and can be disabled
explicitly with `ZSTD_SKIP_CLI=1`. Tests that would require calling libzstd
directly are deliberately skipped and documented, since the library has no
C bindings.

## Development

```sh
shards install
just test          # build once, run specs in parallel
just test-serial   # build once, run specs serially
just lint          # ameba
just format-check  # crystal tool format --check src spec bench
just format        # crystal tool format src spec bench
just bench         # crystal run bench/bench.cr --release
scripts/interop.sh
```

Enable the tracked pre-commit hook with:

```sh
git config core.hooksPath .githooks
```

The hook checks for credential-shaped strings in staged lines, runs ameba, and
typechecks the library plus every spec file and `bench/bench.cr` with
`--warnings all --error-on-warnings`.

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

## License

MIT. See `LICENSE`.
