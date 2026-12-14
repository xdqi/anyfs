#!/usr/bin/env bash
# Cross-build anyfs_native.node (win64 or win32/ia32) for Electron using the
# msys2-cross mingw-w64 toolchain. binding.gyp can't easily cross-compile, so
# we drive the build by hand.
#
# Statically links libanyfs_core.a, then dynamically links against two
# pre-built DLLs that anyfs-ksmbd.exe already uses:
#   - liblkl.dll                 (LKL kernel; 353 MB static .a overflows
#                                 PE32+ 32-bit relocs on win64)
#   - libanyfs-qemublk.dll       (QEMU block layer + format drivers)
# Plus glib-2.0.dll.a from msys2-cross.
#
# napi symbols come from node.lib (electron's import lib). We link with
# `ld.lld --delayload=node.exe` so the resulting PE has node.exe in its
# *delay* import directory — no real node.exe DLL is needed at runtime.
# binding.cc registers __pfnDliNotifyHook2 to redirect node.exe lookups
# to GetModuleHandle(NULL), so napi_* symbols are resolved against the
# host EXE (electron.exe / anyfs-demo.exe). See:
# [[mingw-delayload-lld]] in memory for why this works.
#
# Usage:
#   build-win64.sh [--arch=x64|ia32]
#
# Output:
#   x64:  build-win64/anyfs_native.node  (PE32+ x86_64)
#   ia32: build-win32/anyfs_native.node  (PE32  i386)
set -euo pipefail

ARCH="${ARCH:-x64}"
for arg in "$@"; do
    case "$arg" in
        --arch=*) ARCH="${arg#--arch=}" ;;
        -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) echo "build-win64: unknown argument: $arg" >&2; exit 2 ;;
    esac
done

cd "$(dirname "$0")/.."
SRC=$PWD
REPO_ROOT="$(cd "${REPO_ROOT:-$SRC/../../..}" && pwd)"

if [[ -f "$REPO_ROOT/scripts/lib/config.sh" ]]; then
    # shellcheck source=../../../../scripts/lib/config.sh
    source "$REPO_ROOT/scripts/lib/config.sh"
fi

ELECTRON_VER_SCRIPT="$REPO_ROOT/ts/examples/electron-demo/scripts/electron-version.mjs"
if [[ -z "${ELECTRON_VERSION:-}" && -f "$ELECTRON_VER_SCRIPT" ]]; then
    ELECTRON_VERSION="$(node "$ELECTRON_VER_SCRIPT" --platform=win32)"
fi
ELECTRON_VERSION=${ELECTRON_VERSION:-44.12.2}
if [[ -z "${DIST_URL:-}" && -f "$ELECTRON_VER_SCRIPT" ]]; then
    DIST_URL="$(node "$ELECTRON_VER_SCRIPT" --platform=win32 --dist-url)"
fi
DIST_URL=${DIST_URL:-https://thorium.rocks/electron-legacy/headers}

MSYS_PREFIX=${MSYS_PREFIX:-${ANYFS_TOOLCHAINS_MSYS2_CROSS:-/opt/msys2-cross}}

LINUX_SRC=${LINUX_SRC:-${ANYFS_PATHS_LINUX_SRC:-$HOME/linux}}
QEMU_SRC=${QEMU_SRC:-${ANYFS_PATHS_QEMU_SRC:-$HOME/qemu}}

OVERLAY_SYSROOT=""
case "$ARCH" in
    x64)
        MINGW_TARGET=mingw64
        CROSS_PREFIX=${CROSS_PREFIX:-$MSYS_PREFIX/bin/x86_64-w64-mingw32-}
        MINGW_SYSROOT=${MINGW_SYSROOT:-$MSYS_PREFIX/mingw64}
        GLIB_DLL_A="$MINGW_SYSROOT/lib/libglib-2.0.dll.a"
        QEMU_BLD_MINGW=${QEMU_BLD_MINGW64:-$QEMU_SRC/build-anyfs-mingw64}
        LKL_MINGW=${LKL_MINGW64:-$REPO_ROOT/lkl-mingw64}
        ANYFS_CORE_MINGW=${ANYFS_CORE_MINGW64:-$REPO_ROOT/build-anyfs-mingw64/libanyfs_core.a}
        LIBBLKID_MINGW=${LIBBLKID_MINGW64:-$REPO_ROOT/build-blkid-mingw64/lib/libblkid.a}
        NODE_LIB_SUBDIR=win-x64
        OUT=$SRC/build-win64
        ;;
    ia32)
        MINGW_TARGET=mingw32
        CROSS_PREFIX=${CROSS_PREFIX:-$MSYS_PREFIX/bin/i686-w64-mingw32-}
        MINGW_SYSROOT=${MINGW_SYSROOT:-$MSYS_PREFIX/mingw32}
        OVERLAY_SYSROOT=${MINGW32_SYSROOT:-${ANYFS_PATHS_MINGW32_SYSROOT:-$REPO_ROOT/.toolchain/mingw32-sysroot}}
        GLIB_DLL_A="$OVERLAY_SYSROOT/lib/libglib-2.0.dll.a"
        QEMU_BLD_MINGW=${QEMU_BLD_MINGW32:-$QEMU_SRC/build-anyfs-mingw32}
        LKL_MINGW=${LKL_MINGW32:-$REPO_ROOT/lkl-mingw32}
        ANYFS_CORE_MINGW=${ANYFS_CORE_MINGW32:-$REPO_ROOT/build-anyfs-mingw32/libanyfs_core.a}
        LIBBLKID_MINGW=${LIBBLKID_MINGW32:-$REPO_ROOT/build-blkid-mingw32/lib/libblkid.a}
        NODE_LIB_SUBDIR=win-x86
        OUT=$SRC/build-win32
        ;;
    *)
        echo "build-win64: unsupported --arch=$ARCH (use x64 or ia32)" >&2
        exit 2
        ;;
esac

HEADER_CACHE=${HEADER_CACHE:-/tmp/electron-build-$ARCH}

CC=${CROSS_PREFIX}gcc
CXX=${CROSS_PREFIX}g++

# 1. Fetch electron headers + arch-specific node.lib (cached)
mkdir -p "$HEADER_CACHE"
if [ ! -d "$HEADER_CACHE/node_headers" ]; then
  curl -fsSL --retry 3 -o "$HEADER_CACHE/node-headers.tar.gz" \
    "${DIST_URL}/v${ELECTRON_VERSION}/node-v${ELECTRON_VERSION}-headers.tar.gz"
  tar -xzf "$HEADER_CACHE/node-headers.tar.gz" -C "$HEADER_CACHE"
fi
NODE_LIB="$HEADER_CACHE/${NODE_LIB_SUBDIR}-node.lib"
if [ ! -f "$NODE_LIB" ]; then
  curl -fsSL --retry 3 -o "$NODE_LIB" \
    "${DIST_URL}/v${ELECTRON_VERSION}/${NODE_LIB_SUBDIR}/node.lib"
fi

# 2. Sanity check inputs (DLL recipe — see header comment)
INPUTS=(
    "$ANYFS_CORE_MINGW"
    "$LKL_MINGW/tools/lkl/lib/liblkl.dll"
    "$QEMU_BLD_MINGW/libanyfs-qemublk.dll"
    "$GLIB_DLL_A"
    "$LIBBLKID_MINGW"
)
if [[ -n "$OVERLAY_SYSROOT" ]]; then
    INPUTS+=("$OVERLAY_SYSROOT/lib/libwinwrap.a")
fi
for f in "${INPUTS[@]}"; do
  [[ -f "$f" ]] || { echo "missing input ($MINGW_TARGET): $f" >&2; exit 1; }
done

mkdir -p "$OUT"

# 3. Compile flags shared by binding.cc + anyfs_ts.c
OVERLAY_INCS=()
if [[ -n "$OVERLAY_SYSROOT" ]]; then
    OVERLAY_INCS=(
        -I "$OVERLAY_SYSROOT/include"
        -I "$OVERLAY_SYSROOT/include/glib-2.0"
        -I "$OVERLAY_SYSROOT/lib/glib-2.0/include"
    )
fi
INCS=(
  -I "$HEADER_CACHE/node_headers/include/node"
  -I "$SRC/node_modules/node-addon-api"
  -I "$SRC/src"
  -I "$REPO_ROOT/include"
  -I "$REPO_ROOT/include/mingw-shims"
  -I "$REPO_ROOT/src/core"
  -I "$LINUX_SRC/tools/lkl/include/mingw32"
  -I "$LKL_MINGW/tools/lkl/include"
  -I "$LKL_MINGW/arch/lkl/include/generated/uapi"
  -I "$LINUX_SRC/tools/lkl/include"
  -I "$LINUX_SRC/arch/lkl/include"
  "${OVERLAY_INCS[@]}"
  -I "$MINGW_SYSROOT/include"
  -I "$MINGW_SYSROOT/include/glib-2.0"
  -I "$MINGW_SYSROOT/lib/glib-2.0/include"
  -isystem "$QEMU_SRC/linux-headers"
)

DEFINES=(
  -DBUILDING_NODE_EXTENSION
  -DNAPI_VERSION=8
  -DNAPI_DISABLE_CPP_EXCEPTIONS
  -DUNICODE -D_UNICODE
  -DWIN32 -D_WINDOWS
  -D_FILE_OFFSET_BITS=64
)

CXXFLAGS=(
  -std=c++17 -O2 -g
  -fpermissive
  -Wno-unused-parameter
  -Wno-missing-field-initializers
)

CFLAGS=(
  -O2 -g
  -Wno-unused-parameter
)

# 4. Compile
echo ">>> Compiling binding.cc ($MINGW_TARGET / $ARCH, Electron v${ELECTRON_VERSION})"
$CXX -c "$SRC/src/binding.cc"            "${INCS[@]}" "${DEFINES[@]}" "${CXXFLAGS[@]}" -o "$OUT/binding.o"
echo ">>> Compiling anyfs_ts.c ($MINGW_TARGET / $ARCH)"
$CC  -c "$SRC/../../native/anyfs_ts.c"   "${INCS[@]}" "${DEFINES[@]}" "${CFLAGS[@]}"  -o "$OUT/anyfs_ts.o"

# 5. Link as .node (PE32/PE32+ DLL). Pattern mirrors anyfs-ksmbd.exe's link line:
#    libanyfs_core.a statically; LKL / QEMU-block / glib all as DLLs.
#    --export-all-symbols keeps napi_register_module_v1 visible by name.
#    Linker is ld.lld so we can use --delayload=node.exe; binding.cc
#    redirects the helper to GetModuleHandle(NULL).
LLD_FAKEBIN=${LLD_FAKEBIN:-$MSYS_PREFIX/lld-bin}
if [[ ! -x "$LLD_FAKEBIN/ld.lld" && -x /opt/msys2-cross/lld-bin/ld.lld ]]; then
    LLD_FAKEBIN=/opt/msys2-cross/lld-bin
fi
[[ -x "$LLD_FAKEBIN/ld.lld" ]] || {
    echo "error: $LLD_FAKEBIN/ld.lld missing — run:" >&2
    echo "  mkdir -p $LLD_FAKEBIN && ln -sf \$(which ld.lld-20 || which ld.lld) $LLD_FAKEBIN/ld.lld" >&2
    exit 1
}

OVERLAY_LIB_DIR=()
WINWRAP_LINK=()
SUBSYS_LINK=()
if [[ "$ARCH" == "ia32" ]]; then
    OVERLAY_LIB_DIR=("-L$OVERLAY_SYSROOT/lib")
    WINWRAP_LINK=("-Wl,--undefined=_winwrap_static_redirects" "-lwinwrap")
    SUBSYS_LINK=("-Wl,--subsystem,windows:5.01" "-Wl,--major-os-version,5" "-Wl,--minor-os-version,1")
fi

echo ">>> Linking anyfs_native.node ($ARCH, ld.lld --delayload=node.exe)"
$CXX -shared -o "$OUT/anyfs_native.node" \
  -B"$LLD_FAKEBIN" -fuse-ld=lld \
  "$OUT/binding.o" "$OUT/anyfs_ts.o" \
  "${OVERLAY_LIB_DIR[@]}" \
  -L"$MINGW_SYSROOT/lib" \
  -Wl,--start-group \
    "$ANYFS_CORE_MINGW" \
    "$(dirname "$ANYFS_CORE_MINGW")/libanyfs_u8.a" \
    "$LIBBLKID_MINGW" \
    "$LKL_MINGW/tools/lkl/lib/liblkl.dll" \
    "$QEMU_BLD_MINGW/libanyfs-qemublk.dll" \
    "$GLIB_DLL_A" \
    "$MINGW_SYSROOT/lib/libintl.dll.a" \
  -Wl,--end-group \
  "$NODE_LIB" \
  -Wl,--delayload=node.exe \
  -pthread \
  "${WINWRAP_LINK[@]}" \
  -lws2_32 -liphlpapi \
  -lkernel32 -ladvapi32 -lole32 -luuid -lshell32 -luser32 \
  -static-libgcc -static-libstdc++ \
  "${SUBSYS_LINK[@]}" \
  -Wl,--export-all-symbols

if [[ "$ARCH" == "ia32" ]]; then
    "$REPO_ROOT/scripts/check_winxp_abi.sh" "$OUT/anyfs_native.node"
else
    "$REPO_ROOT/scripts/check_win7_abi.sh" "$OUT/anyfs_native.node"
fi

echo
echo "Built: $(file "$OUT/anyfs_native.node" | head -1)"
echo "Size : $(stat -c %s "$OUT/anyfs_native.node") bytes"
