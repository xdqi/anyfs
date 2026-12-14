#!/usr/bin/env bash
# Cross-build drivelist.node for Windows (x64 or ia32) from the pinned
# drivelist-anyfs checkout using the msys2-cross mingw-w64 toolchain and
# electron-legacy headers/node.lib. No MSVC or Windows host required.
#
# Usage:
#   build-drivelist-win.sh [--arch=x64|ia32]
#
# Output (inside DRIVELIST_DIR, default <repo>/../drivelist-anyfs):
#   x64:  build-win64/drivelist.node  (PE32+ x86_64)
#   ia32: build-win32/drivelist.node  (PE32  i386)
set -euo pipefail

ARCH="${ARCH:-x64}"
for arg in "$@"; do
    case "$arg" in
        --arch=*) ARCH="${arg#--arch=}" ;;
        -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) echo "build-drivelist-win: unknown argument: $arg" >&2; exit 2 ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
if [[ -f "$REPO_ROOT/scripts/lib/config.sh" ]]; then
    # shellcheck source=../../../../scripts/lib/config.sh
    source "$REPO_ROOT/scripts/lib/config.sh"
fi
DRIVELIST_DIR="${DRIVELIST_DIR:-$(dirname "$REPO_ROOT")/drivelist-anyfs}"
[[ -d "$DRIVELIST_DIR/src" ]] || { echo "build-drivelist-win: missing $DRIVELIST_DIR/src (run fetch-drivelist.sh)" >&2; exit 1; }

ELECTRON_VERSION="${ELECTRON_VERSION:-$(node "$SCRIPT_DIR/electron-version.mjs" --platform=win32)}"
DIST_URL="${DIST_URL:-$(node "$SCRIPT_DIR/electron-version.mjs" --platform=win32 --dist-url)}"
MSYS_PREFIX="${MSYS_PREFIX:-${ANYFS_TOOLCHAINS_MSYS2_CROSS:-/opt/msys2-cross}}"

WINWRAP_LINK=()
SUBSYS_LINK=()
case "$ARCH" in
    x64)
        CROSS_PREFIX="${CROSS_PREFIX:-$MSYS_PREFIX/bin/x86_64-w64-mingw32-}"
        NODE_LIB_SUBDIR="win-x64"
        OUT="$DRIVELIST_DIR/build-win64"
        ;;
    ia32)
        CROSS_PREFIX="${CROSS_PREFIX:-$MSYS_PREFIX/bin/i686-w64-mingw32-}"
        NODE_LIB_SUBDIR="win-x86"
        OUT="$DRIVELIST_DIR/build-win32"
        OVERLAY_SYSROOT="${MINGW32_SYSROOT:-${ANYFS_PATHS_MINGW32_SYSROOT:-$REPO_ROOT/.toolchain/mingw32-sysroot}}"
        [[ -f "$OVERLAY_SYSROOT/lib/libwinwrap.a" ]] || {
            echo "build-drivelist-win: missing $OVERLAY_SYSROOT/lib/libwinwrap.a (run scripts/build_mingw32_sysroot.sh or scripts/fetch_sysroot.sh mingw32)" >&2
            exit 1
        }
        WINWRAP_LINK=("-L$OVERLAY_SYSROOT/lib" "-Wl,--undefined=_winwrap_static_redirects" "-lwinwrap")
        SUBSYS_LINK=("-Wl,--subsystem,windows:5.01" "-Wl,--major-os-version,5" "-Wl,--minor-os-version,1")
        ;;
    *)
        echo "build-drivelist-win: unsupported --arch=$ARCH (use x64 or ia32)" >&2
        exit 2
        ;;
esac

HEADER_CACHE="${HEADER_CACHE:-/tmp/electron-build-drivelist-$ARCH}"
LLD_FAKEBIN="${LLD_FAKEBIN:-$MSYS_PREFIX/lld-bin}"
if [[ ! -x "$LLD_FAKEBIN/ld.lld" && -x /opt/msys2-cross/lld-bin/ld.lld ]]; then
    LLD_FAKEBIN=/opt/msys2-cross/lld-bin
fi
[[ -x "$LLD_FAKEBIN/ld.lld" ]] || {
    echo "build-drivelist-win: $LLD_FAKEBIN/ld.lld missing" >&2
    exit 1
}

CXX="${CROSS_PREFIX}g++"

mkdir -p "$HEADER_CACHE"
if [[ ! -d "$HEADER_CACHE/node_headers" ]]; then
    curl -fsSL --retry 3 -o "$HEADER_CACHE/node-headers.tar.gz" \
        "${DIST_URL}/v${ELECTRON_VERSION}/node-v${ELECTRON_VERSION}-headers.tar.gz"
    tar -xzf "$HEADER_CACHE/node-headers.tar.gz" -C "$HEADER_CACHE"
fi
NODE_LIB="$HEADER_CACHE/${NODE_LIB_SUBDIR}-node.lib"
if [[ ! -f "$NODE_LIB" ]]; then
    curl -fsSL --retry 3 -o "$NODE_LIB" \
        "${DIST_URL}/v${ELECTRON_VERSION}/${NODE_LIB_SUBDIR}/node.lib"
fi

# Prefer node-addon-api inside drivelist-anyfs, falling back to @anyfs/native's.
NAPI_INC="$DRIVELIST_DIR/node_modules/node-addon-api"
[[ -d "$NAPI_INC" ]] || NAPI_INC="$REPO_ROOT/ts/packages/anyfs-native/node_modules/node-addon-api"

INCS=(
    -I "$HEADER_CACHE/node_headers/include/node"
    -I "$NAPI_INC"
    -I "$DRIVELIST_DIR/src"
)
CXXFLAGS=(
    -std=c++17 -O2 -fexceptions -fpermissive
    -DBUILDING_NODE_EXTENSION -DNAPI_VERSION=8
    -DUNICODE -D_UNICODE
    -DWIN32 -D_WINDOWS -D_HAS_EXCEPTIONS=1
    -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers
    -Wno-unused-variable -Wno-unused-but-set-variable
)

mkdir -p "$OUT"
echo ">>> Building drivelist.node ($ARCH, Electron v${ELECTRON_VERSION})"
"$CXX" -c "$DRIVELIST_DIR/src/drivelist.cpp"         "${INCS[@]}" "${CXXFLAGS[@]}" -o "$OUT/drivelist.o"
"$CXX" -c "$DRIVELIST_DIR/src/device-descriptor.cpp" "${INCS[@]}" "${CXXFLAGS[@]}" -o "$OUT/device-descriptor.o"
"$CXX" -c "$DRIVELIST_DIR/src/windows/list.cpp"      "${INCS[@]}" "${CXXFLAGS[@]}" -o "$OUT/list.o"
"$CXX" -c "$DRIVELIST_DIR/src/windows/delayhook.cpp" "${INCS[@]}" "${CXXFLAGS[@]}" -o "$OUT/delayhook.o"

"$CXX" -shared -o "$OUT/drivelist.node" \
    -B"$LLD_FAKEBIN" -fuse-ld=lld \
    "$OUT/drivelist.o" "$OUT/device-descriptor.o" "$OUT/list.o" "$OUT/delayhook.o" \
    "$NODE_LIB" \
    -Wl,--delayload=node.exe \
    "${WINWRAP_LINK[@]}" \
    -lkernel32 -lshell32 -lsetupapi -ladvapi32 -lole32 -luuid \
    -static-libgcc -static-libstdc++ \
    "${SUBSYS_LINK[@]}" \
    -Wl,--export-all-symbols

if [[ "$ARCH" == "ia32" ]]; then
    "$REPO_ROOT/scripts/check_winxp_abi.sh" "$OUT/drivelist.node"
else
    "$REPO_ROOT/scripts/check_win7_abi.sh" "$OUT/drivelist.node"
fi

file "$OUT/drivelist.node"
echo "OK -> $OUT/drivelist.node"
