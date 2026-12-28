# Cross-library benchmarks

This directory compares `zstd.cr` (pure-Crystal implementation in `../src`)
with [`didactic-drunk/zstd.cr`](https://github.com/didactic-drunk/zstd.cr)
(bindings to the system `libzstd`).

## Method

Both harnesses use the identical fixture generator, sizes (`64 KiB`, `1 MiB`, `16 MiB`),
patterns (`text-like`, `repetitive`, `random`, `zeros`), levels (default
`1 3 9`), checksum setting (`true`), and timing loop from `support.cr`.
Each library reuses its normal context objects (`Zstd::Encoder`/`Decoder`
vs `Zstd::Compress::Context`/`Zstd::Decompress::Context`); reported times
are the best of 5 reps after one warmup call. Every row verifies the
roundtrip (`status` must be `ok`).

The optional `bench_didactic_drunk_prealloc.cr` variant measures libzstd
with reusable preallocated output buffers, isolating its compute cost from
per-call output allocation (the `zstd.cr` `Bytes`-returning API does not
currently expose buffer reuse).

## Setup

The didactic-drunk binding is vendored locally (ignored by git) so the two
shards' matching `zstd` names do not collide:

```sh
git clone --depth 1 https://github.com/didactic-drunk/zstd.cr \
  benchmarks/vendor/didactic-drunk
```

Building it requires the system zstd development package (`libzstd` and
`pkg-config`), because it links against libzstd.

## Run

Run alternating processes to reduce thermal/order bias, then aggregate the
CSV files into a Markdown report:

```sh
mkdir -p benchmarks/results
crystal build --release benchmarks/bench_zstd_cr.cr -o /tmp/bench_zstd_cr
crystal build --release benchmarks/bench_didactic_drunk.cr -o /tmp/bench_didactic_drunk
crystal build --release benchmarks/bench_didactic_drunk_prealloc.cr \
  -o /tmp/bench_didactic_drunk_prealloc

for r in 1 2 3; do
  if [ $((r % 2)) -eq 1 ]; then
    /tmp/bench_zstd_cr 1 3 9 > benchmarks/results/ours_${r}.csv
    /tmp/bench_didactic_drunk 1 3 9 > benchmarks/results/drunk_${r}.csv
  else
    /tmp/bench_didactic_drunk 1 3 9 > benchmarks/results/drunk_${r}.csv
    /tmp/bench_zstd_cr 1 3 9 > benchmarks/results/ours_${r}.csv
  fi
done

# Optional multithreaded zstd.cr rows (4 workers), aggregated into a
# "Multithreaded zstd.cr" section with single-thread vs mt speedups.
for r in 1 2 3; do
  /tmp/bench_zstd_cr --workers 4 1 3 9 > benchmarks/results/mt_${r}.csv
done

/tmp/bench_didactic_drunk_prealloc 3 > benchmarks/results/drunk_prealloc_1.csv

crystal run benchmarks/aggregate.cr -- benchmarks/results \
  --out benchmarks/results/report.md
```

`bench_zstd_cr` also accepts `ZSTD_WORKERS=4` instead of `--workers 4`.
`aggregate.cr` recognizes `mt_*.csv` rows with lib name `ours-mt` and
adds the multithreaded comparison table. The stock-CLI comparison
scripts (`bench/compare.cr`, `bench/throughput.cr`) report both
single-threaded and multithreaded zstd.cr columns alongside the stock
CLI's `-T1` and pinned `-T<workers>` columns matching `--workers`
(default 4; the unpinned CLI default is never used). Both compress sides
run with checksum enabled (stock passes `--check`), timings are the best
of 5 runs after one discarded warmup call, and the output reports the
multithreaded frame sizes/ratios (fresh per-chunk history makes MT frames
larger). They compare in-process zstd.cr calls with full end-to-end CLI
invocations (stock includes process startup and stdin/stdout transport)
and subtract no process overhead; negative levels are passed to the CLI
as `--fast=N`.

Pass explicit levels to the harnesses if needed (for example
`/tmp/bench_zstd_cr 3`). `aggregate.cr` takes the minimum time per
`(level, pattern, size)` cell across all matching CSV files, checks that
compressed sizes are consistent across runs, and fails if any status is
not `ok`.

`benchmarks/results/` and `benchmarks/vendor/` are git-ignored.

## Streaming and allocation benchmarks

`bench/streaming.cr` is a separate, opt-in release benchmark for the
streaming code paths (stdlib only, no minitest, and not part of the test
suite). Run it with:

```sh
crystal run bench/streaming.cr --release -- [options]
# or:
just bench-streaming
# repeated runs:
crystal build bench/streaming.cr --release -o /tmp/zstd-streaming-bench
/tmp/zstd-streaming-bench --size 16MiB --reps 3 --section all
```

It covers four sections (select with `--section throughput|flush|checksum|memory|all`):

- **throughput**: `StreamingEncoder` -> `StreamingDecoder` encode/decode
  MB/s across `--windows` (default `64KiB,1MiB,default`, where `default`
  is the encoder's 8 MiB window) on long streams spanning multiple
  windows (`span` column), over the shared fixtures (`text-like`,
  `repetitive`, `random`, `zeros`). Random/incompressible input is
  included by default.
- **flush**: baseline stream vs `flush-small` (flush every
  `--flush-interval`, default 4 KiB) vs `flush-chunk` (flush every
  `--chunk`, default 64 KiB) vs `flush-block` (flush every 128 KiB
  block) at the default window on `--flush-input` bytes
  (default min(size, 1 MiB)).
- **checksum**: checksummed frame decode with verification enabled vs
  disabled (`verify_checksum: false`), reporting both MB/s and speedup.
- **memory**: per-operation GC `total_bytes` allocation delta and RSS
  delta/peak RSS (`/proc/self/status` on Linux; unavailable metrics print
  `n/a`) for streaming encode and decode across
  `--windows` on `--memory-input` bytes (default `--size`). Allocations
  include output result buffers; a full `GC.collect` runs before each
  snapshot.

Defaults are level 3, 16 MiB input, 64 KiB chunks, 3 timed reps (best
reported). Every row verifies the roundtrip and prints `ok` or
`MISMATCH`; the exit status is non-zero on any mismatch. Use `--help`
for the full option list and `--size`/`--windows`/`--patterns`/`--reps`
to shorten smoke runs (`--size 256KiB --windows 64KiB,default --reps 1`).
