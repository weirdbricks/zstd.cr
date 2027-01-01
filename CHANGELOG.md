# Changelog

All notable changes to zstd.cr are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Releases are tagged `v<version>` matching `version:` in `shard.yml`
exactly (e.g. `v0.1.0` for `version: 0.1.0`); the release workflow
verifies that match before publishing the GitHub release. Note that the
release workflow generates its GitHub release notes automatically from
commits (`gh release create --generate-notes`); this file is the curated
human-readable record and is not read by the workflow.

## [Unreleased]

## [0.3.0] - 2026-12-31

### Added

- Multithreaded streaming compression (issue #107):
  `Zstd::StreamingEncoder.new(..., workers: N)` (default `1`, getter
  `#workers`, `workers < 1` raises `ArgumentError`) compresses blocks
  across a reusable lazily created pool of Crystal `Thread` workers once
  at least the parallel threshold (`PARALLEL_MIN_SIZE` = two 128 KiB
  blocks, `262,144` bytes; scaled to `ceil(262144 /
  effective_block_size)` blocks for smaller configured windows) is
  buffered. `workers: 1` and sub-threshold inputs keep the existing
  stateful single-thread path with byte-identical output; parallel
  batches are independent one-block jobs in input order (chunks never
  span blocks, so for any `workers >= 2` output is independent of
  worker count and feed chunking; first batch the threshold count,
  later batches `max(workers, threshold blocks)` blocks, bounding
  buffered input/output to O(workers) blocks)
  encoded as standalone blocks under one standard stock zstd frame
  decodable by `Zstd.decompress`, `StreamingDecoder`, and the `zstd`
  CLI. Existing streaming status/backpressure/open-frame/rsync and
  dictionary behavior is preserved (a dictionary seeds only the first
  parallel chunk when it starts at frame offset 0; later chunks have
  fresh history; formatted dictionary-ID emission is unchanged).
  `StreamingDecoder` and the `LibZstd` adapter remain single-threaded.
  Added `spec/streaming_multithreading_spec.cr` and documented the
  option, threshold, pool, memory bounds, caveats, and dictionary
  seeding in README (`Multithreaded compression`, `Streaming`, and
  `Dictionaries`) and `AGENTS.md`.

### Consumer pin (openrsync and other shard consumers)

Pin the released tag in the consumer's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.3.0
```

(or `version: ~> 0.3.0`; then `shards install`).

## [0.2.3] - 2026-12-29

Patch release adding a streaming-encoder history regression guard for
issue #106 and documenting the persistent hash-chain behavior. The
streaming encoder already keeps persistent circular history and hash
chains across blocks/feed calls (issue #51), indexing only newly
appended positions instead of rebuilding the full 8 MiB window per
128 KiB block. No wire-format, API, or encoder behavior changes.

### Added

- `bench/streaming_history.cr` (`just bench-streaming-history`): release
  guard verifying roundtrips and requiring default 8 MiB-window
  streaming encode to stay within 4x of 64 KiB-window encode on
  text-like input, catching a regression to per-block full-history
  reinsertion (issue #106). README and AGENTS document the guard.

### Consumer pin (openrsync and other shard consumers)

Pin the released tag in the consumer's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.2.3
```

(or `version: ~> 0.2.3`; then `shards install`).

## [0.2.2] - 2026-12-27

Patch release restoring default-level (3) one-shot compression throughput
while preserving the issue #89 level separation. Wire format and public
API are unchanged: frames remain standard zstd frames decodable by the
`zstd` CLI and libzstd.

### Fixed

- Levels 2-3 one-shot compression use the fast scanner again with
  level-tuned interior insertion (issues #105, #89): levels 1/2/3 remain
  distinct and level 3 shrinks single-threaded text-like frames (about
  6-7% smaller than level 1 at 512 KiB-16 MiB) while restoring
  default-level throughput near the old fast tier instead of the 3-6x
  chain-matcher slowdown. Every-byte insertion applies only to short
  matches (up to 12/18 bytes) and longer matches use bounded three-point
  insertion, keeping repeated/long-match inputs fast. Added
  `spec/encoder_fast_tier_spec.cr`, the `bench/default_level.cr` guard
  (`just bench-default-level`; text-like ratio ordering plus a long-match
  speed bound), and release-checklist coverage.

### Consumer pin (openrsync and other shard consumers)

Pin the released tag in the consumer's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.2.2
```

(or `version: ~> 0.2.2`; then `shards install`).

## [0.2.1] - 2026-12-27

Maintenance release resolving the full MiMo review sweep (#77-#104)
plus follow-up benchmark validation. Wire format is unchanged: frames
remain standard zstd frames decodable by the `zstd` CLI and libzstd.
Highlights include streaming frame-completion/adapter correctness,
decoder allocation and dictionary-path performance, encoder plan
caching and allocation reuse, release/CI/benchmark hygiene, and broad
regression coverage (699 specs). Level 1 remains the fast scanner tier
(with repeat-offset codes); levels 2-3 use the chain matcher for smaller
frames at lower compression throughput. Follow-up validation restored
decoder throughput after the bit-reader refactor (macro-expanded readers
and a specialized seed-free sequence loop) and avoided materializing
non-winning FSE planner tables.

### Added

- Opt-in streaming and memory benchmarks (`bench/streaming.cr`, `just bench-streaming`; issue #75): release-mode throughput for streaming encode/decode across configured windows (including the default 8 MiB window) and multi-window streams, random/incompressible input, small-flush and flush-every-chunk/block patterns, checksum-disabled decode, and GC allocation/RSS measurements with graceful `n/a` fallbacks.
- Streaming decoder completion latching (`FrameComplete` survives a final block that outlives the completing call) and `feed_one_frame`; libzstd `Dctx#decompress_stream` now stops per frame (issues #77, #78).
- Shape-only `FSE::PlanChoice` planner contract, shared encoder/FSE plan caches keyed by frequencies and previous table (exact path also by code signature), and encoder parity/planning specs (issues #90, #101).
- Duplicate `describe` scan (`scripts/check_describe.cr`) wired into pre-commit and CI (issue #100), plus decoder frame-atomicity, dictionary fast-path, repeat-offset matrix, parity, overflow, and conformance regression specs.

### Changed

- Clarified `Zstd.decompress_to_io` memory behavior (issue #53): it is
  whole-frame buffered, not bounded-memory streaming. Each frame is
  decoded and validated (checksum/FCS) as a whole before its bytes are
  written, so peak memory is O(frame size) and a corrupt/truncated frame
  produces no partial writes for that frame (earlier complete frames in
  concatenated input are already written). Documentation now directs
  bounded-memory/incremental consumers to `Zstd::StreamingDecoder`.
- `Zstd::LibZstd` adapter semantics: `Flush` accepted during a pending `End` drain, auto-reset after a completed `End`, per-frame `decompress_stream`, and `Dctx::Result` now includes `StreamingResult` predicates with `needs_input?` true only for `Hint` (issues #78, #94).
- Low-level encoder effort: level 1 is the fast scanner tier with repeat-offset bookkeeping; levels 2-3 use the chain matcher with small depths so levels 1/2/3 are distinct and compress smaller (issue #89).
- Performance and allocation work: streaming encoder reuses pending input, sequence scratch, and bit writer (issues #80, #97); streaming decoder decodes complete payloads directly from the caller slice and retains bounded input scratch (#97); one-shot decoder uses the packed dictionary sequence loop, atomic unknown-size growth, and normalized decoded-frame coordinates (#81, #82, #87); chain ring reuse and small-literal literal selection (#96); offset == window accepted consistently (#95).
- CI runs specs with `CRYSTAL_WORKERS=4 --parallel 4` on Crystal 1.19.0 and 1.22.2 (the minitest fork needs `Time::Instant`), compile-checks `src/zstd.cr` on Crystal 1.10.0, scans describe names, and typechecks `bench/`, `benchmarks/`, and `scripts/` with warnings as errors; release checks use the same matrix and compile job (issue #99). Benchmarks pin stock `-T<workers>`, pass `--check`, report MT sizes, and use warmup plus best-of-5 (issues #83, #98).
- Release workflow creates releases with generated notes and updates existing releases via `gh release edit --verify-tag` only (issue #79); README/AGENTS document the updated contracts.

### Fixed

- Release publication is gated on the test, lint, and format checks (issue #59): the release workflow runs `crystal spec`, the formatting check, and ameba before verifying the tag/version match and creating or updating the GitHub release, so a failing tag cannot publish a release.
- Streaming decoder stalls and dropped tails are rejected (`required_input_size` shares one requirement source; `decompress_chunk` raises on unconsumed input), negative `max_size` is rejected eagerly, and open-frame one-shot rejection and default `max_window_size` are pinned (issues #85, #100, #104).
- Encoder periodic 1-2 byte tails emit raw instead of invalid matches (#88), Int64 size/bitstream arithmetic prevents bare `OverflowError` near 2 GiB/256 MiB (#102), big-endian bitstream flush retains bits (#92), and word-copy capacity slack is documented and widened to 64 bytes (#91).
- FSE/Huffman conformance: single-symbol FSE distributions are rejected, weight-FSE symbols are bounded by `max_bits`, and 12-bit formatted-dictionary Huffman trees are accepted (#93).
- FSE planner compares repeat/predefined/custom at zero slack across ideal and max accuracy logs with bounded named constants (#90); dead FSE constants/methods, unreachable bitstream/frame-header branches, and unused decoder/dictionary helpers are removed (#101, #103).
- Streaming encoder IO overloads latch a failed state so a raising `write` never re-feeds consumed input; `seal_closed`/`abandon` zero per-frame counters and re-init the checksum (#104).
- Decoder throughput restored after the bit-reader refactor via macro-expanded shared bit readers and a dedicated seed-free plain sequence loop; streaming encoder/decoder benchmarks improved throughput and allocation.

### Consumer pin (openrsync and other shard consumers)

Pin the released tag in the consumer's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.2.1
```

(or `version: ~> 0.2.1`; then `shards install`).

## [0.2.0] - 2026-12-27

Minor release on top of v0.1.4 adding opt-in multithreaded one-shot
compression and completing the per-cell libzstd parity work across small
periodic, incompressible, and text-like inputs plus small-frame
decompression. Wire format is unchanged: frames remain standard zstd
frames decodable by the `zstd` CLI and libzstd. Single-threaded output is
deterministic; large-fixture sizes are unchanged (the small 64 KiB
text-like matcher emits 10,603 bytes vs 10,131 before, still smaller than
libzstd's 10,664).

### Added

- Opt-in multithreaded one-shot compression (issue #39): `workers:` on
  `Zstd.compress` and `Zstd::Encoder` (default `1` keeps the existing
  single-threaded path and output unchanged). Large inputs (>= 256 KiB)
  split deterministically into contiguous 128 KiB-block chunks encoded on
  Crystal `Thread` workers as standalone blocks and concatenated into one
  standard frame with total FCS and whole-input checksum. `workers < 1`
  raises `ArgumentError`; streaming and `LibZstd` remain single-threaded.
  Level-1 16 MiB text-like throughput reaches ~1,530 MB/s with 4 workers
  versus ~854 MB/s for the default multithreaded stock CLI (issue #38).
- Multithreaded columns in `bench/compare.cr`, `bench/throughput.cr`, and
  the `benchmarks/` harness (`--workers N` / `ZSTD_WORKERS=N`, aggregated
  as an `ours-mt` report section), plus `spec/multithreading_spec.cr`.
- Direct RLE block emission for all-same input (issue #35): 64 KiB zeros
  at level 1 emits a minimal 15-byte RLE frame and benchmarks at ~9.8 GB/s
  vs libzstd's ~6.3 GB/s in-process; a regression spec pins the level-1
  RLE frame shape.
- Dedicated small-input fast matcher for 64 KiB text-like payloads
  (issue #30) and upfront raw-block detection for large incompressible
  inputs at all levels (issue #36), with regression specs; 16 MiB random
  compression is now about 2x faster than libzstd.
- Decoder scratch/table caches and inlined small-frame paths (issues #31
  and #33), matching or beating libzstd small-frame decompression.

### Changed

- 64 KiB periodic inputs use the periodic fast path with fast whole-input
  verification; tiny periodic literal sections skip Huffman setup; a
  single-symbol FSE plan shortcut preserves repeat tables; small
  high-entropy payloads use the fast block path with a faster entropy gate
  (issues #32 and #34).
- FSE encoding plans and packed sequence state are cached across reused
  encoder contexts; direct-row `FastFse` lookups and batched sequence bit
  flushes speed up 64 KiB text compression.
- Reused `Decoder` contexts retain immutable FSE/Huffman table descriptions
  and packed sequence info; FSE tables build into caller buffers; repeated
  offset 8/16 copies use pattern fills.
- README performance tables refreshed from current alternating benchmark
  runs: geometric-mean time ratio vs didactic-drunk/zstd.cr is 0.54x
  compress / 0.71x decompress at level 1, 0.50x / 0.66x at level 3, and
  0.25x / 0.64x at level 9.

### Limitations

- Pure Crystal only: no C bindings or `libzstd` linkage. `workers:` applies
  to one-shot `Zstd.compress`/`Zstd::Encoder` only; streaming and
  `LibZstd` remain single-threaded, and default `workers: 1` keeps the
  deterministic single-threaded path.
- Level-1 64 KiB text-like decompression is the only benchmark cell that
  can trail libzstd, and only within benchmark noise; all other cells lead.
- Benchmarks comparing with didactic-drunk/zstd.cr require a local system
  libzstd and a git-ignored clone of that shard (`benchmarks/README.md`).

### Consumer pin

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.2.0
```

## [0.1.4] - 2026-12-27

Performance parity release on top of v0.1.3. No public API or wire-format
changes; frames remain standard zstd frames decodable by the `zstd` CLI
and libzstd, with smaller output on the large text-like fixtures.

### Added

- Large-input fused encoder fast path for levels 1-3 (`write_fast_blocks`):
  single 12-byte-key hash table, explicit offsets, packed 16-byte sequence
  records, per-block frequency counting, and FSE state updates written
  straight into the sequence bitstream. Large text-like compression now
  beats both in-process libzstd and single-threaded stock `zstd` CLI across
  the issue #27 cells (~606-635 MB/s at 16 MiB levels 1/3 vs ~470-515 MB/s
  libzstd and ~347-396 MB/s single-thread CLI; ~558/568 MB/s at 1 MiB), with
  smaller output (2,444,595 bytes at 16 MiB vs stock 2,685,820/2,733,036).
- Regression spec covering the large non-periodic fused path at levels 1
  and 3, including CLI interoperability.
- Periodic fast path for large low-period inputs (issue #29): 16 MiB
  repetitive compression reaches multi-GB/s with unchanged output size.

### Changed

- FSE encoder planning for large streams reuses previous tables and skips
  needless custom table reconstruction; the fused path derives FSE table
  state transitions in one reverse pass. Bitstream writes use a reserved
  buffer with unchecked bit packing, and small fast-path literal sections
  skip Huffman table construction.
- Level 9 uses an 8-byte match key with a 32-step chain, improving both
  speed and ratio (~89-90 MB/s at 16 MiB vs 76.3 MB/s target; 2,088,118
  bytes vs stock 2,274,621).
- Decoder hot paths use packed FSE state tables, a split literal-length
  RLE fast path, quiet match copies, and outlined cold error paths
  (issue #28), matching libzstd decompression speed on text-like frames.
- `bench/compare.cr` and `bench/throughput.cr` pin the stock `zstd` CLI to
  one worker (`-T1`) so CLI comparisons match the single-threaded in-process
  measurements.

### Limitations

- Pure Crystal only: no C bindings or `libzstd` linkage. On hosts where the
  stock `zstd` CLI defaults to multiple workers, its default level-1
  throughput can exceed this single-threaded encoder; the benchmark
  harnesses pass `-T1` for an apples-to-apples comparison.
- Benchmarks comparing with didactic-drunk/zstd.cr require a local system
  libzstd and a git-ignored clone of that shard (`benchmarks/README.md`).

### Consumer pin

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.1.4
```

## [0.1.3] - 2026-12-27

Performance, correctness, and benchmark-tooling release on top of v0.1.2.
No public API or wire-format changes; emitted bytes are unchanged from
v0.1.2 on the encoder fixtures, and frames remain interoperable with the
`zstd` CLI/libzstd.

### Added

- Cross-library benchmark suite under `benchmarks/`: shared fixtures and
  timing (`support.cr`), in-process harnesses for zstd.cr and
  didactic-drunk/zstd.cr, a reusable-preallocated-buffer libzstd variant,
  and a Crystal CSV aggregator (`aggregate.cr`) producing Markdown
  reports.
- README performance comparison against didactic-drunk/zstd.cr (libzstd
  1.5.7): level 3 sizes/throughput table, level 1/3/9 geometric-mean
  ratios, and preallocated-buffer comparison.

### Changed

- Performance: text-like compression ~14% faster (145 -> 166 MB/s at
  16 MiB, level 3) and decompression ~3% faster (645 -> 665 MB/s) with
  byte-identical output. Per-sequence `Array#<<` replaced by a reused
  buffer, sequence-code computation rewritten without tuple returns or
  overflow traps, FSE planning short-circuits RLE plans and uses compact
  encode matrices, XXH64 has a faster one-shot/streaming loop (+12%),
  and checksum verification updates incrementally as blocks decode.
- Removed ~250 lines of dead per-sequence decoder code.

### Fixed

- Dictionary/window offset validation in both decoders: matches whose
  offset points into recent decoded output remain legal after decoded
  output passes the frame window (RFC 8878 restricts only offsets
  beyond the window). Regression spec added.
- `LibZstd::CCtx#set_level` refuses mid-frame changes after a fully
  consumed block instead of corrupting a half-emitted frame.
- Frame buffer growth raises `LimitError` instead of bare
  `OverflowError` for legal 1-2 GiB frames.
- Formatted dictionaries with zero repeat offsets are rejected at parse
  time; repeat-offset error gating is aligned across both decoders.

### Limitations

- Known performance gaps versus the faster of stock `zstd` CLI and
  in-process libzstd remain on text-like compression/decompression and
  16 MiB repetitive compression; tracked in issues #27, #28, and #29.
- Pure Crystal only: no C bindings or `libzstd` linkage. Benchmarks that
  compare with didactic-drunk/zstd.cr require a local system libzstd
  and a git-ignored clone of that shard (`benchmarks/README.md`).

### Consumer pin

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.1.3
```

## [0.1.2] - 2026-12-27

Performance improvements and tooling changes on top of v0.1.1. No API
or wire-format changes; frames remain spec-conformant and
interoperable (emitted sequences may differ where the matcher picks
different matches).

### Added

- Crystal tooling: `bench/compare.cr` benchmarks zstd.cr against the
  stock `zstd` CLI (sizes, ratios, compress/decompress timings),
  `bench/throughput.cr` compares MB/s and sizes against the CLI on
  large inputs with CLI startup overhead subtracted,
  `scripts/interop.cr` replaces the shell interop runner, and
  `.githooks/pre-commit` is now a stdlib-only Crystal script; no
  bash/python helper scripts remain.
- Documentation: README rewritten for readability; unrelated
  consumer-specific material removed.

### Changed

- Performance: the matcher now searches the whole frame window
  (hash chain over cross-block history, 5-byte keys), takes repeat
  offsets and backward match extension into account, and skips
  scanning incompressible blocks; levels 1-3 use a 16-step chain
  capped at an 8-byte accepted match. Output is smaller than stock
  `zstd -3` on the benchmark patterns (text-like, repetitive, zeros)
  and compression throughput roughly doubles on incompressible data.
  Emitted sequences differ from earlier releases wherever the matcher
  now picks different matches (encoder spec goldens updated); frames
  remain spec-conformant and interoperable.
- Performance: sequence entropy planning reuses per-encoder scratch
  buffers and precomputed symbol frequencies, builds custom FSE
  tables directly from the normalized counts (no description
  round-trip), and match extension is 16-byte unrolled; emitted
  bytes are identical to the previous planner.
- Performance: the encoder reuses its per-frame buffers, stops
  searching a hash chain once a match is long enough (levels 1-3:
  16 bytes; levels 4-8: 64), skips entropy coding for blocks that
  cannot beat a raw block, and encodes Huffman literal streams in a
  single pass; the decoder copies literals/matches through pointers,
  sizes its output buffer from the frame content size, and validates
  Huffman tables once at load instead of per symbol. Compression is
  ~8-18% faster and decompression up to ~2x faster on incompressible
  data (see the refreshed `README` benchmark table). Match acceptance
  changes which candidates the matcher picks at levels 1-3, so
  emitted sequences can differ slightly from earlier releases (three
  encoder spec goldens updated); frames remain spec-conformant and
  interoperable.

## [0.1.1] - 2026-12-27

Adds a unified streaming status/result model and exhaustive
multi-frame/skippable streaming coverage on top of v0.1.0.

### Added

- **Unified streaming result model** (`Zstd::StreamingResult`): both
  `StreamingEncoder::Result` and `StreamingDecoder::Result` expose
  consistent predicates (`need_more_input?`, `output_full?`,
  `need_more_output?`, `flush_complete?`, `frame_complete?`,
  `open_ended?`, `closed?`, `operation_complete?`/`drained?`,
  `terminal?`) with uniform counts (`bytes_consumed`/`bytes_produced`)
  alongside the existing status enums and fields. Encoder enum aliases
  (`NeedsInput`, `OutputFull`) and `Status::FlushComplete` make drained
  flushes explicit; `LibZstd::Dctx::Result` gains matching predicates
  and counts. Status/model docs include live encoder and decoder loops
  and the openrsync drained/rest mapping.
- **Multi-frame/skippable streaming spec**
  (`spec/streaming_multiframe_spec.cr`): concatenated encoder/CLI
  frames at every chunk split and tiny buffers, multiple frames in one
  chunk, skippable frames at every byte boundary (including boundary
  magics and large payloads), per-frame state reset, open-frame vs
  complete-frame endings, and CLI interop.

### Notes

- 505 `it` spec examples at release time.

## [0.1.0] - 2026-12-26

First tagged release. A pure-Crystal Zstandard (RFC 8878) codec — no C
bindings, no `libzstd`, no vendored C — with one-shot and streaming APIs
sufficient for openrsync-style consumers to pin and migrate to.

### Added

- **RFC 8878 codec**: standard frame parsing/encoding, raw/RLE/compressed
  blocks, raw/RLE/Huffman literals, FSE sequence decoding (predefined,
  RLE, FSE-compressed, and repeat table modes), repeat offsets, frame
  content size checks, skippable and concatenated frames, xxHash64
  content checksums, `frame_info` inspection, and bounded
  limits/errors (`Error`, `CorruptionError`, `UnsupportedError`,
  `LimitError`; `max_size`/`max_window_size`/`verify_checksum`).
  `decompress_to_io` streams decoded output to any `IO`.
- **Streaming APIs** (`Zstd::StreamingEncoder` / `Zstd::StreamingDecoder`):
  bounded-output caps with resume cursors (output is always a prefix of
  the unlimited-cap stream, down to 1-byte caps), arbitrary input
  chunking, `feed`/`flush`/`finish`/`close`/`abandon`/`reset` (and IO
  overloads / `compress_to_io`), never-finalized open frames
  (`flush` writes non-final blocks; `close`/`abandon` seal without a
  final block or checksum; the decoder's `end_input`/`close` accept an
  open end as `Status::OpenEnded` while strict `finish` rejects it),
  configurable streaming window (`window_size:`/`window_log:`,
  1 KiB–8 MiB, default 8 MiB descriptor), bounded sliding history,
  resumable header/block parsing, and incremental checksum/FCS tracking.
- **Encoder improvements**: repeat-offset codes 1..3 emitted whenever
  they resolve to the match offset; custom FSE sequence tables chosen
  per symbol type per block by encoded cost among repeat / RLE /
  predefined / custom normalized tables; full-range Huffman literal
  encoding (direct tree headers up to symbol 128, FSE-compressed weight
  headers up to 256 symbols) in both encoders.
- **Raw and formatted dictionaries**: `dictionary : Bytes? = nil` on
  the module APIs, `Encoder`/`Decoder`, `StreamingEncoder`/
  `StreamingDecoder`, and `LibZstd` contexts. Dictionary bytes are
  match-only history preceding the frame output (never emitted, counted
  in output/FCS/`max_size`, or checksummed); missing/wrong dictionaries
  raise a clear `CorruptionError`. Formatted dictionaries
  (`0xEC30A437`) are parsed by `Zstd::Dictionary.parse` into dictionary
  ID, Huffman tree, FSE tables, repeat offsets, and content; decoders
  seed entropy tables and repeat offsets per frame (treeless literals,
  repeat-mode sequence tables, dictionary repeat offsets) and validate
  frame dictionary IDs; encoders seed content/repeat offsets and emit
  the matching dictionary ID.
- **libzstd-shaped compatibility adapter** (`Zstd::LibZstd`): `InBuffer`/
  `OutBuffer` cursors, `EndDirective::{Continue, Flush, End}`
  `compress_stream2`, `decompress_stream`, level bounds
  (`min_clevel`/`max_clevel`), recommended stream sizes, and
  `is_error`/`get_error_name` mapping — for porting openrsync-style
  `ZstdEncoder`/`ZstdDecoder` loops with minimal mechanical changes.
- **Capability helpers**: `Zstd.available?` (always `true` — pure
  Crystal, nothing to load), `Zstd.min_level`/`max_level`/
  `default_level`/`version` (mirroring `Zstd::VERSION`, i.e. this
  shard's version), and `Zstd::SUPPORTS_STREAMING` /
  `SUPPORTS_LIBZSTD_COMPAT` (both always `true`).
- **openrsync contract**: the openrsync-compatible wire contract
  (one persistent context per transfer, ≤16,383-byte chunks, `flush`
  after each file, never-finalized open frames) is documented in
  `README.md` with complete streaming loops and migration notes for
  `openrsync-crystal-core` (delete its dynamic libzstd loader probe,
  replace availability/version/level queries with the capability
  helpers above, keep the `LibZstd` adapter loops). Pinned in-process
  by `spec/openrsync_wire_spec.cr` (native and adapter forms, no CLI
  needed), plus differential CLI streaming tests in
  `spec/streaming_differential_spec.cr`.
- **Tests**: 450 `it` spec examples at release time (unit, roundtrip,
  error, streaming, compat, capabilities, dictionary, openrsync-wire,
  CLI interop, and differential streaming specs). CLI-dependent specs
  skip when the `zstd` CLI is absent (or with `ZSTD_SKIP_CLI=1`).

### Limitations

- Pure Crystal only: no C bindings, no `libzstd` linkage, no dynamic
  loading. `Zstd.version` reports this shard's version, not a libzstd
  version.
- Encoder favours clarity over ratio: output is valid standard frames
  readable by the `zstd` CLI/libzstd, but sizes are typically larger
  than libzstd's, especially at higher levels. Levels select
  match-search effort on this library's own scale (default 3) and are
  **not clamped** — levels outside `-131072..22` raise `ArgumentError`.
- Formatted dictionary entropy tables are not reused by the encoders:
  frames are self-describing apart from the emitted dictionary ID and
  content/repeat-offset seeding. Repeat offsets must be in
  `1..dictionary content size`; malformed values (including values
  above `Int32::MAX`) are rejected at parse time with
  `CorruptionError`.
- Streaming encoder frames always use unknown content size
  (non-single-segment, window descriptor); there is no pledged-source-size
  parameter. One-shot `Zstd.decompress` rejects open-frame prefixes —
  use the streaming decoder's `end_input`/`close` for those.
- Tests that would require calling libzstd directly are deliberately
  skipped and documented, since the library has no C bindings;
  interoperability is verified against the `zstd` CLI instead
  (`scripts/interop.cr`, differential streaming specs).

### Consumer pin (openrsync and other shard consumers)

Pin the released tag in the consumer's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.1.0
```

(or `version: ~> 0.1.0`; then `shards install`).

[0.3.0]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.3.0
[0.2.3]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.2.3
[0.2.2]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.2.2
[0.2.1]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.2.1
[0.2.0]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.2.0
[0.1.4]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.1.4
[0.1.3]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.1.3
[0.1.2]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.1.2
[0.1.1]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.1.1
[0.1.0]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.1.0
