#!/usr/bin/env bash
# Assemble the native payload of a packaged app into one directory:
#
#   <dest>/anyfs_native.node     the N-API addon (required)
#   <dest>/drivelist.node        drive enumeration, from the drivelist-anyfs
#                                checkout next to this repository
#   <dest>/*.dll                 win32: the addon's runtime DLL closure
#
# package.sh copies the directory as-is into resources/native/. CI uploads
# it as the anyfs-native-<platform>-<arch> artifact, so the packaging job
# never needs the LKL/QEMU build trees.
#
# Everything is stripped of debug info here, where the matching toolchain is
# available (liblkl.dll: ~220 MiB -> ~15 MiB).
#
# Usage: collect-native.sh <linux|win32> [--arch=x64|ia32] <dest-dir>
# Inputs (environment, defaults match the local build layout):
#   ANYFS_NATIVE_NODE  addon to ship
#   DRIVELIST_NODE     drivelist addon
#   win32 x64:  LKL_MINGW64, QEMU_BLD_MINGW64, MINGW_SYSROOT
#   win32 ia32: LKL_MINGW32, QEMU_BLD_MINGW32, MINGW_SYSROOT
set -euo pipefail

platform="${1:?usage: collect-native.sh <linux|win32> [--arch=x64|ia32] <dest-dir>}"
shift
arch="x64"
if [[ "${1:-}" == --arch=* ]]; then
    arch="${1#--arch=}"
    shift
fi
dest="${1:?usage: collect-native.sh <linux|win32> [--arch=x64|ia32] <dest-dir>}"

script_dir="$(cd "$(dirname "$0")" && pwd)"
ts_root="$(cd "$script_dir/../../.." && pwd)"
repo_root="$(cd "$ts_root/.." && pwd)"
if [[ -f "$repo_root/scripts/lib/config.sh" ]]; then
    # shellcheck source=../../../../scripts/lib/config.sh
    source "$repo_root/scripts/lib/config.sh"
fi
msys_prefix="${MSYS_PREFIX:-${ANYFS_TOOLCHAINS_MSYS2_CROSS:-/opt/msys2-cross}}"
qemu_src="${QEMU_SRC:-${ANYFS_PATHS_QEMU_SRC:-$HOME/qemu}}"

rm -rf "$dest"
mkdir -p "$dest"

dll_search_dirs=()
case "$platform/$arch" in
linux/x64)
    node="${ANYFS_NATIVE_NODE:-$ts_root/packages/anyfs-native/build/Release/anyfs_native.node}"
    drivelist="${DRIVELIST_NODE:-$repo_root/../drivelist-anyfs/build/Release/drivelist.node}"
    strip_cmd=(strip --strip-debug)
    ;;
win32/x64)
    node="${ANYFS_NATIVE_NODE:-$ts_root/packages/anyfs-native/build-win64/anyfs_native.node}"
    drivelist="${DRIVELIST_NODE:-$repo_root/../drivelist-anyfs/build-win64/drivelist.node}"
    strip_cmd=("${STRIP:-$msys_prefix/bin/x86_64-w64-mingw32-strip}" --strip-debug)
    objdump_bin="${OBJDUMP:-$msys_prefix/bin/x86_64-w64-mingw32-objdump}"
    mingw="${MINGW_SYSROOT:-$msys_prefix/mingw64}"
    lkl_dir="${LKL_MINGW64:-$repo_root/lkl-mingw64}/tools/lkl/lib"
    qemu_dir="${QEMU_BLD_MINGW64:-$qemu_src/build-anyfs-mingw64}"
    dll_search_dirs=("$lkl_dir" "$qemu_dir" "$mingw/bin")
    ;;
win32/ia32)
    node="${ANYFS_NATIVE_NODE:-$ts_root/packages/anyfs-native/build-win32/anyfs_native.node}"
    drivelist="${DRIVELIST_NODE:-$repo_root/../drivelist-anyfs/build-win32/drivelist.node}"
    strip_cmd=("${STRIP:-$msys_prefix/bin/i686-w64-mingw32-strip}" --strip-debug)
    objdump_bin="${OBJDUMP:-$msys_prefix/bin/i686-w64-mingw32-objdump}"
    mingw="${MINGW_SYSROOT:-$msys_prefix/mingw32}"
    overlay_sysroot="${MINGW32_SYSROOT:-${ANYFS_PATHS_MINGW32_SYSROOT:-$repo_root/.toolchain/mingw32-sysroot}}"
    [[ -d "$overlay_sysroot/bin" ]] || {
        echo "collect-native: missing mingw32 XP overlay at $overlay_sysroot/bin" >&2
        exit 1
    }
    lkl_dir="${LKL_MINGW32:-$repo_root/lkl-mingw32}/tools/lkl/lib"
    qemu_dir="${QEMU_BLD_MINGW32:-$qemu_src/build-anyfs-mingw32}"
    dll_search_dirs=("$lkl_dir" "$qemu_dir" "$overlay_sysroot/bin" "$mingw/bin")
    ;;
*)
    echo "collect-native: unsupported platform/arch '$platform/$arch'" >&2
    exit 2
    ;;
esac

[[ -f "$node" ]] || { echo "collect-native: missing $node" >&2; exit 1; }
cp -- "$node" "$dest/anyfs_native.node"
[[ -f "$drivelist" ]] || { echo "collect-native: missing $drivelist (drivelist-anyfs build)" >&2; exit 1; }
cp -- "$drivelist" "$dest/drivelist.node"
roots=("$dest/anyfs_native.node" "$dest/drivelist.node")

if [[ "$platform" == win32 ]]; then
    OBJDUMP="$objdump_bin" bash "$script_dir/collect-win64-dlls.sh" "$dest" "${roots[@]}" -- \
        "${dll_search_dirs[@]}"
fi

for f in "$dest"/*; do
    case "$f" in *.node|*.dll) "${strip_cmd[@]}" "$f" ;; esac
done

if [[ "$platform/$arch" == win32/ia32 ]]; then
    "$repo_root/scripts/check_winxp_abi.sh" "$dest"
elif [[ "$platform" == win32 ]]; then
    "$repo_root/scripts/check_win7_abi.sh" "$dest"
fi

echo "collect-native: $platform/$arch payload in $dest"
ls -l "$dest"
