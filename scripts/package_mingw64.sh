#!/bin/bash
# Package anyfs-reader Windows (Win64 / Win32) distribution.
# Run after: meson setup + ninja in build-anyfs-mingw{64,32}.
#
# Usage:
#   ./scripts/package_mingw64.sh [--target=mingw64|mingw32] [VERSION]
#
# The build's bin/ subdir is already a symlink farm covering the full
# runtime dependency closure (liblkl, libglib, libwinpthread, libpcre2,
# libintl, libiconv, libanyfs-qemublk, libbz2, libzstd, zlib).
# We just dereference-copy from there, strip everything, and tar it up.
set -euo pipefail

TARGET="${TARGET:-mingw64}"
VERSION=""
for arg in "$@"; do
    case "$arg" in
        --target=*) TARGET="${arg#--target=}" ;;
        -h|--help)  awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        -*)         echo "unknown argument: $arg" >&2; exit 2 ;;
        *)          VERSION="$arg" ;;
    esac
done
VERSION="${VERSION:-0.1.0}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"

case "$TARGET" in
    mingw64) ARCH_LABEL="win64"; TITLE="Win64"; STRIP_NAME="x86_64-w64-mingw32-strip" ;;
    mingw32) ARCH_LABEL="win32"; TITLE="Win32"; STRIP_NAME="i686-w64-mingw32-strip" ;;
    *)       echo "error: unsupported --target=$TARGET (use mingw64 or mingw32)" >&2; exit 2 ;;
esac
if [[ -x "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/$STRIP_NAME" ]]; then
    DEF_STRIP="$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/$STRIP_NAME"
else
    DEF_STRIP="$STRIP_NAME"
fi

BUILDDIR="${BUILDDIR:-$SCRIPT_DIR/../build-anyfs-$TARGET}"
STRIP="${STRIP:-$DEF_STRIP}"
OUTDIR="${OUTDIR:-/tmp/anyfs-$ARCH_LABEL}"
ARCHIVE="anyfs-reader-${VERSION}-${ARCH_LABEL}.tar.gz"

if [[ ! -d "$BUILDDIR/bin" ]]; then
    echo "error: $BUILDDIR/bin not found — run meson + ninja first" >&2
    exit 1
fi

echo "=== Packaging anyfs-reader ${VERSION} for ${TITLE} ==="
rm -rf "$OUTDIR"
mkdir -p "$OUTDIR"

# Dereference-copy real .exe + .dll out of the symlink farm.
#
# Excluded:
#   test_*.exe       — dev-only, not user-facing
for f in "$BUILDDIR"/bin/*.exe "$BUILDDIR"/bin/*.dll; do
    [[ -e "$f" ]] || continue
    name="$(basename "$f")"
    case "$name" in
        test_*) continue ;;
    esac
    cp -L "$f" "$OUTDIR/$name"
done

# Pull in other user-facing exes that live outside bin/.
# anyfs-lspart's imports (kernel32, msvcrt, libwinpthread, liblkl) are
# all covered by the DLLs above.
EXTRA_EXES=( "src/lspart/anyfs-lspart.exe" )
for rel in "${EXTRA_EXES[@]}"; do
    src="$BUILDDIR/$rel"
    if [[ -f "$src" ]]; then
        cp -L "$src" "$OUTDIR/$(basename "$rel")"
    else
        echo "warning: $rel not built — run \`ninja -C $BUILDDIR\` first" >&2
    fi
done

# Strip everything for size. liblkl.dll alone drops from ~220 MiB to ~15 MiB.
for f in "$OUTDIR"/*.exe "$OUTDIR"/*.dll; do
    "$STRIP" "$f"
done

if [[ "$TARGET" == "mingw32" ]]; then
    "$SCRIPT_DIR/check_winxp_abi.sh" "$OUTDIR"
else
    "$SCRIPT_DIR/check_win7_abi.sh" "$OUTDIR"
fi

# Tarball
cd "$(dirname "$OUTDIR")"
rm -f "$ARCHIVE"
tar czf "$ARCHIVE" "$(basename "$OUTDIR")"
SIZE="$(du -h "$ARCHIVE" | cut -f1)"

echo "=== Created: $(pwd)/$ARCHIVE ($SIZE) ==="
echo ""
echo "Contents:"
ls -1 "$OUTDIR" | sed 's/^/  /'
echo ""
echo "Usage on Windows (PowerShell or cmd):"
echo "  anyfs-lspart.exe <disk.img>                    # list partitions (use PATH col)"
echo "  anyfs-ksmbd.exe  <disk.img> --share disk0/p1   # serve via SMB3"
echo "  anyfs-nfsd.exe   <disk.img> --share disk0/p1   # serve via NFSv4"
