# Agent guide for zstd.cr

## What this project is

`zstd.cr` is a native Zstandard (RFC 8878) compression and decompression
library written in pure Crystal. It implements the frame format, entropy
coding, LZ77 matching, and xxHash64 checksum from the public specification.

Hard constraints:

- Pure Crystal only. No C bindings, no `libzstd`, no vendored C implementation,
  and no new runtime dependencies. `NOTICE` records the specification and
  xxHash64 provenance.
- RFC 8878 and the public zstd format description are the authority for wire
  format details.
- Public API lives in `src/zstd.cr`; keep signatures compatible with it
  unless a task explicitly changes the API.
- Library code targets Crystal `>= 1.10.0` (`shard.yml`). CI spec matrix
  tests Crystal `1.19.0` and `1.22.2` (the minitest development fork
  requires `Time::Instant` and `WaitGroup`), and a compile-only job checks
  `src/zstd.cr` on Crystal `1.10.0`.

## Architecture

- `src/zstd.cr` is the public entry point and requires the files under
  `src/zstd/`.
- `src/zstd.cr` public module API: `compress`, `decompress`,
  `decompress_to_io`, `frame_info`, `skippable_frame?`, `VERSION`,
  plus capability-negotiation helpers (issue #15): `available?`
  (always `true` — pure Crystal, no libzstd to load; exists for
  parity with dynamic-loader consumers), `min_level`/`max_level`/
  `default_level` (derived from `MIN_LEVEL`/`MAX_LEVEL`/
  `DEFAULT_LEVEL` in `constants.cr`, the single source of truth
  also used by `Encoder`/`StreamingEncoder` validation and
  `LibZstd.min_clevel`/`max_clevel`), `version` (mirrors
  `VERSION`), and constants `SUPPORTS_STREAMING`/
  `SUPPORTS_LIBZSTD_COMPAT` (both always `true`). Specs:
  `spec/capabilities_spec.cr`.
- `src/zstd/errors.cr` error hierarchy: `Error`, `CorruptionError`,
  `UnsupportedError`, `LimitError`.
- `src/zstd/constants.cr` magic values, block size and default limits.
  `MIN_LEVEL`/`MAX_LEVEL` (and `DEFAULT_LEVEL`) here are the single
  source of truth for the accepted compression-level range used by
  encoder validation, the `Zstd.min_level`/`max_level` helpers, and
  `LibZstd.min_clevel`/`max_clevel` — change the range here only.
- `src/zstd/binary.cr` little-endian integer readers/writers.
- `src/zstd/frame_header.cr` frame header parser and skippable magic
  check.
- `src/zstd/xxhash64.cr` xxHash64 implementation used for frame
  checksums (low 32 bits of XXH64, little-endian).
- `src/zstd/bitstream.cr` forward and backward bitstream helpers.
- `src/zstd/fse.cr` finite-state entropy table decoding, predefined table
  construction, and encoder-side support: normalized-count building
  (`build_normalized`, with `-1` low-probability counts), table-description
  writing (`write_table_description`, exact inverse of
  `read_table_description`), backward state encoding (`EncodeCodec`), and
  per-symbol-type mode selection (`plan_encoding`: repeat/RLE/predefined/
  custom by exact encoded cost, accuracy logs LL/ML <= 9, OF <= 8;
  `plan_for_encoder` returns shape-only `PlanChoice` from frequencies,
  re-derived live by the fused writer, with zero fallback slack and
  both ideal/max accuracy-log candidates). Single-symbol FSE
  distributions with one count equal to `1 << accuracy_log` are rejected.
- `src/zstd/huffman.cr` Huffman table decoding, literal decoding, and
  length-limited encoding (direct tree <=128 symbols, FSE-compressed
  weight headers up to 256 symbols, accuracy log 6, verified against the
  weight decoder; weight-FSE alphabet bounded by `max_bits` — 11 in
  frames, 12 for formatted dictionaries).
- `src/zstd/decoder.cr` frame/block decoding, literals and sequences,
  repeat offsets, checksum and limit enforcement, `decompress_to_io`.
  Whole-frame buffered (issue #53): `decode_frame` decodes all blocks of
  a frame into one frame-sized buffer and validates checksum/FCS before
  returning it, so `decompress_to_io` writes each frame only after it
  fully succeeds (no partial writes within a frame; earlier complete
  concatenated frames are already written) and peak memory is
  O(frame size). Documented in README's `decompress_to_io` section;
  bounded-memory users should use `StreamingDecoder`. Do not describe
  `decompress_to_io` as bounded-memory streaming. Dictionary frames use
  the packed info-word sequence loop with the buffer-resident fast path
  when the match lies in the buffer (whole-chunk dictionary copies in
  `append_from_history`); FCS-less frames seed output at `min(budget,
  256 KiB)` and grow geometrically in one atomic allocation. Limits and
  offsets are computed in decoded-frame coordinates (`decoded_in_frame`)
  while buffer indexing uses `buffer_position` (renamed from
  `output_size`); `COPY_SLACK = 64` documents/pads the max 31-byte
  word-copy overshoot. Predefined LL/OF/ML FSE tables are structurally
  validated like `StreamingDecoder`; offset == window is legal.
- `src/zstd/encoder.cr` frame/block encoding, LZ77 match finder,
  sequence emission (custom/RLE/predefined/repeat FSE tables via
  `FSE.plan_encoding`, previous-block tables kept per frame for repeat
  mode), raw/RLE/compressed block selection. Opt-in multithreading
  (issue #39): `Encoder.new(workers:)` / `Zstd.compress(..., workers:)`
  default 1 (unchanged single-thread path); for inputs >= 256 KiB and
  workers > 1, input is split deterministically into contiguous chunks
  of whole 128 KiB blocks (exactly `min(workers, total_blocks)` chunks:
  each gets `total_blocks / jobs` blocks, and the first
  `total_blocks % jobs` chunks get one extra block), each chunk encoded by a
  Crystal `Thread` using standalone blocks (raw offset values, no
  repeat FSE tables, fresh history; first chunk may seed dictionary),
  block streams concatenated under one standard frame header with total
  FCS/dictionary id and one whole-input checksum. `StreamingDecoder` and
  the `LibZstd` adapter remain single-threaded; `StreamingEncoder` has
  its own opt-in `workers:` pooling (below). Dictionary-free one-shot
  inputs >= 64 KiB at levels 1-3 use the fast scanner tier (with
  repeat-offset codes);
  levels 2-3 tune interior match insertion (`fast_dense_match_limit`:
  every-byte insertion for matches up to 12/18 bytes, bounded
  three-point insertion for longer matches) so levels 1/2/3 are
  distinct, level 3 compresses smaller, and default-level compression
  stays near fast-tier speed. One-shot levels 4+ use the chain matcher
  except the small high-entropy fast path, dictionary inputs use the
  chain matcher, and all streaming levels use the chain matcher. Both
  encoders accept offset == window
  (chain rings stay power-of-two >= window with a boundary check), share
  aligned effort tables and `Zstd::Encoder`/StreamingEncoder plan caches
  keyed by frequencies + previous table (exact path also by code
  signature), reuse the chain ring across calls, always compare
  RLE/Huffman/raw literals on the fused path, emit < 3-byte periodic
  tails raw, use Int64 size math with explicit `LimitError` near the
  2 GiB ceiling, and latch an all-or-raise failed state on IO overload
  write errors; `seal_closed`/`abandon` zero per-frame counters and
  re-init xxh. Specs: `spec/multithreading_spec.cr`,
  `spec/encoder_parity_spec.cr`, `spec/encoder_planning_spec.cr`,
  `spec/encoder_fast_tier_spec.cr`,
  `spec/streaming_multithreading_spec.cr`.
- `src/zstd/streaming_status.cr` shared streaming status vocabulary
  (issue #11): `Zstd::StreamingResult` module included by both
  `StreamingEncoder::Result` and `StreamingDecoder::Result`. Unified
  predicates: `need_more_input?` (aliases `needs_input?`,
  `needs_more_input?`), `output_full?` (aliases `need_more_output?`,
  `needs_more_output?`), `flush_complete?`, `frame_complete?`,
  `open_ended?`, `closed?`, `operation_complete?`/`drained?`,
  `terminal?`; uniform counts `bytes_consumed` (== `input_consumed`)
  and `bytes_produced` (encoder `output_written` / decoder
  `output_produced`). Enum cross-aliases: encoder
  `Status::{NeedsInput = NeedMoreInput, OutputFull = NeedMoreOutput,
  FlushComplete}` and decoder `Status::{NeedMoreInput =
  NeedsInput, NeedMoreOutput = OutputFull}` preserve existing member
  names/values. Encoder `flush` returns `Status::FlushComplete`
  (not `NeedMoreInput`) once drained -- `flush_complete?` true,
  `output_full?` false, `operation_complete?` true; `feed` still
  rests at `NeedMoreInput`. `operation_complete?`/`drained?` is the
  openrsync drained/rest signal (`!output_full?`). Errors are never
  statuses: `CorruptionError`/`UnsupportedError`/`LimitError` raise.
  Specs: `spec/streaming_status_spec.cr` (every status transition,
  counts, aliases, typed errors).
- `src/zstd/streaming_encoder.cr` bounded-output streaming encoder
  (`StreamingEncoder` feed/flush/finish/close/abandon-result state machine): pending
  input/output buffers, LZ77 history window and repeat offsets across
  blocks, incremental xxHash64 checksum, unknown-content-size frame
  header, IO overloads and `compress_to_io`. Output cap/resume contract:
  each call's cap is its output slice size, or an explicit `max_output`
  for the `feed_into(input, output, max_output)` / `flush_into` /
  `finish_into` / `close_into` overloads (`0 <= max_output <= output.size`,
  else `ArgumentError` before anything is consumed/written; bytes past
  the cap are untouched). A call writes only a prefix of the
  unlimited-cap stream (verified byte-identical at caps 1 and 16,383 over
  large incompressible input, no duplication/drop); while pending
  output remains undrained, `feed` consumes no input, drains first,
  and (if the drain completes in that call) consumes input later in
  the same call.
  Resume cursor is `Result#resume_input_offset` (always ==
  `input_consumed` for `feed`; always 0 for `flush`/`finish`/`close`/
  `abandon`): re-offer `input[resume_input_offset, ...]` until drained.
  Allocation: output is copied directly into the caller slice from an
  internal pending-output buffer holding at most one block (block bytes
  duplicated once at encode time); input is copied into pending-input
  state on consume (`@pending_input.clear` reuse, no trailing `.dup`),
  so caller slices may be reused on return. Block emission reuses
  persistent sequence scratch, a reserved `BitWriter`, and a reverse
  pass with no `ops` array (issue #80). `IO`
  overloads add a bounded scratch buffer; a `write` failure latches a
  failed state where later ops raise until `reset` (never re-feeding
  consumed input). `seal_closed`/`abandon` zero `total_input_size` /
  `total_output_size` and re-init xxh. The frame header is always
  unknown-content-size (FCS flag 0, no Frame_Content_Size field,
  non-single-segment) with a window descriptor: 8 MiB (`0x68`) by
  default, or a smaller configured window via `window_size:` /
  `window_log:` (1 KiB..8 MiB, rounded up to a representable
  descriptor value, exposed as `#window_size`/`#window_descriptor`;
  match history and emitted offsets are bounded by the declared
  window). Sequence FSE tables: per symbol type the cheapest of
  repeat (previous block's table in this frame), RLE (single symbol),
  predefined, or custom normalized table is emitted; previous-block
  tables persist across blocks within a frame and reset on
  `reset`/`close`/`abandon`, and only advance when a compressed block
  is actually emitted (raw fallbacks leave them untouched, like repeat
  offsets). Match-finder history policy: the encoder keeps a circular
  byte ring and persistent absolute-position hash chains across blocks
  and `feed` calls (so repeats across feed and 128 KiB block boundaries
  match), inserting only newly appended positions and reusing the ring,
  chain and block scratch buffers (issue #51). Capacity grows lazily to
  the declared `window_size` plus one block (the power-of-two data ring
  may round capacity up to 2× window + block; documented in README and class docs), visible history is
  logically trimmed to the most recent `window_size` bytes after each
  block (`#history_size` exposes the retained count, always
  `<= window_size`; `find_match` rejects offsets `> window_size`;
  offset == window is legal and the chain ring is sized/aligned to avoid
  the #72 aliasing at exactly that boundary; absolute positions are
  rebased before Int32 overflow on multi-GiB streams). Per-block
  incompressibility classification (sampled entropy plus repeated
  8-byte check, guarded by a sampled history-chain probe so cross-block
  repeats still match) and the conservative compressed-size floor exit
  emit raw/RLE blocks without entropy coding, mirroring the one-shot
  encoder; raw fallbacks still leave repeat offsets/FSE tables untouched
  while their positions remain available to later blocks' history.
  History is per frame: `reset` clears it (and repeat
  offsets), and `close`/`abandon` clear it when sealing, so a reused
  encoder never matches into a previous frame. `flush` and `close` write
  non-final blocks only (`Last_Block = 0`); `close` drains pending flushed
  output before sealing with `Status::Closed` (no final block/checksum),
  `abandon` cancels immediately and discards buffered input/pending output
  without emitting (not prefix-preserving: partially delivered pending
  output can leave the caller's bytes ending mid-header/mid-block/
  mid-checksum; only a fully drained `close` guarantees a decodable open
  prefix), and `finish` alone writes the final block + checksum. Once a
  capped `finish` emits the final block (even while its output still
  drains with `NeedMoreOutput`) finalization is latched: `feed`, `flush`,
  and `compress_to_io` raise `Error` without consuming input/writing
  output, `close` drains the pending finish and returns `FrameComplete`
  instead of open-sealing, and `abandon` still cancels (discards the
  undrained tail, returns `Closed`); only `finish` drains or `reset`
  clears the state. Opt-in streaming multithreading (issue #107):
  `StreamingEncoder.new(..., workers: N)` defaults to 1 (getter
  `#workers`; `workers < 1` raises `ArgumentError`) and keeps the
  existing stateful single-thread path with byte-identical output. With
  `workers > 1`, below the parallel threshold
  (`PARALLEL_MIN_SIZE = MAX_BLOCK_SIZE * 2 = 262,144` bytes; with a
  smaller configured window it is `ceil(262144 / effective_block_size)`
  blocks, at least two) output is still byte-identical to `workers: 1`.
  Once the threshold block count is buffered, blocks are compressed
  across a reusable lazily created `ParallelWorkerPool` of Crystal
  `Thread`s persisted across `feed` calls within a frame and stopped on
  `finish`/`close`/`abandon`/`reset` (no thread per tiny feed) as
  independent one-block jobs in input order (chunks never span blocks,
  so for any `workers >= 2` output is independent of worker count and
  feed chunking). First parallel
  batch is the threshold block count; later batches hold
  `max(workers, threshold blocks)` blocks (default window: `workers`),
  bounding buffered input/output and in-flight work to O(workers)
  blocks. Each chunk is encoded as standalone blocks: fresh LZ77
  history, raw offset encodings (`offset + 3`), fresh sequence FSE
  tables per block with repeat-table mode disabled, no repeat-offset
  codes across chunk boundaries. Output is one standard stock frame
  (unknown content size, non-single-segment, configured window
  descriptor, optional checksum over all input), decodable by
  `Zstd.decompress`/`StreamingDecoder`/CLI; deterministic and identical
  for all `workers >= 2` (worker count is only a throughput knob),
  differing from single-threaded output in chunk boundaries/encodings
  with somewhat different ratio (same caveat as one-shot parallel
  mode). The
  streaming contract is preserved (`feed`/`flush`/`finish`/`close`/
  `abandon` status semantics, capped backpressure, resume
  cursor/prefix behavior, open frames via `flush`/`close`, rsync
  `MAX_DATA_COUNT` chunks with per-file flush); pending output can
  hold up to one parallel batch of blocks rather than one block. A raw
  or formatted dictionary seeds normal pre-parallel blocks and seeds
  the first parallel chunk only when that chunk starts at frame offset
  0 (one-shot first-chunk policy); later chunks have fresh empty
  history, so dictionary matches do not carry across later chunks, and
  formatted dictionary-ID/frame emission is unchanged. `Zstd::LibZstd`
  constructs `StreamingEncoder` with default `workers: 1` and stays
  single-threaded. Self-contained block/FSE/
  Huffman emission duplicated from `encoder.cr`.
- `src/zstd/streaming_decoder.cr` incremental streaming decoder
  (`StreamingDecoder` feed/next_output/finish/end_input/close state
  machine): resumable frame/header/block parsing, bounded circular
  sliding history ring (constant-time eviction, amortized growth; no
  whole-window copy per block, issue #52) with reusable block output
  buffer, incremental xxHash64/FCS checks, `Status::{NeedsInput,
  OutputFull, FrameComplete, OpenEnded}` (with `NeedMoreInput` /
  `NeedMoreOutput` enum aliases and shared `StreamingResult`
  predicates -- see `streaming_status.cr` above), header getters (`frame_header`,
  `frame_info`, `parser_state`), and history getters (`history_size`,
  `buffered_history_size`, `current_window_size`, `current_frame_decoded`).
  `finish` requires complete frames; `end_input`/`close` accept an open
  frame ending after a flushed non-final block (`OpenEnded`) while still
  rejecting truncated headers/blocks/bitstreams. Completion is latched
  across calls (`FrameComplete` is reported on the drain call even when
  the final block outlived the completing call); `feed_one_frame` stops
  at a frame boundary for the LibZstd adapter. `required_input_size` is
  backed by one internal requirement source shared with the parser
  steps; `drive` raises if `NeedInput` stalls with unconsumed input and
  `decompress_chunk` raises instead of dropping a remaining tail. Raw
  payloads decode directly from the caller slice when complete, input
  scratch is retained (bounded) across blocks, and negative `max_size`
  is rejected eagerly at construction with `LimitError`.
- `src/zstd/libzstd_compat.cr` libzstd-shaped streaming compatibility
  adapter (`Zstd::LibZstd`, issue #14): `InBuffer`/`OutBuffer`
  (`data`/`size`/`pos` cursors, reference types, pos honored),
  `EndDirective::{Continue, Flush, End}`, `create_cctx`/`create_dctx`,
  `CCtx#compress_stream2` (libzstd return: bytes remaining to flush,
  0 when drained/frame complete; `Flush` feeds offered `src` then
  flushes and `End` absorbs `src` first under backpressure; `Flush` is
  also allowed during a pending `End` drain, `Continue` is rejected
  without moving cursors, and a completed `End` auto-resets on the next
  call, `reset` only required after errors/partial frames),
  `Dctx#decompress_stream` stops at the current frame's end (leaving the
  next frame's bytes unconsumed) and returns a `Result` that includes
  `Zstd::StreamingResult` (`Status::{Hint, FrameComplete, OutputFull,
  OpenEnded}`, `needs_input?` true only for `Hint`,
  `flush_complete?`/`closed?` always false, `suggested_input_size` 0
  for terminal `FrameComplete`/`OpenEnded` and a nonzero
  parser-specific hint for `Hint`/`OutputFull`),
  `min_clevel`/`max_clevel` (`-131072..22`, no clamping —
  `ArgumentError` outside), `cstream_out_size`/`dstream_out_size`,
  and `is_error`/`get_error_name` mapping `Zstd::Error` subclasses to
  libzstd-style names (recorded in `ctx.last_error`; stream errors
  still raise). Specs: `spec/libzstd_compat_spec.cr`. The file is
  self-contained (relative requires) until `src/zstd.cr` requires it.
- `spec/spec_helper.cr` minitest setup and helpers (`bytes_of`,
  `random_bytes`, `zstd_cli`, `zstd_cli_compress`, `zstd_cli_decompress`);
  `zstd_cli` returns nil when the CLI is absent or `ZSTD_SKIP_CLI=1`.
- `spec/interop_spec.cr`, `spec/roundtrip_spec.cr`, `spec/error_spec.cr`
  integration, roundtrip/fuzz, and error specs.
- `spec/streaming_encoder_spec.cr` / `spec/streaming_decoder_spec.cr`
  streaming state-machine specs (bounded caps incl. 16,383 and 1 byte,
  resume cursors, arbitrary chunking, IO overloads, history/repeat/
  FSE-table carry-over, incremental checksum/FCS, header/history
  getters, open-ended ends). `spec/streaming_status_spec.cr` pins the
  unified status/result model (issue #11: every encoder/decoder
  status transition, paired counts, alias predicates/enums, typed
  errors instead of statuses, `LibZstd` mapping). `spec/streaming_differential_spec.cr`
  differentially tests streaming (incl. flush/open-frame bytes)
  against the `zstd` CLI; it skips without the CLI, and all
  CLI-dependent specs honor `ZSTD_SKIP_CLI=1` through `zstd_cli`.
- `spec/streaming_multithreading_spec.cr` streaming encoder `workers:`
  specs (issue #107): default/single-thread and sub-threshold
  byte-identical output, `workers < 1` `ArgumentError`, parallel
  roundtrips/CLI interop, bounded pending-output batches, flush/close
  open-frame compatibility, pool reuse/reset, and dictionary
  first-chunk seeding.
- `spec/openrsync_wire_spec.cr` openrsync wire contract (issue #16):
  one persistent context across files, `MAX_DATA_COUNT` (16,383-byte)
  chunking, `flush` after each file, never-finalized open frames,
  arbitrary wire re-chunking, tiny-cap backpressure, native *and*
  `LibZstd` adapter forms, reset reuse between transfers. Needs no
  CLI. Its open-frame contract is documented in README's "Streaming"
  and "Ending a stream" sections; keep them in sync when the streaming
  contract changes.
- `spec/capabilities_spec.cr` capability helpers (`available?`,
  level range, `version`, `SUPPORTS_*`); `spec/libzstd_compat_spec.cr`
  the `LibZstd` adapter specs (see that bullet above).
- `bench/bench.cr` release benchmark (stdlib only, no minitest);
  `bench/compare.cr` and `bench/throughput.cr` compare sizes and
  speed against the stock `zstd` CLI (both report single-thread and
  opt-in multithreaded `workers` columns, with the stock default-worker
  CLI column too; `benchmarks/bench_zstd_cr.cr --workers N` or
  `ZSTD_WORKERS=N` emits `ours-mt` CSV rows aggregated into a
  multithreaded section). `bench/streaming.cr` is an opt-in release
  benchmark (stdlib only, no minitest; `just bench-streaming`) for
  streaming encode/decode across configured windows (including the
  default 8 MiB window) and multi-window streams, random/incompressible
  input, small-flush and flush-every-chunk/block patterns, checksum-disabled
  decode, and GC allocation/RSS measurements (RSS prints `n/a` when
  `/proc/self/status` is unavailable); it verifies every roundtrip and
  is separate from the spec suite. `bench/incompressible.cr`
  (`just bench-incompressible`) is a one-shot random-incompressible
  microbenchmark guard reporting MB/s and allocation ratio, failing on
  repeated output-buffer growth. `bench/default_level.cr`
  (`just bench-default-level`) is the one-shot default-level guard:
  levels 2-3 must stay within 4x of level 1's best-of-reps compression
  time, and on text-like fixtures level 3 < level 2 < level 1 in size
  (each at least 1% below level 1); a repeating-4 KiB long-match fixture
  checks the speed bound without ratio requirements. It catches a return
  to the slow chain-matcher tier or unbounded long-match insertion.
  `bench/streaming_history.cr` (`just bench-streaming-history`) guards
  the streaming encoder's persistent hash chains (issue #106): default
  8 MiB-window streaming encode must stay within 4x of 64 KiB-window
  streaming encode on the same text-like input, catching a return to
  per-block full-history reinsertion.
- `scripts/interop.cr` runs the CLI interoperability specs
  (`crystal spec spec/interop_spec.cr`, warning + skips without the
  `zstd` CLI). Differential streaming verification beyond that lives
  in `spec/streaming_differential_spec.cr` (see above) -- CLI specs
  must `skip "zstd CLI not installed" unless zstd_cli`; because `zstd_cli`
  returns nil when `ZSTD_SKIP_CLI=1`, that skips all CLI specs uniformly.

## Build, test, lint

```sh
shards install
just test            # build once, run specs with --parallel 4
just test-serial     # build once, run specs serially
just lint            # ameba
just format          # crystal tool format src spec bench scripts benchmarks
just format-check    # crystal tool format --check src spec bench scripts benchmarks
just bench           # crystal run bench/bench.cr --release
just bench-compare   # crystal run bench/compare.cr --release (vs stock zstd CLI)
just bench-throughput # crystal run bench/throughput.cr --release (MB/s vs CLI)
just bench-streaming  # crystal run bench/streaming.cr --release (streaming/memory)
just bench-incompressible # crystal run bench/incompressible.cr --release (random guard)
just bench-default-level # crystal run bench/default_level.cr --release (default-level guard)
just bench-streaming-history # crystal run bench/streaming_history.cr --release (streaming-history guard)
just interop         # ./scripts/interop.cr (runs spec/interop_spec.cr)
```

`crystal spec` also works directly. CI installs the `zstd` CLI on Alpine so
interop tests run there.

## Pre-commit hook

Enable with `git config core.hooksPath .githooks`. The hook runs on staged
changes touching `.cr`, `shard.yml`, `shard.lock`, or `.ameba.yml`:

- scans staged added lines for credential patterns;
- runs `ameba --no-color` and requires it to be clean;
- scans the staged `spec/*_spec.cr` files for duplicate `describe` names
  (`scripts/check_describe.cr`);
- typechecks `src/zstd.cr`, `spec/spec_helper.cr`, every
  `spec/*_spec.cr`, every `bench/*.cr`, every `benchmarks/*.cr`
  (skipping optional-vendor harnesses whose vendored require is absent),
  and every `scripts/*.cr`, plus the combined spec suite, with
  `crystal build --no-codegen --warnings all --exclude-warnings lib
  --error-on-warnings`. Warnings are errors, so keep builds warning-free.

CI runs the same describe-name scan and typecheck, and runs specs with
`CRYSTAL_WORKERS=4 ... --parallel 4` on Crystal 1.19.0 and 1.22.2; a
compile-only job checks `src/zstd.cr` on Crystal 1.10.0.

Formatting is enforced separately with `just format-check`.

## Minitest rules (weirdbricks/minitest.cr fork)

- Use `describe "..." do` and `it "..." do`; every `it` needs a unique name
  within its describe class, and describe names must be unique across the
  suite because they become top-level classes.
- Spec files `require "./spec_helper"`. Assertions (`assert_equal`, `assert`,
  `refute`, `assert_nil`, `assert_raises`, `skip`, `flunk`) are minitest
  methods on the test class, not top-level functions.
- Tests cannot close over local variables defined in the `describe` body.
  Put setup and loops inside each `it`, or define helper methods on a module
  included into `Minitest::Spec`. Loops inside an `it` are fine.
- Use `assert_raises(SomeError) { ... }`, not Crystal spec's `expect_raises`.
  `assert_equal expected, actual, "message"`.
- Tests run in parallel (`--parallel 4`), so keep state per-test and avoid
  shared mutable globals. Use deterministic seeds for random data.
- CLI-dependent specs must `skip "zstd CLI not installed" unless zstd_cli` and
  use the helper methods rather than invoking the CLI directly. The `zstd_cli`
  helper returns nil when `ZSTD_SKIP_CLI=1`, so that disables all CLI specs.
- `skip` raises, and `assert_raises` returns the caught exception.

## Format gotchas

- FSE and Huffman bitstreams are read backwards from the end of their payload;
  the end marker/sentinel bit is part of the stream layout. Encoders build
  backward streams in reverse.
- Literals section and sequences section ordering inside a compressed block:
  literals first, then sequences; section sizes are encoded in compact forms.
- Repeat offsets have three history slots (including the special rules for
  literal length 0 and offset values 1..3); offset values 1..3 encode
  repeat-offset selections rather than literal distances.
- Both encoders emit repeat-offset codes 1..3: `offset_value_for` inverts
  `Decoder#resolve_offset` (initial slots {1, 4, 8}; ll == 0 code 1 selects
  r2, code 2 selects r3, code 3 selects `r1 - 1` and is only used when
  `r1 > 1`), and `updated_repeats` mirrors the decoder's canonical update.
  Repeat state is per frame and persists across blocks; in the streaming
  encoder it is only committed when a compressed block is actually emitted
  (raw fallbacks/RLE leave the decoder's state untouched) and resets on
  `reset`/`close`/`abandon`; `#repeat_offsets` exposes it.
- Blocks are at most 128 KiB (`MAX_BLOCK_SIZE`); frame window size comes from
  the window descriptor unless single-segment, where it is the frame content
  size. Decoder must enforce `max_window_size`, `max_size`, frame content size
  consistency, and checksum verification (`verify_checksum`).
- Checksums are the low 32 bits of XXH64 over the decoded frame content,
  stored little-endian. Encoder checksum flag controls emission; decoder
  must skip verification only when `verify_checksum: false`.
- Skippable frames (`0x184D2A50`..`0x184D2A5F`) carry a 4-byte little-endian
  payload size and are skipped; concatenated standard frames decode in order.
- Streaming state machines (README "Ending a stream" is the consumer
  contract; keep it and the specs in sync): encoder
  `feed`/`flush`/`finish`/`close`/`abandon` map to continue / flush
  (`Last_Block = 0`) / finish (`Last_Block = 1` + optional checksum) /
  open-seal (flush + seal, no final block/checksum) / immediate cancel
  (discard buffered + undrained). Only `finish` writes a final block
  and checksum. Once a capped `finish` emits the final block, even if
  its output is still draining (`NeedMoreOutput`), finalization is
  latched until `reset`: `feed`/`flush`/`compress_to_io` raise `Error`
  without consuming/writing, `close` drains the finish to
  `FrameComplete` (never open-seals an already-finalized frame), and
  `abandon` remains cancellation (discards the undrained tail, returns
  `Closed`). `abandon` is cancellation, not prefix-preserving: if
  pending output was partially delivered before it (an earlier call
  returned `NeedMoreOutput`), the delivered bytes may end mid-header,
  mid-block, or mid-checksum and `end_input` rejects them as truncated;
  only a fully drained `close` guarantees a decodable open-frame prefix
  (specs pin zero/partial/complete-delivery abandon outcomes). Each
  call's output cap is its slice size (or the
  explicit `max_output` of the `*_into` overloads, validated before
  anything is consumed/written); output is always a prefix of the
  unlimited-cap stream (verified identical at caps 1 and 16,383 over
  large incompressible input). Resume cursor is
  `Result#resume_input_offset` (== `input_consumed` for `feed`, 0 for
  `flush`/`finish`/`close`/`abandon`); `feed` drains pending output
  first and consumes no input until the drain completes (if it
  completes within the call, input is consumed later in the same
  call). Per-frame state --
  history (persistent circular ring logically trimmed to the declared
  window after each block), repeat
  offsets, previous-block FSE tables, incremental XXH64 -- persists
  across `feed`/`flush` boundaries within a frame and resets on
  `reset`/`close`/`abandon`; FSE tables and repeat offsets advance
  only when a compressed block is actually emitted (raw/RLE fallbacks
  leave decoder-visible state untouched). Streaming frame headers are
  always unknown-content-size, non-single-segment, with a window
  descriptor (default 8 MiB `0x68`; `window_size:`/`window_log:`
  1 KiB..8 MiB, mutually exclusive, rounded up to a representable
  value; emitted offsets never exceed the declared window).
- Streaming decoder lifecycle: `feed`/`next_output` return
  `NeedsInput`/`OutputFull`/`FrameComplete` only; `OpenEnded` is
  returned solely by `end_input`/`close` (alias) when input ends
  exactly at a flushed (`Last_Block = 0`) block boundary -- including
  header-only open frames -- with all output drained. An open end
  requires neither checksum nor FCS equality (over-declared FCS still
  raises incrementally), but still rejects empty streams, partial
  magic/header/skippable frames, partial block headers, truncated
  block payloads/bitstreams, and partial checksums. Strict `finish`
  requires complete frames and rejects open frames as truncated.
  After any successful end, `feed`/`next_output` raise `Error` until
  `reset`. Resumable parsing covers every field (magic, header
  fields at most 18 buffered bytes, 3-byte block headers, payloads,
  4-byte checksum, skippable size/payload); memory is bounded by one
  block/payload + one decoded block + circular history ring capped at
  the frame window (`history_size`/`buffered_history_size` alias,
  `current_window_size`, `current_frame_decoded`; retained history
  never exceeds the window). `frame_header`/`frame_info` are non-nil
  only while a standard frame is in progress. `decompress_chunk` loops
  `feed` internally over bounded buffers (default 4096).
- openrsync wire contract (the reason open frames exist): one
  persistent context per transfer, input in <= `MAX_DATA_COUNT`
  (16,383-byte) chunks, `flush` after each file, never `ZSTD_e_end` /
  `finish`, no reset between files; the receiver ends input with
  `end_input`/`close` expecting `OpenEnded`. Pinned by
  `spec/openrsync_wire_spec.cr` (native and `LibZstd` forms) and
  documented in README. When changing streaming semantics, update
  that spec, the README "Streaming"/"Ending a stream" sections, and the
  `Zstd::LibZstd` adapter (`Continue`/`Flush`/`End` ->
  `feed`/`flush`/`finish`; `Dctx#end_input`/`close` -> decoder
  `end_input`) together.
- `Zstd::LibZstd` adapter gotchas: buffers are reference types whose
  `pos` is honored from a nonzero start; `compress_stream2` returns
  bytes remaining to flush (0 = drained/frame complete only after
  offered `src` is absorbed): `Flush` feeds offered `src` then
  flushes pending input (and during a pending `End` continues draining
  it), and `End` absorbs remaining `src` input
  first under backpressure. A completed `End` auto-resets on the next
  call; `reset` remains for errors/partial frames. `Dctx#decompress_stream`
  returns a per-frame `Result` (`Hint`/`OutputFull`/`FrameComplete`/`OpenEnded`,
  stops consuming at the frame end, includes `Zstd::StreamingResult`
  predicates, `suggested_input_size` 0 for terminal `FrameComplete` and `OpenEnded`,
  nonzero parser-specific hints for `Hint`/`OutputFull`, `FRAME_INPUT_HINT`
  = 131,075 before input or when no precise parser hint exists) instead of
  the C return value. Errors
  *raise* and are recorded in `ctx.last_error` (query via
  `LibZstd.is_error`/`get_error_name`); `reset` is required after
  errors or partial frames before reuse, `set_level` refuses mid-frame,
  and levels are never clamped (`ArgumentError` outside
  `min_clevel..max_clevel`). Checksum defaults **on** here vs
  libzstd's default-off -- pass `checksum: false` to mirror libzstd.
  The adapter stays pure Crystal: no C symbols, pointers, or dlopen.
- Huffman/FSE encoder gotchas: Huffman literals cover the full
  0-255 range in both encoders (direct tree headers for alphabets
  ending at/below symbol 128; FSE-compressed weight headers, accuracy
  log 6, above that up to 256 symbols; 1- or 4-stream selection by
  actual section size against raw/RLE, raw is the fallback). Sequence
  FSE mode is chosen per symbol type per block by encoded cost among
  repeat/RLE/predefined/custom (LL/ML accuracy <= 9, OF <= 8); repeat
  mode needs a previous block's table within the same frame and is
  invalid for the first block. Keep `encoder.cr` and
  `streaming_encoder.cr` emission in lockstep (they are deliberately
  duplicated, self-contained implementations).
- Raw and formatted (`0xEC30A437`) dictionaries are supported via
  `dictionary : Bytes? = nil` on module APIs, `Encoder`/`Decoder`,
  `StreamingEncoder`/`StreamingDecoder`, and `LibZstd` contexts.
  Dictionary bytes are history before frame output: never emitted, never
  counted in output/FCS/checksum/`max_size`, copied at construction
  (caller slice immutable), re-seeded per frame (`reset`).
  `Zstd::Dictionary.parse` parses formatted dictionaries (magic, ID,
  Huffman tree, offsets/match-length/literals FSE tables, three repeat
  offsets, content); decoders seed Huffman/FSE tables and repeat offsets
  per frame and validate frame dictionary IDs (absent/zero accepts any
  dictionary; nonzero requires a matching formatted ID, with a
  supplied-but-wrong dictionary raising `CorruptionError` and no
  supplied dictionary raising `UnsupportedError`). Encoders
  accept raw/formatted dicts, seed content/repeats, and emit formatted
  dictionary IDs but do not reuse dictionary entropy tables. Decoders may
  address the whole dictionary while decoded output <= window, then only
  the last `window_size` bytes of dictionary/history; missing/wrong
  dictionary raises clear `CorruptionError`. Encoders emit only offsets
  within the declared window. Trailing garbage after a frame and truncated
  input raise `CorruptionError`.
- Encoder output must be standard frames decodable by the `zstd` CLI; keep
  raw, RLE, and compressed block support, raw/RLE/Huffman literals (including
  FSE-compressed weight headers), and predefined/RLE/custom/repeat FSE
  sequence tables.

## Release process

Tags must be `v<version>` matching `version:` in `shard.yml` exactly; the
release workflow (`.github/workflows/release.yml`, triggered on `v*` tag
pushes) runs the spec matrix (Crystal 1.22.2 and 1.19.0), a Crystal
1.10.0 source compile check, lint, format, describe-name, and typecheck
jobs and checks
`GITHUB_REF_NAME = v${version}` before creating or updating the GitHub
release. Release notes are generated from commits at create time
(`gh release create --verify-tag --generate-notes`); updating an existing
release uses only `gh release edit --verify-tag` because `gh release edit`
has no `--generate-notes` flag. The workflow does not read
`CHANGELOG.md`. Manual release checklist:

1. Bump `version:` in `shard.yml` (if needed) and add a matching section
   to `CHANGELOG.md` (Keep-a-Changelog style; release highlights,
   limitations, and the consumer `tag: v<version>` pin).
2. Update README/docs if the release changes installation or API notes,
   run `just test` / `just lint` / `just format-check` /
   `just bench-default-level` (the default-level one-shot guard must stay
   green: levels 2-3 within 4x of level 1 and smaller on text-like data).
3. Land on the default branch (`main`), then create and push the
   annotated tag, e.g.: `git tag -a v0.1.0 -m "v0.1.0"` and
   `git push origin v0.1.0`.
4. Verify: `gh run list --workflow Release` (or `gh run watch`), then
   `gh release view v0.1.0`. A consumer can then resolve the tag via
   `shards install` with `tag: v0.1.0` in its `shard.yml` (see README
   "Installation").
