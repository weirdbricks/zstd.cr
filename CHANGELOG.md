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
- **Tests**: 505 `it` spec examples at release time (unit, roundtrip,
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
  content/repeat-offset seeding. Dictionary repeat offsets above
  `Int32::MAX` saturate in encoders (decoders keep full 64-bit values).
- Streaming encoder frames always use unknown content size
  (non-single-segment, window descriptor); there is no pledged-source-size
  parameter. One-shot `Zstd.decompress` rejects open-frame prefixes —
  use the streaming decoder's `end_input`/`close` for those.
- Tests that would require calling libzstd directly are deliberately
  skipped and documented, since the library has no C bindings;
  interoperability is verified against the `zstd` CLI instead
  (`scripts/interop.sh`, differential streaming specs).

### Consumer pin (openrsync and other shard consumers)

Pin the released tag in the consumer's `shard.yml`:

```yaml
dependencies:
  zstd:
    github: weirdbricks/zstd.cr
    tag: v0.1.0
```

(or `version: ~> 0.1.0`; then `shards install`). The external
`openrsync-crystal-core` repository does not yet depend on this shard —
it still probes libzstd dynamically — so updating its `shard.yml` to
the pin above (and applying the migration notes in `README.md`) is a
consumer-side follow-up after this tag is pushed; it is not part of
this repository's release commit.

[0.1.0]: https://github.com/weirdbricks/zstd.cr/releases/tag/v0.1.0
