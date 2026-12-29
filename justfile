# zstd.cr - developer task runner
# `just` with no arguments lists all recipes.

abs_spec_bin := justfile_directory() + "/.crystal-build-cache/spec_bin"

default:
    @just --list

deps:
    shards install

build-spec:
    mkdir -p .crystal-build-cache
    crystal build spec/spec_helper.cr spec/*_spec.cr -o {{abs_spec_bin}}

test: build-spec
    CRYSTAL_WORKERS=4 {{abs_spec_bin}} --parallel 4

test-serial: build-spec
    CRYSTAL_WORKERS=1 {{abs_spec_bin}}

lint:
    ameba

format:
    crystal tool format src spec bench scripts benchmarks

format-check:
    crystal tool format --check src spec bench scripts benchmarks

bench:
    crystal run bench/bench.cr --release

bench-compare:
    crystal run bench/compare.cr --release

bench-throughput:
    crystal run bench/throughput.cr --release

bench-streaming:
    crystal run bench/streaming.cr --release

bench-incompressible:
    crystal run bench/incompressible.cr --release

bench-default-level:
    crystal run bench/default_level.cr --release

bench-streaming-history:
    crystal run bench/streaming_history.cr --release

interop:
    ./scripts/interop.cr

ci: deps test lint format-check
