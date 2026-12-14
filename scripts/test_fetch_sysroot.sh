#!/usr/bin/env bash
# Offline unit tests for scripts/fetch_sysroot.sh and scripts/fetch_wasm_sysroot.sh.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FETCHER="$REPO_ROOT/scripts/fetch_sysroot.sh"
WASM_WRAPPER="$REPO_ROOT/scripts/fetch_wasm_sysroot.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

make_mock_tarball() {
    local manifest="$1" asset="$2" omit="${3:-}"
    local stage="$TMP/stage-$RANDOM"
    rm -rf "$stage"
    mkdir -p "$stage/lib/pkgconfig" "$stage/bin"
    while IFS= read -r entry; do
        case "$entry" in ''|'#'*) continue ;; esac
        [[ "$entry" == "$omit" ]] && continue
        local rel="$entry"
        [[ "$rel" == */* ]] || rel="lib/$rel"
        mkdir -p "$stage/$(dirname "$rel")"
        printf 'mock:%s\n' "$entry" > "$stage/$rel"
    done < "$manifest"

    cat > "$stage/lib/pkgconfig/mock.pc" <<'EOF'
prefix=/runner/work/fake/out-sysroot
exec_prefix=${prefix}
libdir=/runner/work/fake/out-sysroot/lib
includedir=/runner/work/fake/out-sysroot/include

Name: mock
Version: 1.0
Libs: -L${libdir} -lmock
Libs.private: -F/runner/work/fake/scripts/macho/sdk-stubs/Frameworks -L/runner/work/fake/out-sysroot/lib
Cflags: -I${includedir}
EOF
    cat > "$stage/bin/mock-config" <<'EOF'
#!/bin/sh
prefix=/runner/work/fake/out-sysroot
echo "$prefix/lib"
EOF
    chmod +x "$stage/bin/mock-config"

    tar -C "$stage" -cJf "$TMP/assets/$asset" .
}

mkdir -p "$TMP/assets"
make_mock_tarball "$REPO_ROOT/scripts/lib/wasm_sysroot.manifest" "wasm-sysroot-linux.tar.xz"
make_mock_tarball "$REPO_ROOT/scripts/lib/linux_sysroot.manifest" "linux-sysroot-x86_64.tar.xz"
make_mock_tarball "$REPO_ROOT/scripts/lib/macos_sysroot.manifest" "macos-sysroot-arm64.tar.xz"
make_mock_tarball "$REPO_ROOT/scripts/lib/macos_sysroot.manifest" "macos-sysroot-x86_64.tar.xz"
make_mock_tarball "$REPO_ROOT/scripts/lib/mingw32_sysroot.manifest" "mingw32-sysroot-i686.tar.xz"

echo "=== Test 1: fetch mingw32 (slash-qualified manifest entries + relocation) ==="
DEST_M32="$TMP/out-mingw32"
"$FETCHER" mingw32 --from-dir="$TMP/assets" --dest="$DEST_M32"
grep -qx "mingw32-sysroot-r1" "$DEST_M32/.release-tag"
grep -q "^prefix=$DEST_M32$" "$DEST_M32/lib/pkgconfig/mock.pc"
grep -q "^libdir=$DEST_M32/lib$" "$DEST_M32/lib/pkgconfig/mock.pc"
grep -q -- "-F$REPO_ROOT/scripts/macho/sdk-stubs/Frameworks" "$DEST_M32/lib/pkgconfig/mock.pc"
! grep -q "/runner/work/fake" "$DEST_M32/lib/pkgconfig/mock.pc"
grep -q "prefix=$DEST_M32" "$DEST_M32/bin/mock-config"
test -f "$DEST_M32/bin/libwinpthread-1.dll"
test -f "$DEST_M32/lib/libwinwrap.a"

echo "=== Test 2: matching tag skips re-extraction ==="
touch "$DEST_M32/.sentinel"
out="$("$FETCHER" mingw32 --from-dir="$TMP/assets" --dest="$DEST_M32")"
echo "$out" | grep -q "already present"
test -f "$DEST_M32/.sentinel"

echo "=== Test 3: bumping tag replaces previous install ==="
MINGW32_SYSROOT_TAG=mingw32-sysroot-r99 \
    "$FETCHER" mingw32 --from-dir="$TMP/assets" --dest="$DEST_M32"
grep -qx "mingw32-sysroot-r99" "$DEST_M32/.release-tag"
test ! -f "$DEST_M32/.sentinel"

echo "=== Test 4: fetch linux (legacy lib/-relative manifest) ==="
DEST_LIN="$TMP/out-linux"
"$FETCHER" linux --from-dir="$TMP/assets" --dest="$DEST_LIN"
grep -qx "linux-sysroot-r1" "$DEST_LIN/.release-tag"
grep -q "^prefix=$DEST_LIN$" "$DEST_LIN/lib/pkgconfig/mock.pc"
test -f "$DEST_LIN/lib/libcurl.a"

echo "=== Test 5: fetch macos (both arches by default, or single --arch) ==="
DEST_MAC="$TMP/out-macos"
"$FETCHER" macos --from-dir="$TMP/assets" --dest="$DEST_MAC"
grep -qx "macos-sysroot-r1" "$DEST_MAC/arm64/.release-tag"
grep -qx "macos-sysroot-r1" "$DEST_MAC/x86_64/.release-tag"
grep -q "^prefix=$DEST_MAC/arm64$" "$DEST_MAC/arm64/lib/pkgconfig/mock.pc"
grep -q "^prefix=$DEST_MAC/x86_64$" "$DEST_MAC/x86_64/lib/pkgconfig/mock.pc"

DEST_MAC_ARM="$TMP/out-macos-arm"
"$FETCHER" macos --arch=arm64 --from-dir="$TMP/assets" --dest="$DEST_MAC_ARM"
test -f "$DEST_MAC_ARM/arm64/lib/libcurl.a"
test ! -d "$DEST_MAC_ARM/x86_64"

echo "=== Test 6: fetch_wasm_sysroot.sh thin wrapper ==="
DEST_WASM="$TMP/out-wasm"
"$WASM_WRAPPER" --from-dir="$TMP/assets" --dest="$DEST_WASM"
grep -qx "wasm-sysroot-r4" "$DEST_WASM/.release-tag"
test -f "$DEST_WASM/lib/libblkid.a"

echo "=== Test 7: missing manifest entry fails ==="
mkdir -p "$TMP/broken"
make_mock_tarball "$REPO_ROOT/scripts/lib/mingw32_sysroot.manifest" "broken.tar.xz" "lib/libwinwrap.a"
mv "$TMP/assets/broken.tar.xz" "$TMP/broken/mingw32-sysroot-i686.tar.xz"
if "$FETCHER" mingw32 --from-dir="$TMP/broken" --dest="$TMP/out-broken" 2>/dev/null; then
    echo "FAIL: expected broken tarball to fail manifest check" >&2
    exit 1
fi

echo "PASS: all fetch_sysroot tests passed"
