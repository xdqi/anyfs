#!/bin/bash
# Build QEMU block-layer libraries + libanyfs-qemublk shared object for one or
# more anyfs-reader targets.
#
# Usage: ./build_qemu.sh [OPTIONS]
#
# Options:
#   --qemu-src=DIR      QEMU source tree (default: qemu_src from
#                       build.config.toml; falls back to deps/qemu)
#   --out-prefix=PFX    Build-dir prefix inside qemu-src (default: build-anyfs)
#                       Produces <qemu-src>/<PFX>-<target>/.
#   --targets=LIST      Comma-separated subset of:
#                         linux-amd64,mingw32,mingw64,macos-arm64,macos-x86_64
#                       (default: linux-amd64,mingw32,mingw64)
#   --reconfigure       Wipe build dir and re-run configure
#   --cc=CMD            C compiler override passed to configure as --cc= for
#                       linux-amd64 only; switching compilers needs --reconfigure
#   -j N                Parallelism (default: nproc)
#   -h, --help
#
# Per target the script produces a libanyfs-qemublk.{so,dll} that exposes the
# QEMU block-driver entry points used by anyfs-reader's qemu_backend.c.
# linux-amd64 builds with scripts/lib/zig-cc (glibc floor, baseline x86-64)
# against the static sysroot from scripts/build_linux_sysroot.sh; mingw uses
# msys2-cross's per-target pkg-config wrappers (msys-cross-pkgconfig).
# macos-arm64/macos-x86_64 cross-build with zig (scripts/macho/<arch>-macos-cc,
# deployment targets in scripts/macho/macos_target.sh) against
# scripts/build_macos_sysroot.sh's sysroot, and stop at the static archives:
# anyfs links them statically, as on linux-amd64.
#
# Prereqs:
#   - QEMU source tree at $QEMU_SRC (qemu_src in build.config.toml).
#     util/fdmon-poll.c must have 'static' removed from its __thread
#     declarations so a shared object can resolve them — handled by the
#     project's local patch.
#   - For mingw: msys2-cross with mingw-w64-{i686,x86_64}-{glib2,zlib,zstd}
#     installed under <toolchains.msys2_cross>/{mingw32,mingw64}.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck source=macho/llvm_tools.sh
source "$SCRIPT_DIR/macho/llvm_tools.sh"

QEMU_SRC="${QEMU_SRC:-$ANYFS_PATHS_QEMU_SRC}"
OUT_PFX="build-anyfs"
TARGETS_REQ="linux-amd64,mingw32,mingw64"
RECONFIGURE=0
JOBS="$(nproc)"
CC_OVERRIDE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --qemu-src=*)   QEMU_SRC="${1#--qemu-src=}"; shift ;;
        --qemu-src)     QEMU_SRC="$2"; shift 2 ;;
        --out-prefix=*) OUT_PFX="${1#--out-prefix=}"; shift ;;
        --out-prefix)   OUT_PFX="$2"; shift 2 ;;
        --targets=*)    TARGETS_REQ="${1#--targets=}"; shift ;;
        --targets)      TARGETS_REQ="$2"; shift 2 ;;
        --reconfigure)  RECONFIGURE=1; shift ;;
        --cc=*)         CC_OVERRIDE="${1#--cc=}"; shift ;;
        --cc)           CC_OVERRIDE="$2"; shift 2 ;;
        -j)             JOBS="$2"; shift 2 ;;
        -j*)            JOBS="${1#-j}"; shift ;;
        -h|--help)
            awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

# Resolve QEMU_SRC to absolute: build_one() does `cd "$builddir" && "$QEMU_SRC/configure"`,
# so a relative --qemu-src (e.g. deps/qemu) would break after the cd.
[[ -d "$QEMU_SRC" ]] && QEMU_SRC="$(cd "$QEMU_SRC" && pwd)"

if [[ ! -f "$QEMU_SRC/configure" ]]; then
    echo "Error: $QEMU_SRC/configure not found." >&2
    exit 1
fi

IFS=',' read -ra TARGETS_ARR <<< "$TARGETS_REQ"
for T in "${TARGETS_ARR[@]}"; do
    case "$T" in
        linux-amd64|mingw32|mingw64|macos-arm64|macos-x86_64) ;;
        *) echo "Unknown target: $T" >&2; exit 1 ;;
    esac
done

# Configure args common to every target. Block layer + format drivers only.
COMMON_CONFIGURE=(
    --disable-system --disable-user --enable-tools
    --disable-guest-agent --disable-docs
    --disable-gtk --disable-sdl --disable-opengl --disable-vnc --disable-spice
    --disable-gnutls --disable-blkio --disable-numa
    --disable-cap-ng --disable-seccomp --disable-libssh --enable-curl
    --disable-rbd --disable-vde
    --disable-nettle --disable-gcrypt --disable-smartcard
    --disable-usb-redir --disable-libudev --disable-fuse
    --disable-libiscsi --disable-libnfs
    --target-list=
)

# The static archives we link into libanyfs-qemublk.
QEMU_LIBS=(
    libblock.a
    libqemuutil.a
    libio.a
    libqom.a
    libauthz.a
    libcrypto.a
    libevent-loop-base.a
)

# Per-target configure / link helpers ---------------------------------------

# macOS arch of a macos-* target; the sysroot lives in a per-arch directory.
macos_arch_for() { echo "${1#macos-}"; }
macos_sysroot_for() { echo "$ANYFS_PATHS_MACOS_SYSROOT/$(macos_arch_for "$1")"; }
# build_one runs as `if ! build_one …`, where bash suspends `set -e`; every
# step that can fail therefore carries an explicit `|| return 1`.

configure_for() {
    # Emits the configure arg list specific to $1, one arg per line so the
    # caller can mapfile it without word-splitting issues.
    local target="$1"
    case "$target" in
        linux-amd64)
            # zig at the glibc floor against the static sysroot. -I/-L: bzip2
            # has no .pc and QEMU's io_uring link probe passes no dependency,
            # so the sysroot must be on the default search path. --enable-*
            # makes a missing library fail configure instead of silently
            # dropping a driver. vhost-user calls memfd_create (glibc 2.27).
            # --disable-pie/--disable-werror replace a later `meson configure`,
            # which would make ninja re-run meson outside our environment.
            # -fPIC (not -fno-pie) keeps configure's link tests working.
            printf '%s\n' \
                "--cc=$SCRIPT_DIR/lib/zig-cc" \
                "--cxx=$SCRIPT_DIR/lib/zig-c++" \
                '--disable-pixman' '--disable-png' '--disable-vhost-user' \
                '--enable-bzip2' '--enable-zstd' \
                '--enable-linux-aio' '--enable-linux-io-uring' \
                '--disable-pie' '--disable-werror' \
                '--extra-cflags=-fPIC' \
                "--extra-cflags=-I$ANYFS_PATHS_LINUX_SYSROOT/include" \
                "--extra-ldflags=-L$ANYFS_PATHS_LINUX_SYSROOT/lib"
            ;;
        mingw32)
            printf '%s\n' \
                '--cross-prefix=i686-w64-mingw32-' \
                '--cpu=i386' \
                '--disable-pixman' \
                '--disable-png' \
                '--enable-bzip2' \
                '--enable-zstd' \
                "--extra-cflags=-I$ANYFS_PATHS_MINGW32_SYSROOT/include" \
                "--extra-cflags=-I$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/include" \
                "--extra-ldflags=-L$ANYFS_PATHS_MINGW32_SYSROOT/lib" \
                "--extra-ldflags=-L$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/lib"
            ;;
        mingw64)
            printf '%s\n' \
                '--cross-prefix=x86_64-w64-mingw32-' \
                '--disable-pixman' \
                '--disable-png' \
                "--extra-cflags=-I$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw64/include" \
                "--extra-ldflags=-L$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw64/lib"
            ;;
        macos-arm64|macos-x86_64)
            # zig for the arch's deployment target against the macOS sysroot.
            # --cross-prefix only makes configure write a cross file (the
            # tools come from the environment, see build_one). -F: QEMU's
            # meson requires the CoreFoundation framework on darwin and zig
            # ships none; scripts/macho/sdk-stubs has a link stub. Without
            # IOKit headers file-posix.c compiles no host-device code, so
            # nothing calls into it. QEMU uses ObjC only for system
            # emulators; zig cc stands in as the ObjC compiler.
            local arch sys cpu
            arch="$(macos_arch_for "$target")"
            sys="$(macos_sysroot_for "$target")"
            case "$arch" in arm64) cpu=aarch64 ;; x86_64) cpu=x86_64 ;; esac
            printf '%s\n' \
                "--cross-prefix=$cpu-apple-darwin-" \
                "--cc=$SCRIPT_DIR/macho/$arch-macos-cc" \
                "--cxx=$SCRIPT_DIR/macho/$arch-macos-c++" \
                "--objcc=$SCRIPT_DIR/macho/$arch-macos-cc" \
                '--disable-pixman' '--disable-png' \
                '--enable-bzip2' '--enable-zstd' \
                '--disable-pie' '--disable-werror' \
                "--extra-cflags=-I$sys/include" \
                "--extra-cflags=-F$SCRIPT_DIR/macho/sdk-stubs/Frameworks" \
                "--extra-ldflags=-L$sys/lib" \
                "--extra-ldflags=-F$SCRIPT_DIR/macho/sdk-stubs/Frameworks"
            ;;
    esac
}

# Compiler used to link the shared object.
linker_cc_for() {
    case "$1" in
        linux-amd64) echo "$SCRIPT_DIR/lib/zig-cc" ;;
        mingw32)
            if [[ -x "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/i686-w64-mingw32-gcc" ]]; then
                echo "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/i686-w64-mingw32-gcc"
            else
                echo "i686-w64-mingw32-gcc"
            fi ;;
        mingw64)
            if [[ -x "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/x86_64-w64-mingw32-gcc" ]]; then
                echo "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/x86_64-w64-mingw32-gcc"
            else
                echo "x86_64-w64-mingw32-gcc"
            fi ;;
    esac
}

# Link flags for the pkg-config modules ($2...) of target $1. linux-amd64
# resolves against the static sysroot (--static: Libs.private pulls OpenSSL
# into libcurl's line, etc.). mingw32 resolves through the XP overlay wrapper.
pkg_libs_for() {
    local target="$1"
    shift
    case "$target" in
        linux-amd64)
            PKG_CONFIG_LIBDIR="$ANYFS_PATHS_LINUX_SYSROOT/lib/pkgconfig" \
                pkg-config --static --libs "$@" ;;
        mingw32) "$SCRIPT_DIR/lib/mingw32-pkg-config.sh" --libs "$@" ;;
        mingw64) x86_64-w64-mingw32-pkg-config --libs "$@" ;;
    esac
}

# Output filename of the shared library (relative to the build dir).
shared_artifact_for() {
    case "$1" in
        linux-amd64)     echo "libanyfs-qemublk.so" ;;
        mingw32|mingw64) echo "libanyfs-qemublk.dll" ;;
    esac
}

# Extra (non-pkg-config) libs the link needs.
extra_libs_for() {
    case "$1" in
        linux-amd64)
            # Static from the sysroot: libaio (no .pc) for native AIO, libbz2
            # (no .pc) for the dmg driver; libm because qcow2/parallels use
            # floating-point helpers. -z defs: an unresolved symbol — e.g. a
            # glibc function above the floor — fails the link instead of
            # failing at load time.
            printf '%s\n' "-L$ANYFS_PATHS_LINUX_SYSROOT/lib" "-laio" "-lbz2" "-lm" "-Wl,-z,defs"
            ;;
        mingw32)
            # Windows XP SP3 target: overlay libwinwrap.a comes AFTER QEMU
            # archives + static libcurl/openssl/zstd ($pkg_libs) + winpthread
            # and BEFORE system import libraries (-ladvapi32 / -lkernel32) so
            # both static_redirects.o (__imp__*) and plain_names.o win.
            printf '%s\n' \
                "-L$ANYFS_PATHS_MINGW32_SYSROOT/lib" \
                "-L$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/lib" \
                "-lpthread" "-lbz2" "-lm" \
                "-Wl,--undefined=_winwrap_static_redirects" "-lwinwrap" \
                "-ladvapi32" "-lws2_32" "-liphlpapi" \
                "-Wl,--subsystem,windows:5.01" \
                "-Wl,--major-os-version,5" "-Wl,--minor-os-version,1"
            ;;
        mingw64)
            # No native libaio on Windows; QEMU uses its win32 AIO emulation.
            # Linker needs explicit Win32 import libs because the QEMU configure
            # records those flags for the *final* executables, not for a
            # standalone shared link:
            #   -lpthread            winpthread (clock_gettime, qemu thread shims)
            #   -lws2_32/-liphlpapi  network helpers pulled in by URI parsers
            # Note: -lpathcch and -lsynchronization are intentionally omitted
            # (0018-win7-compat.patch removes static Win8+ API-set imports).
            printf '%s\n' \
                "-lpthread" \
                "-lws2_32" "-liphlpapi" "-lbz2" "-lm"
            ;;
    esac
}

# Pkg-config modules to resolve for the shared link. `libcurl` is included
# so QEMU's `block/curl.c` (built because --enable-curl is in COMMON_CONFIGURE)
# can resolve curl_* symbols at shared-link time. Adds ~700 KB libcurl-4.dll
# next to the deliverable on mingw64; on Linux it is linked statically from
# the sysroot.
pkg_modules_for() {
    case "$1" in
        linux-amd64)
            # pixman is disabled on every target. liburing is static in the
            # sysroot, so the .so carries it instead of leaving it to consumers.
            printf '%s\n' "glib-2.0" "gthread-2.0" "zlib" "libzstd" "libcurl" "liburing"
            ;;
        mingw32|mingw64)
            # pixman is disabled at configure time for both mingw targets.
            printf '%s\n' "glib-2.0" "gthread-2.0" "zlib" "libzstd" "libcurl"
            ;;
    esac
}

# Build steps ----------------------------------------------------------------

build_one() {
    local target="$1"
    local builddir="$QEMU_SRC/$OUT_PFX-$target"

    echo
    echo "=============================================================="
    echo "  Building QEMU block layer for $target"
    echo "  src:      $QEMU_SRC"
    echo "  builddir: $builddir"
    echo "=============================================================="

    # Configure (fresh or skip if already configured) ------------------------
    if [[ $RECONFIGURE -eq 1 ]]; then
        rm -rf "$builddir"
    fi

    mapfile -t target_cfg < <(configure_for "$target")

    local cc_cfg=()
    [[ -n "$CC_OVERRIDE" && "$target" == "linux-amd64" ]] && cc_cfg=("--cc=$CC_OVERRIDE")

    # linux-amd64: pkg-config sees only the sysroot. configure writes
    # $PKG_CONFIG into config-meson.cross, the native file meson re-reads on
    # every regen, so a later ninja-triggered regen can't find host .pc files.
    local pkgcfg_env=()
    local tool_path="$PATH"
    if [[ "$target" == mingw* && -d "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin" ]]; then
        tool_path="$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin:$PATH"
    fi
    local sysroot_dir=""
    if [[ "$target" == mingw32 ]]; then
        sysroot_dir="$ANYFS_PATHS_MINGW32_SYSROOT"
        if [[ ! -f "$ANYFS_PATHS_MINGW32_SYSROOT/lib/pkgconfig/glib-2.0.pc" \
              || ! -f "$ANYFS_PATHS_MINGW32_SYSROOT/lib/libwinwrap.a" ]]; then
            echo "ERROR: no mingw32 XP overlay sysroot at $ANYFS_PATHS_MINGW32_SYSROOT — run scripts/build_mingw32_sysroot.sh or scripts/fetch_sysroot.sh mingw32" >&2
            return 1
        fi
        pkgcfg_env=(PATH="$tool_path" PKG_CONFIG="$SCRIPT_DIR/lib/mingw32-pkg-config.sh")
        # A tree configured for a different pkg-config wrapper, XP overlay
        # sysroot, or msys2-cross prefix can't switch in place (e.g. a CI
        # cache restored across a sysroot path migration).
        if [[ -f "$builddir/build.ninja" ]] \
           && { ! grep -qF "$SCRIPT_DIR/lib/mingw32-pkg-config.sh" "$builddir/config-meson.cross" 2>/dev/null \
                || ! grep -qF -- "-I$ANYFS_PATHS_MINGW32_SYSROOT/include" "$builddir/config-meson.cross" 2>/dev/null \
                || ! grep -qF -- "-I$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/include" "$builddir/config-meson.cross" 2>/dev/null; }; then
            echo "  $builddir was configured for a different mingw32 sysroot/toolchain — recreating"
            rm -rf "$builddir"
        fi
    elif [[ "$target" == mingw64 ]]; then
        pkgcfg_env=(PATH="$tool_path")
    fi
    if [[ "$target" == macos-* ]]; then
        local msys
        msys="$(macos_sysroot_for "$target")"
        sysroot_dir="$msys"
        if [[ ! -f "$msys/lib/pkgconfig/glib-2.0.pc" ]]; then
            echo "ERROR: no macOS sysroot at $msys — run scripts/fetch_sysroot.sh macos or scripts/build_macos_sysroot.sh --arch=$(macos_arch_for "$target")" >&2
            return 1
        fi
        local nm strip
        nm="$(llvm_tool llvm-nm)" && strip="$(llvm_tool llvm-strip)" || return 1
        pkgcfg_env=(PKG_CONFIG="env PKG_CONFIG_LIBDIR=$msys/lib/pkgconfig pkg-config"
                    AR="$SCRIPT_DIR/macho/macos-ar" RANLIB="$SCRIPT_DIR/macho/macos-ranlib"
                    NM="$nm" STRIP="$strip")
        # A tree configured against a different sysroot path (e.g. a CI cache
        # restored after switching from ~/.cache to .toolchain/macos-sysroot)
        # can't switch in place.
        if [[ -f "$builddir/build.ninja" ]] \
           && ! grep -qF -- "-I$msys/include" "$builddir/config-meson.cross" 2>/dev/null; then
            echo "  $builddir was configured for a different macOS sysroot — recreating"
            rm -rf "$builddir"
        fi
    fi
    if [[ "$target" == linux-amd64 ]]; then
        sysroot_dir="$ANYFS_PATHS_LINUX_SYSROOT"
        pkgcfg_env=(PKG_CONFIG="env PKG_CONFIG_LIBDIR=$ANYFS_PATHS_LINUX_SYSROOT/lib/pkgconfig pkg-config")
        if [[ ! -f "$ANYFS_PATHS_LINUX_SYSROOT/lib/pkgconfig/glib-2.0.pc" ]]; then
            echo "ERROR: no linux sysroot at $ANYFS_PATHS_LINUX_SYSROOT — run scripts/fetch_sysroot.sh linux or scripts/build_linux_sysroot.sh" >&2
            return 1
        fi
        # A tree configured with another compiler or sysroot path can't switch
        # in place.
        if [[ -f "$builddir/build.ninja" ]] \
           && { { [[ -z "$CC_OVERRIDE" ]] && ! grep -qF "$SCRIPT_DIR/lib/zig-cc" "$builddir/config-meson.cross" 2>/dev/null; } \
                || ! grep -qF -- "-I$ANYFS_PATHS_LINUX_SYSROOT/include" "$builddir/config-meson.cross" 2>/dev/null; }; then
            echo "  $builddir was configured for a different compiler or linux sysroot — recreating"
            rm -rf "$builddir"
        fi
    fi

    # A build directory restored from an older QEMU release (e.g. 11.0.0 ->
    # 11.1.4) carries removed meson options in build.dat and fails on
    # `meson --internal regenerate`. Recreate when VERSION or prebuilt sysroot
    # tag changed.
    local src_qemu_ver="" sysroot_tag=""
    [[ -f "$QEMU_SRC/VERSION" ]] && src_qemu_ver="$(tr -d '[:space:]' < "$QEMU_SRC/VERSION")"
    [[ -n "$sysroot_dir" && -f "$sysroot_dir/.release-tag" ]] \
        && sysroot_tag="$(tr -d '[:space:]' < "$sysroot_dir/.release-tag")"
    if [[ -n "$src_qemu_ver" && -f "$builddir/build.ninja" ]] \
       && ! grep -qF "#define QEMU_VERSION \"$src_qemu_ver\"" "$builddir/config-host.h" 2>/dev/null; then
        echo "  $builddir was configured for a different QEMU version (want $src_qemu_ver) — recreating"
        rm -rf "$builddir"
    fi
    if [[ -n "$sysroot_tag" && -f "$builddir/build.ninja" ]] \
       && [[ "$(cat "$builddir/.sysroot-tag" 2>/dev/null || true)" != "$sysroot_tag" ]]; then
        echo "  $builddir was configured for a different sysroot release (want $sysroot_tag) — recreating"
        rm -rf "$builddir"
    fi

    if [[ ! -f "$builddir/build.ninja" ]]; then
        rm -rf "$builddir"
        mkdir -p "$builddir"
        ( cd "$builddir" && env "${pkgcfg_env[@]}" "$QEMU_SRC/configure" \
              "${COMMON_CONFIGURE[@]}" "${target_cfg[@]}" "${cc_cfg[@]}" ) \
            || return 1
        # b_pie=false matches the -fPIC flags; needed for the shared link
        # (with PIE objects it fails with "failed to set dynamic section
        # sizes: bad value"). werror=false keeps the build from tripping over
        # libc-vs-QEMU prototype drift. linux-amd64 passes both to configure
        # (--disable-pie/--disable-werror): a `meson configure` here would
        # make the next ninja re-run meson outside our environment, where it
        # found host libraries. mingw sets them afterwards (its per-target
        # pkg-config wrappers can't see host .pc files), with the meson
        # configure just ran (QEMU's pyvenv): when the system meson is too old
        # (Ubuntu 24.04 apt: 1.3.2), configure installs a newer one there, and
        # the system meson cannot read its build.dat.
        if [[ "$target" == mingw* ]]; then
            "$builddir/pyvenv/bin/meson" configure "$builddir" \
                -Db_pie=false -Dwerror=false || return 1
        fi
        [[ -n "$sysroot_tag" ]] && printf '%s\n' "$sysroot_tag" > "$builddir/.sysroot-tag"
    fi

    # Build the static libs ---------------------------------------------------
    ( cd "$builddir" && PATH="$tool_path" ninja -j"$JOBS" "${QEMU_LIBS[@]}" ) || return 1

    # Verify all libs are present before attempting the shared link.
    for lib in "${QEMU_LIBS[@]}"; do
        if [[ ! -f "$builddir/$lib" ]]; then
            echo "ERROR: $builddir/$lib missing after ninja" >&2
            return 1
        fi
    done

    # macOS: anyfs links the archives; check they are Mach-O for the arch and
    # its deployment target, and carry the drivers anyfs advertises.
    if [[ "$target" == macos-* ]]; then
        "$SCRIPT_DIR/macho/check_macho.sh" --arch="$(macos_arch_for "$target")" \
            "${QEMU_LIBS[@]/#/$builddir/}" || return 1
        local drv members
        members="$("$SCRIPT_DIR/macho/macos-ar" t "$builddir/libblock.a")"
        for drv in qcow2 vmdk vdi vpc vhdx dmg dmg-bz2 raw-format file-posix curl; do
            grep -qx "block_$drv.c.o" <<<"$members" \
                || { echo "ERROR: libblock.a has no block/$drv.c" >&2; return 1; }
        done
        echo "Built: static archives in $builddir (${QEMU_LIBS[*]})"
        return 0
    fi

    # Link the shared object -------------------------------------------------
    local cc out
    cc="$(linker_cc_for "$target")"
    out="$builddir/$(shared_artifact_for "$target")"

    mapfile -t pkg_mods   < <(pkg_modules_for "$target")
    mapfile -t extra_libs < <(extra_libs_for "$target")

    # pkg-config --libs may return zero entries if a module is missing — fail
    # loudly rather than producing an under-linked DLL.
    local pkg_libs
    pkg_libs="$(PATH="$tool_path" pkg_libs_for "$target" "${pkg_mods[@]}")" || return 1

    echo "  linker: $cc"
    echo "  pkg modules: ${pkg_mods[*]}"
    echo "  -> $(basename "$out")"

    # On mingw, QEMU's __thread variables resolve via __emutls_get_address
    # from libgcc_eh.a. The msys2-cross toolchain ships only the static
    # archive (no libgcc_s.dll.a), so -shared-libgcc would fail to find an
    # import library — embed it instead with -static-libgcc and a trailing
    # -lgcc_eh so emutls.o is pulled in after the QEMU libs that reference it.
    # On mingw32, also anchor libwinwrap.a BEFORE $pkg_libs because $pkg_libs
    # pulls -liphlpapi/-ladvapi32 (whose post-XP imports winwrap redirects).
    local libgcc_flag=() libgcc_trailing=() winwrap_pre=()
    case "$target" in
        mingw32)
            libgcc_flag=("-static-libgcc")
            libgcc_trailing=("-lgcc_eh")
            winwrap_pre=("-L$ANYFS_PATHS_MINGW32_SYSROOT/lib" "-Wl,--undefined=_winwrap_static_redirects" "-lwinwrap")
            ;;
        mingw64)
            libgcc_flag=("-static-libgcc")
            libgcc_trailing=("-lgcc_eh")
            ;;
    esac

    # libblock.a gets --whole-archive so the format driver constructors get
    # pulled in; the rest go in a --start-group so circular refs resolve.
    # shellcheck disable=SC2086
    "$cc" -shared -o "$out" \
        "${libgcc_flag[@]}" \
        -Wl,--whole-archive "$builddir/libblock.a" \
        -Wl,--no-whole-archive \
        -Wl,--start-group \
        "$builddir/libqemuutil.a" \
        "$builddir/libio.a" \
        "$builddir/libqom.a" \
        "$builddir/libauthz.a" \
        "$builddir/libcrypto.a" \
        "$builddir/libevent-loop-base.a" \
        -Wl,--end-group \
        "${libgcc_trailing[@]}" \
        "${winwrap_pre[@]}" \
        $pkg_libs \
        "${extra_libs[@]}" || return 1

    if [[ "$target" == linux-amd64 ]]; then
        "$SCRIPT_DIR/check_linux_abi.sh" 2.11 "$out" || return 1
    elif [[ "$target" == mingw32 ]]; then
        "$SCRIPT_DIR/check_winxp_abi.sh" "$out" || return 1
    elif [[ "$target" == mingw64 ]]; then
        "$SCRIPT_DIR/check_win7_abi.sh" "$out" || return 1
    fi

    echo "Built: $(ls -lh "$out" | awk '{print $5, $NF}')"
}

# Native patch subset (patches/qemu/series.native) — applied once to the
# shared source tree before any target builds.
# shellcheck source=lib/qemu_patches.sh
source "$SCRIPT_DIR/lib/qemu_patches.sh"
qemu_revert_retired "$QEMU_SRC" "$SCRIPT_DIR/../patches/qemu/retired" || exit 1
qemu_apply_series "$QEMU_SRC" "$SCRIPT_DIR/../patches/qemu/series.native" || exit 1

FAILED=()
for T in "${TARGETS_ARR[@]}"; do
    if ! build_one "$T"; then
        FAILED+=("$T")
    fi
done

echo
if [[ ${#FAILED[@]} -eq 0 ]]; then
    echo "=== QEMU build complete for: ${TARGETS_ARR[*]} ==="
else
    echo "=== QEMU build FAILED for: ${FAILED[*]} ==="
    exit 1
fi
