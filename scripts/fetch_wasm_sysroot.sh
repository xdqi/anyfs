#!/usr/bin/env bash
# Thin compatibility wrapper around scripts/fetch_sysroot.sh wasm.
# Release tag pins live in scripts/lib/sysroot_tags.sh; see docs/wasm-sysroot.md.
set -euo pipefail
exec "$(cd "$(dirname "$0")" && pwd)/fetch_sysroot.sh" wasm "$@"
