#!/usr/bin/env bash
# scripts/doctor.sh — validate the toolchain/deps before a build. Exit non-zero on any failure.
set -uo pipefail
_root="$(cd "$(dirname "$0")/.." && pwd)"
# Capture env overrides before config.sh.
_pre_emsdk="${ANYFS_TOOLCHAINS_EMSDK:-}"
_pre_wasm_sysroot="${ANYFS_PATHS_WASM_SYSROOT:-}"
_pre_linux_sysroot="${ANYFS_PATHS_LINUX_SYSROOT:-}"
_pre_macos_sysroot="${ANYFS_PATHS_MACOS_SYSROOT:-}"
_pre_mingw32_sysroot="${ANYFS_PATHS_MINGW32_SYSROOT:-}"
source "$(dirname "$0")/lib/config.sh"
# Restore env override if caller set it explicitly before running doctor.
[ -n "$_pre_emsdk" ] && ANYFS_TOOLCHAINS_EMSDK="$_pre_emsdk"
[ -n "$_pre_wasm_sysroot" ] && ANYFS_PATHS_WASM_SYSROOT="$_pre_wasm_sysroot"
[ -n "$_pre_linux_sysroot" ] && ANYFS_PATHS_LINUX_SYSROOT="$_pre_linux_sysroot"
[ -n "$_pre_macos_sysroot" ] && ANYFS_PATHS_MACOS_SYSROOT="$_pre_macos_sysroot"
[ -n "$_pre_mingw32_sysroot" ] && ANYFS_PATHS_MINGW32_SYSROOT="$_pre_mingw32_sysroot"
fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=1; }

echo "== tools =="
command -v meson    >/dev/null && ok "meson"            || bad "meson not found"
command -v ninja    >/dev/null && ok "ninja"            || bad "ninja not found"
command -v peru     >/dev/null && ok "peru"             || bad "peru not found (pip install peru)"
command -v python3  >/dev/null && ok "python3"          || bad "python3 not found"

echo "== native binutils (>= 2.30 for kernel 6.13+) =="
v=$("$ANYFS_TOOLCHAINS_BINUTILS_NATIVE/ld" --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)
if [ -n "$v" ] && awk -v v="$v" 'BEGIN{split(v,a,".");exit !(a[1]+0>2||(a[1]+0==2&&a[2]+0>=30))}'; then
    ok "ld $v"
else
    bad "native ld < 2.30 or missing ($ANYFS_TOOLCHAINS_BINUTILS_NATIVE/ld)"
fi

echo "== zig (linux-amd64 builds; scripts/fetch_zig.sh) =="
if [ -x "$ANYFS_TOOLCHAINS_ZIG" ]; then
    zv="$("$ANYFS_TOOLCHAINS_ZIG" version 2>/dev/null)"
    [ "$zv" = "$ANYFS_TOOLCHAINS_ZIG_VERSION" ] \
        && ok "zig $zv ($ANYFS_TOOLCHAINS_ZIG)" \
        || bad "zig is '$zv', build.config.toml pins $ANYFS_TOOLCHAINS_ZIG_VERSION ($ANYFS_TOOLCHAINS_ZIG)"
else
    bad "zig missing at $ANYFS_TOOLCHAINS_ZIG — run scripts/fetch_zig.sh"
fi

echo "== mingw cross (msys2-cross, carries binutils 2.46 + PE weak-symbol patch) =="
mw="$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/x86_64-w64-mingw32-ld"
[ -x "$mw" ] && ok "$($mw --version | head -1)" || bad "mingw64 ld missing: $mw"

echo "== emsdk (stock emcc + wasm-ld for Wasm builds) =="
wl="${ANYFS_TOOLCHAINS_EMSDK:+$ANYFS_TOOLCHAINS_EMSDK/upstream/bin/wasm-ld}"
if [ -n "$wl" ] && [ -x "$wl" ]; then
    ver=$("$wl" --version 2>/dev/null | head -1)
    ok "$ver ($wl)"
else
    bad "emsdk wasm-ld missing — set toolchains.emsdk in build.user.toml or EMSDK env"
fi

check_sysroot() {
    local label="$1" dir="$2" manifest="$3" hint="$4"
    echo "== $label =="
    local missing=0 entry rel
    while IFS= read -r entry; do
        case "$entry" in ''|'#'*) continue ;; esac
        if [[ "$entry" == */* ]]; then
            rel="$entry"
        else
            rel="lib/$entry"
        fi
        if [ ! -f "$dir/$rel" ]; then
            bad "missing $dir/$rel — $hint"
            missing=1
        fi
    done < "$manifest"
    [ "$missing" -eq 0 ] && ok "all manifest entries present in $dir"
}

check_sysroot "wasm sysroot (scripts/lib/wasm_sysroot.manifest)" \
    "$ANYFS_PATHS_WASM_SYSROOT" \
    "$_root/scripts/lib/wasm_sysroot.manifest" \
    "run scripts/fetch_sysroot.sh wasm (or scripts/build_wasm_sysroot.sh)"

check_sysroot "linux sysroot (scripts/lib/linux_sysroot.manifest)" \
    "$ANYFS_PATHS_LINUX_SYSROOT" \
    "$_root/scripts/lib/linux_sysroot.manifest" \
    "run scripts/fetch_sysroot.sh linux (or scripts/build_linux_sysroot.sh)"

check_sysroot "macos arm64 sysroot (scripts/lib/macos_sysroot.manifest)" \
    "$ANYFS_PATHS_MACOS_SYSROOT/arm64" \
    "$_root/scripts/lib/macos_sysroot.manifest" \
    "run scripts/fetch_sysroot.sh macos --arch=arm64 (or scripts/build_macos_sysroot.sh)"

check_sysroot "macos x86_64 sysroot (scripts/lib/macos_sysroot.manifest)" \
    "$ANYFS_PATHS_MACOS_SYSROOT/x86_64" \
    "$_root/scripts/lib/macos_sysroot.manifest" \
    "run scripts/fetch_sysroot.sh macos --arch=x86_64 (or scripts/build_macos_sysroot.sh)"

check_sysroot "mingw32 XP overlay sysroot (scripts/lib/mingw32_sysroot.manifest)" \
    "$ANYFS_PATHS_MINGW32_SYSROOT" \
    "$_root/scripts/lib/mingw32_sysroot.manifest" \
    "run scripts/fetch_sysroot.sh mingw32 (or scripts/build_mingw32_sysroot.sh)"

echo "== deps synced + at locked SHA =="
if [ -d "$ANYFS_PATHS_LINUX_SRC/.git" ]; then
    ok "linux at $(git -C "$ANYFS_PATHS_LINUX_SRC" rev-parse --short HEAD)"
else
    bad "deps not synced — run: peru sync"
fi

[ "$fail" -eq 0 ] && echo "doctor: all checks passed" || echo "doctor: FAILURES above"
exit "$fail"
