#!/usr/bin/env bash
# scripts/lib/mingw32-pkg-config.sh — relocatable pkg-config wrapper for
# mingw32 (Windows XP SP3) builds.
#
# msys2-cross's i686-w64-mingw32-pkg-config unconditionally overwrites
# PKG_CONFIG_LIBDIR and sets PKG_CONFIG_SYSROOT_DIR=$MSYS_PREFIX (because
# MSYS2 .pc files hard-code prefix=/mingw32), which ignores an overlay
# sysroot or corrupts absolute overlay prefixes.
#
# Instead, invoke msys2-cross's bundled pkgconf with --define-prefix and
# PKG_CONFIG_SYSROOT_DIR unset, searching the XP overlay sysroot BEFORE
# $MSYS_PREFIX/mingw32 so every .pc file resolves its own prefix cleanly.
set -euo pipefail

if [[ -z "${ANYFS_PATHS_MINGW32_SYSROOT:-}" || -z "${ANYFS_TOOLCHAINS_MSYS2_CROSS:-}" ]]; then
    # shellcheck source=config.sh
    source "$(cd "$(dirname "$0")" && pwd)/config.sh"
fi

OVERLAY="$ANYFS_PATHS_MINGW32_SYSROOT"
MSYS_PREFIX="$ANYFS_TOOLCHAINS_MSYS2_CROSS"

PKGCONF="$MSYS_PREFIX/libexec/pkgconf"
if [[ ! -x "$PKGCONF" ]]; then
    PKGCONF="$(command -v pkgconf || command -v pkg-config || true)"
fi
if [[ -z "$PKGCONF" || ! -x "$PKGCONF" ]]; then
    echo "mingw32-pkg-config: pkgconf not found under $MSYS_PREFIX/libexec or PATH" >&2
    exit 1
fi

unset PKG_CONFIG_SYSROOT_DIR
unset PKG_CONFIG_PATH
export PKG_CONFIG_LIBDIR="$OVERLAY/lib/pkgconfig:$MSYS_PREFIX/mingw32/lib/pkgconfig:$MSYS_PREFIX/mingw32/share/pkgconfig"

exec "$PKGCONF" --define-prefix "$@"
