#!/usr/bin/env bash
# Cross-build anyfs_native.node (win32 / ia32) for Electron (electron-legacy).
# Thin wrapper over build-win64.sh --arch=ia32.
set -euo pipefail
exec "$(dirname "$0")/build-win64.sh" --arch=ia32 "$@"
