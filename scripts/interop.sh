#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v crystal >/dev/null 2>&1; then
  echo "interop: crystal is not installed or not on PATH" >&2
  exit 1
fi

if command -v zstd >/dev/null 2>&1; then
  echo "interop: using $(zstd --version)"
else
  echo "interop: zstd CLI not found; CLI interop tests will be skipped" >&2
fi

exec crystal spec spec/interop_spec.cr "$@"
