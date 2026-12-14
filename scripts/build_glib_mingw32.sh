#!/bin/bash
# Cross-build GLib (DLLs + import libs + .pc) into an msys2-cross mingw32
# prefix. Upstream MSYS2 dropped mingw-w64-i686-glib2 while keeping the core
# mingw32 libs (zlib, pcre2, libffi, gettext-runtime, libiconv, curl, zstd,
# bzip2), so mingw32 builds supply GLib from the pinned source in
# scripts/lib/sysroot_sources.sh.
#
# Usage:
#   ./scripts/build_glib_mingw32.sh [--prefix=DIR] [--work=DIR] [-j N]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck source=lib/sysroot_sources.sh
source "$SCRIPT_DIR/lib/sysroot_sources.sh"

MSYS_PREFIX="$ANYFS_TOOLCHAINS_MSYS2_CROSS"
WORK=""
JOBS="$(nproc)"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix=*) MSYS_PREFIX="${1#--prefix=}" ;;
        --work=*)   WORK="${1#--work=}" ;;
        -j)         JOBS="$2"; shift ;;
        -j*)        JOBS="${1#-j}" ;;
        -h|--help)  awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *)          echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

MSYS_PREFIX="$(cd "$MSYS_PREFIX" && pwd)"
SYS="$MSYS_PREFIX/mingw32"
export PATH="$MSYS_PREFIX/bin:$PATH"

command -v i686-w64-mingw32-gcc >/dev/null || { echo "i686-w64-mingw32-gcc not found under $MSYS_PREFIX/bin" >&2; exit 1; }
command -v i686-w64-mingw32-pkg-config >/dev/null || { echo "i686-w64-mingw32-pkg-config not found under $MSYS_PREFIX/bin" >&2; exit 1; }

if i686-w64-mingw32-pkg-config --exact-version="$GLIB_V" glib-2.0 >/dev/null 2>&1 \
   && [[ -f "$SYS/bin/libglib-2.0-0.dll" && -f "$SYS/lib/libglib-2.0.dll.a" ]]; then
    echo "build_glib_mingw32: glib $GLIB_V already installed in $SYS"
    exit 0
fi

CLEAN_WORK=0
if [[ -z "$WORK" ]]; then
    mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}"
    WORK="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/anyfs-glib-mingw32.XXXXXX")"
    CLEAN_WORK=1
else
    mkdir -p "$WORK"
fi
trap '[[ $CLEAN_WORK -eq 1 ]] && rm -rf "$WORK"' EXIT

TAR="$WORK/glib-$GLIB_V.tar.xz"
if [[ ! -f "$TAR" ]]; then
    curl -fsSL --retry 3 -o "$TAR" "$GLIB_URL"
fi
echo "$GLIB_SHA  $TAR" | sha256sum -c -

rm -rf "$WORK/glib-$GLIB_V" "$WORK/build"
tar -xf "$TAR" -C "$WORK"

CROSS="$WORK/cross-mingw32.ini"
cat > "$CROSS" <<EOF
[binaries]
c = '$MSYS_PREFIX/bin/i686-w64-mingw32-gcc'
cpp = '$MSYS_PREFIX/bin/i686-w64-mingw32-g++'
ar = '$MSYS_PREFIX/bin/i686-w64-mingw32-ar'
strip = '$MSYS_PREFIX/bin/i686-w64-mingw32-strip'
windres = '$MSYS_PREFIX/bin/i686-w64-mingw32-windres'
pkg-config = '$MSYS_PREFIX/bin/i686-w64-mingw32-pkg-config'

[built-in options]
c_args = ['-I$SYS/include']
cpp_args = ['-I$SYS/include']
c_link_args = ['-L$SYS/lib']
cpp_link_args = ['-L$SYS/lib']

[properties]
sys_root = '$SYS'

[host_machine]
system = 'windows'
cpu_family = 'x86'
cpu = 'i686'
endian = 'little'
EOF

# Keep host pkg-config paths out so native x86_64 libs never leak into the i686 build.
PKG_CONFIG_LIBDIR="$SYS/lib/pkgconfig:$SYS/share/pkgconfig" \
PKG_CONFIG_PATH="" \
meson setup "$WORK/build" "$WORK/glib-$GLIB_V" \
    --cross-file="$CROSS" \
    --prefix="$SYS" \
    --libdir=lib \
    --buildtype=release \
    --default-library=shared \
    -Dtests=false \
    -Dglib_debug=disabled \
    -Dglib_assert=false \
    -Dglib_checks=false \
    -Dman-pages=disabled \
    -Ddocumentation=false \
    -Dintrospection=disabled \
    -Dnls=disabled \
    -Dsysprof=disabled \
    -Dlibelf=disabled

ninja -C "$WORK/build" -j "$JOBS"
ninja -C "$WORK/build" install

i686-w64-mingw32-pkg-config --modversion glib-2.0
ls -la "$SYS/bin/libglib-2.0-0.dll" "$SYS/lib/libglib-2.0.dll.a"
echo "build_glib_mingw32: installed glib $GLIB_V into $SYS"
