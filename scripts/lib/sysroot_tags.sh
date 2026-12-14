# shellcheck shell=bash
# scripts/lib/sysroot_tags.sh — single source of truth for default prebuilt
# sysroot GitHub Release tags. Bumping a tag here invalidates cached
# .toolchain/<target>-sysroot/ installs and triggers re-download in CI and
# local scripts/fetch_sysroot.sh runs.
#
# Override any tag via the corresponding environment variable before running
# scripts/fetch_sysroot.sh.

# r4 ships GLib 2.90.2, util-linux 2.42.4, zlib 1.4, zstd 1.6.0, libffi 3.8.3
# built with emsdk 7.0.5 and retains the libblkid crc32c rename for ext4 probes.
: "${WASM_SYSROOT_TAG:=wasm-sysroot-r4}"

# r1 ships static linux-amd64 deps (glibc 2.11 floor, zig cc 0.17.1).
: "${LINUX_SYSROOT_TAG:=linux-sysroot-r1}"

# r1 ships static macOS arm64 + x86_64 deps (zig cc 0.17.1).
: "${MACOS_SYSROOT_TAG:=macos-sysroot-r1}"

# r1 ships the Windows XP SP3 (NT 5.1) mingw32 overlay (winwrap v0.5.5,
# mingw-w64 v14.0.0 winpthreads, zstd 1.6.0, OpenSSL 4.1.1, curl 8.24.0,
# patched GLib 2.90.2).
: "${MINGW32_SYSROOT_TAG:=mingw32-sysroot-r1}"
