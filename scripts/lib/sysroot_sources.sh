# shellcheck shell=bash disable=SC2034  # the pins are read by the sourcing scripts
# scripts/lib/sysroot_sources.sh — pinned upstream sources for
# scripts/build_wasm_sysroot.sh, scripts/build_linux_sysroot.sh and
# scripts/build_macos_sysroot.sh, so a library several sysroots carry has
# one version. Also the download helpers they all use. Callers set WORK
# (download + unpack dir) before calling fetch/unpack.

# fetch <url> <sha256> <dest> [mirror ...]
# Some mirrors serve an HTML error page with HTTP 200. Check every candidate
# against the same pin and publish only a complete, verified download.
fetch() (
    local url sha="$2" dest="$3" tmp
    if [[ -f "$dest" ]] && echo "$sha  $dest" | sha256sum --check --quiet - 2>/dev/null; then
        return 0
    fi
    tmp="$(mktemp "$dest.XXXXXX")" || return 1
    trap 'rm -f -- "$tmp"' EXIT
    for url in "$1" "${@:4}"; do
        echo ">>> fetch $url"
        if curl -fL --retry 3 --connect-timeout 20 -o "$tmp" "$url" &&
            echo "$sha  $tmp" | sha256sum --check --quiet -; then
            mv -f -- "$tmp" "$dest" || return 1
            return 0
        fi
        echo "Failed to download or verify $url" >&2
    done
    echo "No verified source for ${dest##*/}" >&2
    return 1
)

# unpack <tarball> <dirname> — fresh-extract into $WORK/<dirname>.
unpack() {
    local tarball="$1" dirname="$2"
    rm -rf "${WORK:?}/$dirname"
    tar -xf "$tarball" -C "$WORK"
    [[ -d "$WORK/$dirname" ]] || { echo "expected $dirname after extracting $tarball" >&2; exit 1; }
}

# ── both sysroots ────────────────────────────────────────────────────────
ZLIB_V=1.3.1
ZLIB_URL="https://github.com/madler/zlib/releases/download/v$ZLIB_V/zlib-$ZLIB_V.tar.gz"
ZLIB_MIRROR="https://zlib.net/fossils/zlib-$ZLIB_V.tar.gz"
ZLIB_SHA=9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23
BZ2_V=1.0.8
BZ2_URL="https://sourceware.org/pub/bzip2/bzip2-$BZ2_V.tar.gz"
BZ2_SHA=ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269
ZSTD_V=1.5.7
ZSTD_URL="https://github.com/facebook/zstd/releases/download/v$ZSTD_V/zstd-$ZSTD_V.tar.gz"
ZSTD_SHA=eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3
FFI_V=3.5.2
FFI_URL="https://github.com/libffi/libffi/releases/download/v$FFI_V/libffi-$FFI_V.tar.gz"
FFI_SHA=f3a3082a23b37c293a4fcd1053147b371f2ff91fa7ea1b2a52e335676bac82dc
GLIB_V=2.88.4
GLIB_URL="https://download.gnome.org/sources/glib/${GLIB_V%.*}/glib-$GLIB_V.tar.xz"
GLIB_SHA=25fd169f3b2f91fe2391ad297883ce0fcf30c69fc789ffd1c9672d1332b1c5a8
# util-linux: the wasm recipe builds the peru checkout (paths.util_linux) and
# checks it is at UL_V; the linux recipe uses the release tarball, which ships
# a generated configure.
UL_V=2.40.4
UL_URL="https://www.kernel.org/pub/linux/utils/util-linux/v${UL_V%.*}/util-linux-$UL_V.tar.xz"
UL_SHA=5c1daf733b04e9859afdc3bd87cc481180ee0f88b5c0946b16fdec931975fb79

# ── linux sysroot (OpenSSL and curl: macos too) ──────────────────────────
AIO_V=0.3.113
# Pagure no longer hosts this release. Both mirrors keep the original tarball.
AIO_URL="https://ftp.debian.org/debian/pool/main/liba/libaio/libaio_${AIO_V}.orig.tar.gz"
AIO_MIRROR="https://sources.buildroot.net/libaio/libaio-$AIO_V.tar.gz"
AIO_SHA=2c44d1c5fd0d43752287c9ae1eb9c023f04ef848ea8d4aafa46e9aedb678200b
URING_V=2.15
URING_URL="https://github.com/axboe/liburing/archive/refs/tags/liburing-$URING_V.tar.gz"
URING_SHA=8d052f2622dcb3678cbaee5ff582a87572672a6c0a56533cdda5b65cb636120a
FUSE_V=3.18.3
FUSE_URL="https://github.com/libfuse/libfuse/releases/download/fuse-$FUSE_V/fuse-$FUSE_V.tar.gz"
FUSE_SHA=bcd19582c5e30f7fe45dd86a5540e998590aa01903afc7ebcbeea6c8ac5421ee
OPENSSL_V=3.5.9
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_V/openssl-$OPENSSL_V.tar.gz"
OPENSSL_SHA=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
CURL_V=8.22.0
CURL_URL="https://curl.se/download/curl-$CURL_V.tar.xz"
CURL_SHA=f7ef3ae8a22e521f289803fe93543eb64c329b58aa73a9e224dfd915a2a5f4f7

# ── macos sysroot only ───────────────────────────────────────────────────
# libSystem has no iconv (it is /usr/lib/libiconv.2.dylib, which zig ships no
# stub for); GLib needs one.
ICONV_V=1.18
ICONV_URL="https://ftp.gnu.org/pub/gnu/libiconv/libiconv-$ICONV_V.tar.gz"
ICONV_MIRROR="https://mirrors.kernel.org/gnu/libiconv/libiconv-$ICONV_V.tar.gz"
ICONV_SHA=3b08f5f4f9b4eb82f151a7040bfd6fe6c6fb922efe4b1659c66ea933276965e8
# macFUSE: only its libfuse3 headers and a link stub of libfuse3 are taken
# (build_macos_sysroot.sh --only=macfuse); users install macFUSE themselves.
MACFUSE_V=5.4.0
MACFUSE_URL="https://github.com/macfuse/macfuse/releases/download/macfuse-$MACFUSE_V/macfuse-$MACFUSE_V.dmg"
MACFUSE_SHA=861814f0ac7fa8f6547ea40cdd49a36ac84bcc7d34f38a1fa74e8cf68b0401c5
