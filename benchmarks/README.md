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
CLI's `-T1` and default-worker columns (`--workers N`, default 4).
They compare in-process zstd.cr calls with full end-to-end CLI
invocations (stock includes process startup and stdin/stdout transport),
subtract no process overhead, and report means over reps for
`bench/compare.cr` and best-of-reps for `bench/throughput.cr`;
negative levels are passed to the CLI as `--fast=N`.

Pass explicit levels to the harnesses if needed (for example
`/tmp/bench_zstd_cr 3`). `aggregate.cr` takes the minimum time per
`(level, pattern, size)` cell across all matching CSV files, checks that
compressed sizes are consistent across runs, and fails if any status is
not `ok`.

`benchmarks/results/` and `benchmarks/vendor/` are git-ignored.
