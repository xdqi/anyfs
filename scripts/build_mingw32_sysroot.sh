#!/usr/bin/env bash
# Build the Windows XP SP3 (NT 5.1) overlay sysroot for mingw32 (i686) from
# pinned upstream sources in scripts/lib/sysroot_sources.sh.
#
# Output layout ($ANYFS_PATHS_MINGW32_SYSROOT, default .toolchain/mingw32-sysroot):
#   bin/libwinpthread-1.dll       (mingw-w64 v14.0.0 winpthreads, _WIN32_WINNT=0x0501)
#   bin/libglib-2.0-0.dll         (GLib 2.90.2 XP-patched + libwinwrap.a)
#   bin/libgmodule-2.0-0.dll      (GLib 2.90.2 XP-patched + libwinwrap.a)
#   bin/libgthread-2.0-0.dll      (GLib 2.90.2 XP-patched + libwinwrap.a)
#   lib/libwinwrap.a              (Alex313031/winwrap v0.5.5 static redirects)
#   lib/libwinpthread.{a,dll.a} + libpthread.{a,dll.a}
#   lib/libzstd.a                 (zstd 1.6.0 static single-threaded)
#   lib/libssl.a, libcrypto.a     (OpenSSL 4.1.1 static, _WIN32_WINNT=0x0501)
#   lib/libcurl.a                 (curl 8.24.0 static minimal, OpenSSL + zlib)
#   lib/libglib-2.0.dll.a, libgmodule-2.0.dll.a, libgthread-2.0.dll.a
#   lib/pkgconfig/*.pc + include/
#
# Base XP-clean libraries (zlib, bzip2, pcre2, gettext-runtime, libiconv,
# libgcc_s_dw2) stay untouched in $ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32 and are
# combined at build time via scripts/lib/mingw32-pkg-config.sh.
#
# Usage:
#   ./scripts/build_mingw32_sysroot.sh [--only=<lib>] [--sysroot=DIR] [--work=DIR] [-j N]
#   ENV overrides: SYSROOT, WORK, SRC_DIR, ANYFS_TOOLCHAINS_MSYS2_CROSS, JOBS
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck source=lib/sysroot_sources.sh
source "$SCRIPT_DIR/lib/sysroot_sources.sh"

SYSROOT="${SYSROOT:-$ANYFS_PATHS_MINGW32_SYSROOT}"
MSYS_PREFIX="${MSYS_PREFIX:-$ANYFS_TOOLCHAINS_MSYS2_CROSS}"
WORK="${WORK:-${XDG_CACHE_HOME:-$HOME/.cache}/anyfs-mingw32-sysroot-work}"
SRC_DIR="${SRC_DIR:-$WORK}"
JOBS="${JOBS:-$(nproc)}"
ONLY=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --only=*)    ONLY="${1#*=}" ;;
        --sysroot=*) SYSROOT="${1#*=}" ;;
        --work=*)    WORK="${1#*=}" ;;
        --src-dir=*) SRC_DIR="${1#*=}" ;;
        -j)          JOBS="$2"; shift ;;
        -j*)         JOBS="${1#-j}" ;;
        -h|--help)   awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *)           echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

MSYS_PREFIX="$(cd "$MSYS_PREFIX" && pwd)"
MSYS_SYS="$MSYS_PREFIX/mingw32"
mkdir -p "$SYSROOT"/{bin,include,lib/pkgconfig} "$WORK" "$SRC_DIR"
SYSROOT="$(cd "$SYSROOT" && pwd)"
WORK="$(cd "$WORK" && pwd)"
SRC_DIR="$(cd "$SRC_DIR" && pwd)"

export PATH="$MSYS_PREFIX/bin:$PATH"
export ANYFS_PATHS_MINGW32_SYSROOT="$SYSROOT"
export ANYFS_TOOLCHAINS_MSYS2_CROSS="$MSYS_PREFIX"

HOST_TRIPLET="i686-w64-mingw32"
CC="$MSYS_PREFIX/bin/${HOST_TRIPLET}-gcc"
CXX="$MSYS_PREFIX/bin/${HOST_TRIPLET}-g++"
AR="$MSYS_PREFIX/bin/${HOST_TRIPLET}-ar"
NM="$MSYS_PREFIX/bin/${HOST_TRIPLET}-nm"
RANLIB="$MSYS_PREFIX/bin/${HOST_TRIPLET}-ranlib"
STRIP="$MSYS_PREFIX/bin/${HOST_TRIPLET}-strip"
WINDRES="$MSYS_PREFIX/bin/${HOST_TRIPLET}-windres"
PKG_CONFIG_WRAPPER="$SCRIPT_DIR/lib/mingw32-pkg-config.sh"

for tool in "$CC" "$CXX" "$AR" "$NM" "$RANLIB" "$WINDRES" meson ninja perl; do
    command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }
done

PATCH_DIR="$ROOT/patches/sysroot"
apply_patch() {
    local dir="$1" name="$2"
    echo ">>> patch $name"
    patch -d "$dir" -p1 --forward < "$PATCH_DIR/$name"
}

XP_CPPFLAGS="-D_WIN32_WINNT=0x0501 -DWINVER=0x0501 -I$SYSROOT/include -I$MSYS_SYS/include"
XP_CFLAGS="-O2"

# 1. Alex313031/winwrap (static libwinwrap.a)
build_winwrap() {
    echo "=== winwrap $WINWRAP_V ($WINWRAP_COMMIT) ==="
    fetch "$WINWRAP_URL" "$WINWRAP_SHA" "$SRC_DIR/winwrap-$WINWRAP_V.tar.gz"
    unpack "$SRC_DIR/winwrap-$WINWRAP_V.tar.gz" "winwrap-$WINWRAP_COMMIT"
    cd "$WORK/winwrap-$WINWRAP_COMMIT"
    make -j"$JOBS" CROSS="${HOST_TRIPLET}-" static
    install -m644 out/x86/static/libwinwrap.a "$SYSROOT/lib/libwinwrap.a"
}

# 2. mingw-w64 winpthreads targeting NT 5.1 (XP SP3)
build_winpthreads() {
    echo "=== mingw-w64 winpthreads $MINGW_W64_V (WinXP 0x0501) ==="
    fetch "$MINGW_W64_URL" "$MINGW_W64_SHA" "$SRC_DIR/mingw-w64-v$MINGW_W64_V.tar.bz2"
    unpack "$SRC_DIR/mingw-w64-v$MINGW_W64_V.tar.bz2" "mingw-w64-v$MINGW_W64_V"
    local bdir="$WORK/build-winpthreads"
    rm -rf "$bdir"
    mkdir -p "$bdir"
    cd "$bdir"
    "$WORK/mingw-w64-v$MINGW_W64_V/mingw-w64-libraries/winpthreads/configure" \
        --host="$HOST_TRIPLET" \
        --prefix="$SYSROOT" \
        --libdir="$SYSROOT/lib" \
        --enable-shared \
        --enable-static \
        CC="$CC" \
        AR="$AR" \
        RANLIB="$RANLIB" \
        RC="$WINDRES" \
        CPPFLAGS="-D_WIN32_WINNT=0x0501 -DWINVER=0x0501" \
        CFLAGS="$XP_CFLAGS" \
        LDFLAGS="-Wl,--subsystem,windows:5.01 -Wl,--major-os-version,5 -Wl,--minor-os-version,1"
    make -j"$JOBS"
    make install
    # Ensure libpthread.{a,dll.a} aliases exist (Makefile.am installs them, but
    # verify explicitly so manifest parity cannot drift).
    [[ -f "$SYSROOT/lib/libpthread.a" ]] || cp -f "$SYSROOT/lib/libwinpthread.a" "$SYSROOT/lib/libpthread.a"
    [[ -f "$SYSROOT/lib/libpthread.dll.a" ]] || cp -f "$SYSROOT/lib/libwinpthread.dll.a" "$SYSROOT/lib/libpthread.dll.a"
}

# 3. zstd (static single-threaded — avoids Vista SRWLock/ConditionVariable)
build_zstd() {
    echo "=== zstd $ZSTD_V (static, single-threaded) ==="
    fetch "$ZSTD_URL" "$ZSTD_SHA" "$SRC_DIR/zstd-$ZSTD_V.tar.gz"
    unpack "$SRC_DIR/zstd-$ZSTD_V.tar.gz" "zstd-$ZSTD_V"
    cd "$WORK/zstd-$ZSTD_V"
    make -C lib -j"$JOBS" \
        CC="$CC" AR="$AR" RANLIB="$RANLIB" \
        CPPFLAGS="$XP_CPPFLAGS" \
        CFLAGS="$XP_CFLAGS" \
        libzstd.a libzstd.pc
    make -C lib \
        PREFIX="$SYSROOT" LIBDIR="$SYSROOT/lib" INCLUDEDIR="$SYSROOT/include" \
        PKGCONFIGDIR="$SYSROOT/lib/pkgconfig" \
        install-static install-includes install-pc
}

# 4. OpenSSL 4.1.1 (static, _WIN32_WINNT=0x0501 -> CryptoAPI PRNG, no bcrypt)
build_openssl() {
    echo "=== OpenSSL $OPENSSL_V (static, WinXP 0x0501) ==="
    fetch "$OPENSSL_URL" "$OPENSSL_SHA" "$SRC_DIR/openssl-$OPENSSL_V.tar.gz"
    unpack "$SRC_DIR/openssl-$OPENSSL_V.tar.gz" "openssl-$OPENSSL_V"
    cd "$WORK/openssl-$OPENSSL_V"
    # mingw target uses cross-compile-prefix + winthreads (no pthread dep).
    # _WIN32_WINNT=0x0501 switches providers/implementations/rands/seeding/
    # rand_win.c from BCryptGenRandom to XP-native CryptoAPI CryptGenRandom.
    perl ./Configure mingw \
        --cross-compile-prefix="${HOST_TRIPLET}-" \
        --prefix="$SYSROOT" \
        --libdir=lib \
        --openssldir="$SYSROOT/ssl" \
        no-shared no-module no-tests no-docs no-apps \
        -D_WIN32_WINNT=0x0501 -DWINVER=0x0501
    make -j"$JOBS" build_libs
    make install_dev
    # 10-main.conf's mingw-common hardcodes -lbcrypt in ex_libs even when
    # _WIN32_WINNT < 0x0600 compiles out BCryptGenRandom; drop it from .pc so
    # downstream curl/QEMU never link bcrypt.dll. Also flatten Libs.private
    # into Libs in libcrypto.pc since this OpenSSL build is static-only.
    for pc in "$SYSROOT"/lib/pkgconfig/{libcrypto,libssl,openssl}.pc; do
        [[ -f "$pc" ]] || continue
        sed -i 's/ -lbcrypt\b//g; s/-lbcrypt //g' "$pc"
    done
    if [[ -f "$SYSROOT/lib/pkgconfig/libcrypto.pc" ]]; then
        sed -i 's|^Libs: -L${libdir} -lcrypto$|Libs: -L${libdir} -lcrypto -lws2_32 -lgdi32 -lcrypt32 -ladvapi32|' \
            "$SYSROOT/lib/pkgconfig/libcrypto.pc"
    fi
    # Verify no object in libcrypto.a references BCrypt* symbols (anchor on
    # `U ` lines so archive member names like `libcrypto-lib-*.obj:` do not
    # match the substring `bcrypt` inside `libcrypto`).
    if "$NM" -u "$SYSROOT/lib/libcrypto.a" | grep -iE '^[[:space:]]+U[[:space:]].*bcrypt'; then
        echo "FAIL: libcrypto.a unexpectedly references BCrypt symbols" >&2
        exit 1
    fi
}

# 5. curl 8.24.0 (static minimal: HTTP/HTTPS/FTP/FTPS + OpenSSL + zlib)
build_curl() {
    echo "=== curl $CURL_V (static minimal, WinXP) ==="
    fetch "$CURL_URL" "$CURL_SHA" "$SRC_DIR/curl-$CURL_V.tar.xz"
    unpack "$SRC_DIR/curl-$CURL_V.tar.xz" "curl-$CURL_V"
    cd "$WORK/curl-$CURL_V"
    apply_patch . curl-8.24.0-winxp-compat.patch

    # curl 8.24.0 requires _WIN32_WINNT >= 0x0600 at header level; our patch
    # removes bcrypt.dll and forced HAVE_IF_NAMETOINDEX, and any remaining
    # Vista kernel32 symbols are statically redirected by libwinwrap.a.
    PKG_CONFIG="$PKG_CONFIG_WRAPPER" \
    CC="$CC" AR="$AR" RANLIB="$RANLIB" WINDRES="$WINDRES" \
    CPPFLAGS="-D_WIN32_WINNT=0x0600 -DWINVER=0x0600 -I$SYSROOT/include -I$MSYS_SYS/include" \
    CFLAGS="$XP_CFLAGS" \
    LDFLAGS="-L$SYSROOT/lib -L$MSYS_SYS/lib" \
    ac_cv_func_if_nametoindex=no \
    ./configure \
        --host="$HOST_TRIPLET" \
        --prefix="$SYSROOT" \
        --libdir="$SYSROOT/lib" \
        --disable-shared --enable-static \
        --disable-dependency-tracking \
        --with-openssl="$SYSROOT" \
        --with-zlib="$MSYS_SYS" \
        --without-ca-bundle --without-ca-path --with-ca-fallback --without-ca-embed \
        --disable-openssl-auto-load-config \
        --disable-ldap --disable-ldaps --disable-rtsp --disable-dict \
        --disable-telnet --disable-tftp --disable-pop3 --disable-imap \
        --disable-smtp --disable-gopher --disable-mqtt --disable-smb \
        --disable-manual --disable-docs --disable-curl \
        --without-libpsl --without-libidn2 --without-brotli --without-zstd \
        --without-nghttp2 --without-nghttp3 --without-ngtcp2 --without-quiche \
        --without-libssh --without-libssh2 --without-libgsasl --without-libuv \
        --without-winidn \
        --without-zsh-functions-dir --without-fish-functions-dir
    make -j"$JOBS" -C lib
    make -C lib install
    make -C include install
    install -m644 libcurl.pc "$SYSROOT/lib/pkgconfig/libcurl.pc"
    install -m755 curl-config "$SYSROOT/bin/curl-config"

    # Flatten libcurl.pc for static consumers (QEMU probes libcurl without
    # --static on Windows because mingw32 builds link against shared DLLs by
    # default). Ensure -DCURL_STATICLIB is in Cflags and OpenSSL/zlib/Win32
    # static deps are in Libs directly, with no -lbcrypt.
    python3 - "$SYSROOT/lib/pkgconfig/libcurl.pc" <<'PY'
import re, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()
text = re.sub(r"\s*-lbcrypt\b", "", text)
# Ensure -DCURL_STATICLIB is present in Cflags
m = re.search(r"^Cflags:(.*)$", text, re.MULTILINE)
if m and "-DCURL_STATICLIB" not in m.group(1):
    text = re.sub(r"^Cflags:(.*)$", r"Cflags:\1 -DCURL_STATICLIB", text, count=1, flags=re.MULTILINE)
# Move Libs.private into Libs so non-static pkg-config queries get full static deps
priv = re.search(r"^Libs\.private:\s*(.*)$", text, re.MULTILINE)
if priv:
    priv_libs = priv.group(1).strip()
    if priv_libs:
        text = re.sub(r"^Libs:(.*)$", lambda mm: f"Libs:{mm.group(1)} {priv_libs}", text, count=1, flags=re.MULTILINE)
# Guarantee advapi32, crypt32, gdi32, ws2_32, z, ssl, crypto appear cleanly
m_libs = re.search(r"^Libs:(.*)$", text, re.MULTILINE)
if m_libs:
    line = m_libs.group(1)
    for extra in ("-lssl", "-lcrypto", "-lz", "-lws2_32", "-lcrypt32", "-lgdi32", "-ladvapi32"):
        if extra not in line:
            line += " " + extra
    text = re.sub(r"^Libs:.*$", f"Libs:{line}", text, count=1, flags=re.MULTILINE)
with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY
}

# 6. GLib 2.90.2 (shared libglib-2.0-0.dll + libgmodule-2.0-0.dll + libgthread-2.0-0.dll, XP-patched)
build_glib() {
    echo "=== GLib $GLIB_V (WinXP patched, glib + gthread + gmodule) ==="
    fetch "$GLIB_URL" "$GLIB_SHA" "$SRC_DIR/glib-$GLIB_V.tar.xz"
    unpack "$SRC_DIR/glib-$GLIB_V.tar.xz" "glib-$GLIB_V"
    cd "$WORK/glib-$GLIB_V"
    apply_patch . glib-2.90.2-winxp-compat.patch

    local cross="$WORK/cross-glib-mingw32.ini"
    cat > "$cross" <<EOF
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
strip = '$STRIP'
windres = '$WINDRES'
pkg-config = '$PKG_CONFIG_WRAPPER'

[built-in options]
c_args = ['-I$SYSROOT/include', '-I$MSYS_SYS/include', '-D_WIN32_WINNT=0x0501', '-DWINVER=0x0501']
cpp_args = ['-I$SYSROOT/include', '-I$MSYS_SYS/include', '-D_WIN32_WINNT=0x0501', '-DWINVER=0x0501']
c_link_args = ['-L$SYSROOT/lib', '-L$MSYS_SYS/lib', '-Wl,--undefined=_winwrap_static_redirects', '-lwinwrap', '-ladvapi32', '-static-libgcc', '-Wl,--subsystem,windows:5.01', '-Wl,--major-os-version,5', '-Wl,--minor-os-version,1']
cpp_link_args = ['-L$SYSROOT/lib', '-L$MSYS_SYS/lib', '-Wl,--undefined=_winwrap_static_redirects', '-lwinwrap', '-ladvapi32', '-static-libgcc', '-Wl,--subsystem,windows:5.01', '-Wl,--major-os-version,5', '-Wl,--minor-os-version,1']

[properties]
anyfs_glib_only = true

[host_machine]
system = 'windows'
cpu_family = 'x86'
cpu = 'i686'
endian = 'little'
EOF

    local bdir="$WORK/build-glib"
    rm -rf "$bdir"
    unset PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_PATH PKG_CONFIG_LIBDIR
    meson setup "$bdir" "$WORK/glib-$GLIB_V" \
        --cross-file="$cross" \
        --prefix="$SYSROOT" \
        --libdir=lib \
        --buildtype=release \
        --default-library=shared \
        --wrap-mode=nodownload \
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

    ninja -C "$bdir" -j "$JOBS"
    ninja -C "$bdir" install
    # Drop unused gspawn helper exes (not shipped by anyfs or QEMU; they pull
    # in SetProcessDEPPolicy directly).
    rm -f "$SYSROOT/bin"/gspawn-win32-helper*.exe
}

ALL_LIBS=(winwrap winpthreads zstd openssl curl glib)

run_one() {
    case "$1" in
        winwrap|winpthreads|zstd|openssl|curl|glib)
            ( "build_$1" ) ;;
        *)
            echo "unknown --only target: $1 (one of: ${ALL_LIBS[*]})" >&2
            exit 1
            ;;
    esac
}

if [[ -n "$ONLY" ]]; then
    run_one "$ONLY"
else
    for lib in "${ALL_LIBS[@]}"; do
        run_one "$lib"
    done
fi

# Strip libtool .la files (hard-code absolute build-host paths).
find "$SYSROOT/lib" -maxdepth 1 -name '*.la' -delete

echo
echo "=== manifest parity check ($SYSROOT) ==="
list_actual() {
    {
        find "$SYSROOT/bin" -maxdepth 1 -name '*.dll' -printf 'bin/%f\n'
        find "$SYSROOT/lib" -maxdepth 1 \( -name '*.a' -o -name '*.dll.a' \) -printf 'lib/%f\n'
    } | sort
}
if diff -u <(grep -vE '^#|^$' "$SCRIPT_DIR/lib/mingw32_sysroot.manifest" | sort) <(list_actual); then
    echo "OK: mingw32 XP overlay matches scripts/lib/mingw32_sysroot.manifest"
elif [[ -n "$ONLY" ]]; then
    echo "(partial build via --only=$ONLY — parity mismatch expected)"
else
    echo "FAIL: mingw32 XP overlay differs from scripts/lib/mingw32_sysroot.manifest" >&2
    exit 1
fi

echo
echo "=== Windows XP SP3 ABI check ($SYSROOT/bin) ==="
"$SCRIPT_DIR/check_winxp_abi.sh" "$SYSROOT/bin"

if [[ -z "$ONLY" ]]; then
    echo
    echo "=== pkg-config probe ==="
    "$PKG_CONFIG_WRAPPER" --modversion glib-2.0 gmodule-no-export-2.0 gthread-2.0 libcurl libzstd zlib

    echo
    echo "=== static archive XP ABI link smoke test ==="
    _smoke_dir="$(mktemp -d)"
    trap 'rm -rf "$_smoke_dir"' EXIT
    cat > "$_smoke_dir/smoke.c" <<'SMOKE_EOF'
#include <curl/curl.h>
#include <openssl/ssl.h>
#include <zstd.h>
#include <glib.h>
#include <pthread.h>
static void *thr(void *p) { return p; }
int main(void) {
    pthread_t t;
    pthread_create(&t, NULL, thr, NULL);
    pthread_join(t, NULL);
    curl_global_init(CURL_GLOBAL_DEFAULT);
    CURL *c = curl_easy_init();
    if (c) curl_easy_cleanup(c);
    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (ctx) SSL_CTX_free(ctx);
    char dst[64];
    (void)ZSTD_compress(dst, sizeof(dst), "xp", 2, 1);
    (void)glib_major_version;
    curl_global_cleanup();
    return 0;
}
SMOKE_EOF
    # Place -lwinwrap after consumer archives (e.g. libcurl.a) and before
    # system import libraries (-ladvapi32 / default -lkernel32) so both
    # static_redirects.o (__imp__*) and plain_names.o (plain Win32 thunks)
    # win over kernel32.
    # shellcheck disable=SC2046
    "$CC" -O2 -I"$SYSROOT/include" "$_smoke_dir/smoke.c" -o "$_smoke_dir/smoke.exe" \
        -L"$SYSROOT/lib" \
        $("$PKG_CONFIG_WRAPPER" --cflags --libs glib-2.0 gthread-2.0 libcurl libzstd zlib) \
        -lpthread \
        -Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 \
        -static-libgcc \
        -Wl,--subsystem,console:5.01 -Wl,--major-os-version,5 -Wl,--minor-os-version,1
    "$SCRIPT_DIR/check_winxp_abi.sh" "$_smoke_dir/smoke.exe"
fi
echo "OK: built mingw32 XP overlay sysroot in $SYSROOT"
