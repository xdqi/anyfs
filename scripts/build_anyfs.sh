#!/bin/bash
# Build anyfs-reader for one or more targets, against pre-built LKL trees.
#
# Usage: ./build_anyfs.sh [OPTIONS]
#
# Options:
#   --targets=LIST      Comma-separated subset of:
#                         linux-amd64,mingw32,mingw64,macos-arm64,macos-x86_64
#                       (default: linux-amd64,mingw32,mingw64)
#   --components=LIST   Comma-separated subset of: core,server,fuse
#                       core   = libanyfs_core.a (with qemublk backend if avail)
#                       server = anyfs-ksmbd + anyfs-nfsd + anyfs-lspart
#                       fuse   = anyfs-fuse (Linux only; WinFSP removed)
#                       (default: core,server,fuse)
#   --src=DIR           anyfs-reader source root (default: <script-parent>)
#   --out-prefix=PFX    Build-dir prefix (default: build-anyfs)
#                       Produces <src>/<PFX>-<target>/.
#   --qemu-root=DIR     QEMU source tree (default: from build.config.toml)
#   --ksmbd-root=DIR    ksmbd-tools source tree (default: from build.config.toml)
#   --lkl-src=DIR       Linux kernel source tree (default: from
#                       build.config.toml). Meson
#                       needs this for tools/lkl/include/{lkl.h,lkl_host.h};
#                       the option default in meson_options.txt is the literal
#                       string '${LINUX_SRC}' which cannot be auto-resolved,
#                       so this flag must point at the real tree.
#   --reconfigure       Wipe each build dir and run meson setup fresh
#   -j N                Parallelism (default: nproc)
#   -h, --help
#
# Prereqs: lkl-<target>/tools/lkl/ must already contain liblkl.a/.dll (or .so)
# and Makefile.conf. Build them first with the LKL scripts:
#     scripts/gen_lkl_config.sh --targets=...
#     scripts/build_lkl.sh      --targets=...
# macos-<arch> cross-builds with zig (scripts/macho/<arch>-macos-cc) and links
# build/macos/<arch>/{liblkl-host.a,liblkl-kernel.dylib}
# (scripts/macho/build_kernel_dylib.sh + build_host_lib.sh); the ELF tree
# lkl-linux-arm64 / lkl-linux-amd64 supplies the generated headers. QEMU and
# the libraries come from build_qemu.sh --targets=macos-<arch> and
# build_macos_sysroot.sh --arch=<arch>.
#
# Per-target dependencies auto-detected; missing optional pieces are skipped
# with a warning rather than failing the whole build.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck source=macho/llvm_tools.sh
source "$SCRIPT_DIR/macho/llvm_tools.sh"

# Meson refuses absolute paths that point inside the source tree (see NOTE
# below), so config defaults are re-relativized against SRC_DIR when inside it.
rel_to_src() {
    case "$1" in
        "$SRC_DIR"/*) printf '%s\n' "${1#"$SRC_DIR"/}" ;;
        *)            printf '%s\n' "$1" ;;
    esac
}

TARGETS_REQ="linux-amd64,mingw32,mingw64"
COMPONENTS_REQ="core,server,fuse"
OUT_PFX="build-anyfs"
QEMU_ROOT="$(rel_to_src "$ANYFS_PATHS_QEMU_SRC")"
KSMBD_ROOT="$(rel_to_src "$ANYFS_PATHS_KSMBD_TOOLS")"
LKL_SRC="$(rel_to_src "$ANYFS_PATHS_LINUX_SRC")"
RECONFIGURE=0
JOBS="$(nproc)"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --targets=*)    TARGETS_REQ="${1#--targets=}"; shift ;;
        --targets)      TARGETS_REQ="$2"; shift 2 ;;
        --components=*) COMPONENTS_REQ="${1#--components=}"; shift ;;
        --components)   COMPONENTS_REQ="$2"; shift 2 ;;
        --src=*)        SRC_DIR="${1#--src=}"; shift ;;
        --src)          SRC_DIR="$2"; shift 2 ;;
        --out-prefix=*) OUT_PFX="${1#--out-prefix=}"; shift ;;
        --out-prefix)   OUT_PFX="$2"; shift 2 ;;
        --qemu-root=*)  QEMU_ROOT="${1#--qemu-root=}"; shift ;;
        --qemu-root)    QEMU_ROOT="$2"; shift 2 ;;
        --ksmbd-root=*) KSMBD_ROOT="${1#--ksmbd-root=}"; shift ;;
        --ksmbd-root)   KSMBD_ROOT="$2"; shift 2 ;;
        --lkl-src=*)    LKL_SRC="${1#--lkl-src=}"; shift ;;
        --lkl-src)      LKL_SRC="$2"; shift 2 ;;
        --reconfigure)  RECONFIGURE=1; shift ;;
        -j)             JOBS="$2"; shift 2 ;;
        -j*)            JOBS="${1#-j}"; shift ;;
        -h|--help)
            awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

# NOTE: do NOT absolutize LKL_SRC/QEMU_ROOT/KSMBD_ROOT here. They are passed to
# meson as -Dlkl_src/-Dqemu_root/-Dksmbd_tools_root and meson resolves relative
# paths against the source root (we `cd "$SRC_DIR"` before `meson setup`). An
# absolute path that points *inside* the source tree (e.g. the CI's deps/linux)
# makes meson error: "Tried to form an absolute path to a dir in the source tree."
# Relative deps/* paths are correct here (unlike build_qemu/build_libblkid, which
# cd into a build dir and use the src path via the shell).

IFS=',' read -ra TARGETS_ARR  <<< "$TARGETS_REQ"
IFS=',' read -ra COMPONENTS_ARR <<< "$COMPONENTS_REQ"

has_comp() {
    local needle="$1"
    for c in "${COMPONENTS_ARR[@]}"; do
        [[ "$c" == "$needle" ]] && return 0
    done
    return 1
}

# Pre-built QEMU build dirs that expose libanyfs-qemublk.{so,dll}.
# Layout produced by scripts/build_qemu.sh: <qemu_root>/build-anyfs-<target>/.
qemu_build_for() {
    case "$1" in
        linux-amd64|mingw32|mingw64|macos-arm64|macos-x86_64) echo "$QEMU_ROOT/build-anyfs-$1" ;;
        *) return 1 ;;
    esac
}

# Whether the anyfs build should link the QEMU block backend dynamically.
# mingw must use the DLL (avoids IMAGE_REL_AMD64_REL32 overflow from a static
# link); Linux keeps the smaller, self-contained static link.
qemu_shared_for() {
    case "$1" in
        linux-amd64|macos-*) echo "false" ;;
        mingw32|mingw64) echo "true" ;;
    esac
}

qemu_artifact_for() {
    # Returns a path under $qbuild that proves the right kind of QEMU output
    # exists for this target — checked before invoking meson so a broken or
    # incomplete QEMU build fails the anyfs step early.
    local target="$1" qbuild="$2"
    case "$(qemu_shared_for "$target")" in
        true)
            case "$target" in
                linux-amd64)     echo "$qbuild/libanyfs-qemublk.so" ;;
                mingw32|mingw64) echo "$qbuild/libanyfs-qemublk.dll" ;;
            esac ;;
        false)
            # Static path needs the QEMU archives; libblock.a is the canary.
            echo "$qbuild/libblock.a" ;;
    esac
}

mingw_cross_file_for() {
    local target="$1"
    if [[ "$target" == "mingw32" ]]; then
        local sys="$ANYFS_PATHS_MINGW32_SYSROOT"
        local msys="$ANYFS_TOOLCHAINS_MSYS2_CROSS"
        if [[ ! -f "$sys/lib/pkgconfig/glib-2.0.pc" || ! -f "$sys/lib/libwinwrap.a" ]]; then
            echo "ERROR: no mingw32 XP overlay sysroot at $sys — run scripts/build_mingw32_sysroot.sh or scripts/fetch_sysroot.sh mingw32" >&2
            return 1
        fi
        local bin_pfx="i686-w64-mingw32-"
        if [[ -x "$msys/bin/i686-w64-mingw32-gcc" ]]; then
            bin_pfx="$msys/bin/i686-w64-mingw32-"
        fi
        local dir="$SRC_DIR/.toolchain"
        local ini="$dir/meson-cross-mingw32.ini"
        mkdir -p "$dir"
        cat > "$ini.tmp" <<EOF
[binaries]
c = '${bin_pfx}gcc'
cpp = '${bin_pfx}g++'
ar = '${bin_pfx}ar'
strip = '${bin_pfx}strip'
windres = '${bin_pfx}windres'
pkg-config = '$SCRIPT_DIR/lib/mingw32-pkg-config.sh'
exe_wrapper = 'wine'

[built-in options]
c_args = ['-I$sys/include', '-I$msys/mingw32/include']
cpp_args = ['-I$sys/include', '-I$msys/mingw32/include']
# Note: Meson puts c_link_args ahead of link_with static libs (libanyfs_core.a,
# libcurl.a) and -lkernel32 after them; anchoring plain_names.o via
# _AcquireSRWLockExclusive@4 ensures plain stdcall refs resolve to libwinwrap.a
# instead of pulling libkernel32.a's conflicting __imp__ slots.
c_link_args = ['-L$sys/lib', '-L$msys/mingw32/lib', '-Wl,--undefined=_winwrap_static_redirects', '-Wl,--undefined=_AcquireSRWLockExclusive@4', '-lwinwrap', '-ladvapi32', '-static-libgcc', '-Wl,--subsystem,console:5.01', '-Wl,--major-os-version,5', '-Wl,--minor-os-version,1']
cpp_link_args = ['-L$sys/lib', '-L$msys/mingw32/lib', '-Wl,--undefined=_winwrap_static_redirects', '-Wl,--undefined=_AcquireSRWLockExclusive@4', '-lwinwrap', '-ladvapi32', '-static-libgcc', '-Wl,--subsystem,console:5.01', '-Wl,--major-os-version,5', '-Wl,--minor-os-version,1']

[properties]
sys_root = '$msys/mingw32'

[host_machine]
system = 'windows'
cpu_family = 'x86'
cpu = 'i686'
endian = 'little'
EOF
        if ! cmp -s "$ini.tmp" "$ini" 2>/dev/null; then
            mv -f "$ini.tmp" "$ini"
        else
            rm -f "$ini.tmp"
        fi
        echo "$ini"
        return
    fi

    local template="$SCRIPT_DIR/cross-anyfs-$target.txt"
    local default_sysroot default_prefix
    default_sysroot="$(sed -n "s/^sys_root = '\\(.*\\)'\$/\\1/p" "$template")"
    default_prefix="${default_sysroot%/"$target"}"
    if [[ -z "$default_prefix" || "$ANYFS_TOOLCHAINS_MSYS2_CROSS" == "$default_prefix" ]]; then
        echo "$template"
        return
    fi
    local dir="$SRC_DIR/.toolchain"
    local ini="$dir/meson-cross-$target.ini"
    mkdir -p "$dir"
    sed "s|$default_prefix|$ANYFS_TOOLCHAINS_MSYS2_CROSS|g" "$template" > "$ini.tmp"
    mv -f "$ini.tmp" "$ini"
    echo "$ini"
}

cross_file_for() {
    case "$1" in
        linux-amd64) echo "" ;;
        mingw32)     mingw_cross_file_for mingw32 ;;
        mingw64)     mingw_cross_file_for mingw64 ;;
        macos-*)     macos_cross_file_for "$1" ;;
    esac
}

# macOS arch of a macos-* target, and the ELF LKL tree with its headers.
macos_arch_for() { echo "${1#macos-}"; }
macos_lkl_dist_for() {
    case "$1" in
        macos-arm64)  echo linux-arm64 ;;
        macos-x86_64) echo linux-amd64 ;;
    esac
}

# macos-<arch>: a meson cross file, written like the linux-amd64 native file
# (meson re-reads it on every regen, so nothing depends on our environment).
# The launchers carry the deployment target; pkg-config sees only the arch's
# sysroot. Prints the file's path.
macos_cross_file_for() {
    local target="$1" arch cpu sys f strip
    arch="$(macos_arch_for "$target")"
    strip="$(llvm_tool llvm-strip)" || return 1
    case "$arch" in arm64) cpu=aarch64 ;; x86_64) cpu=x86_64 ;; esac
    sys="$ANYFS_PATHS_MACOS_SYSROOT/$arch"
    if [[ ! -f "$sys/lib/pkgconfig/glib-2.0.pc" ]]; then
        echo "ERROR: no macOS sysroot at $sys — run scripts/build_macos_sysroot.sh --arch=$arch" >&2
        return 1
    fi
    f="$SRC_DIR/.toolchain/meson-cross-$target.ini"
    mkdir -p "$(dirname "$f")"
    cat > "$f" <<EOF
[binaries]
c = '$SCRIPT_DIR/macho/$arch-macos-cc'
cpp = '$SCRIPT_DIR/macho/$arch-macos-c++'
ar = '$SCRIPT_DIR/macho/macos-ar'
ranlib = '$SCRIPT_DIR/macho/macos-ranlib'
strip = '$strip'
pkg-config = 'pkg-config'
cmake = 'false'

[built-in options]
c_args = ['-I$sys/include']
c_link_args = ['-L$sys/lib']

[properties]
pkg_config_libdir = ['$sys/lib/pkgconfig']
needs_exe_wrapper = true

[host_machine]
system = 'darwin'
subsystem = 'macos'
kernel = 'xnu'
cpu_family = '$cpu'
cpu = '$cpu'
endian = 'little'
EOF
    echo "$f"
}

# linux-amd64 builds with zig against the static sysroot. Everything goes in a
# meson native file, not the environment: meson re-reads the file when ninja
# regenerates the build, while a PKG_CONFIG_LIBDIR from our environment would
# be gone and host .pc files would leak in. Prints the file's path.
native_file_for() {
    [[ "$1" == linux-amd64 ]] || return 0
    local sys="$ANYFS_PATHS_LINUX_SYSROOT"
    local f="$SCRIPT_DIR/../.toolchain/meson-native-linux-amd64.ini"
    if [[ ! -f "$sys/lib/pkgconfig/glib-2.0.pc" ]]; then
        echo "ERROR: no linux sysroot at $sys — run scripts/build_linux_sysroot.sh" >&2
        return 1
    fi
    mkdir -p "$(dirname "$f")"
    f="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"
    cat > "$f" <<EOF
[binaries]
c = '$SCRIPT_DIR/lib/zig-cc'
cpp = '$SCRIPT_DIR/lib/zig-c++'
cmake = 'false'

[built-in options]
c_args = ['-I$sys/include']
c_link_args = ['-L$sys/lib']

[properties]
pkg_config_libdir = ['$sys/lib/pkgconfig']
EOF
    echo "$f"
}

# Pre-built libblkid archive: build_libblkid_mingw.sh's layout for mingw, the
# static sysroot for linux-amd64 (its blkid.pc says -I…/include/blkid, but
# anyfs includes <blkid/blkid.h>). Returns the directory containing
# lib/libblkid.a + include/blkid/blkid.h when one exists, else empty (meson
# then falls back to its pkg-config probe).
blkid_root_for() {
    case "$1" in
        mingw32|mingw64)
            local d="$SRC_DIR/build-blkid-$1"
            [[ -f "$d/lib/libblkid.a" ]] && echo "$d"
            ;;
        linux-amd64)
            [[ -f "$ANYFS_PATHS_LINUX_SYSROOT/lib/libblkid.a" ]] && echo "$ANYFS_PATHS_LINUX_SYSROOT"
            ;;
        macos-*)
            local sys
            sys="$ANYFS_PATHS_MACOS_SYSROOT/$(macos_arch_for "$1")"
            [[ -f "$sys/lib/libblkid.a" ]] && echo "$sys"
            ;;
    esac
    return 0
}

# Logical component → meson target *names* (as they appear in
# `meson introspect --targets`). We resolve each name to its output
# *filename* below before passing to ninja (ninja wants the file path,
# not the meson logical name).
component_target_names() {
    local target="$1" out=()
    has_comp core   && out+=("anyfs_core")
    if has_comp server; then
        # anyfs-lspart is the discovery companion for ksmbd/nfsd
        # (the servers print "use anyfs-lspart" in their --share help
        # text), so it ships in the same component.
        out+=("anyfs-ksmbd" "anyfs-nfsd" "anyfs-lspart")
    fi
    if has_comp fuse; then
        case "$target" in
            linux-amd64|macos-*) out+=("anyfs-fuse") ;;
        esac
    fi
    printf '%s\n' "${out[@]}"
}

build_one() {
    local target="$1"
    local builddir="$SRC_DIR/$OUT_PFX-$target"
    local cross_file native_file
    cross_file="$(cross_file_for "$target")" || return 1
    native_file="$(native_file_for "$target")" || return 1

    echo
    echo "=============================================================="
    echo "  Building anyfs for $target"
    echo "  src:      $SRC_DIR"
    echo "  builddir: $builddir"
    [[ -n "$cross_file" ]] && echo "  cross:    $cross_file"
    [[ -n "$native_file" ]] && echo "  native:   $native_file"
    echo "=============================================================="

    # Sanity-check LKL is built. mingw targets link against the DLL
    # (avoids IMAGE_REL_AMD64_REL32 overflow from the static .a, and keeps
    # the executables small); linux-amd64 still links the static archive.
    local lkl_root="$SRC_DIR/lkl-$target/tools/lkl"
    local liblkl_main lkl_shared_opt lkl_dist="$target" lkl_macho=""
    case "$target" in
        linux-amd64)
            liblkl_main="$lkl_root/liblkl.a"
            lkl_shared_opt="false"
            ;;
        mingw32|mingw64)
            liblkl_main="$lkl_root/lib/liblkl.dll"
            lkl_shared_opt="true"
            ;;
        macos-*)
            lkl_dist="$(macos_lkl_dist_for "$target")"
            lkl_root="$SRC_DIR/lkl-$lkl_dist/tools/lkl"
            lkl_macho="build/macos/$(macos_arch_for "$target")"
            lkl_shared_opt="false"
            local f
            for f in "$lkl_root/include/lkl/asm/syscalls.h" "$SRC_DIR/$lkl_macho/liblkl-host.a"; do
                [[ -f "$f" ]] || {
                    echo "ERROR: $f not found. Run build_lkl.sh --targets=$lkl_dist, then" >&2
                    echo "       scripts/macho/build_kernel_dylib.sh and build_host_lib.sh --arch=$(macos_arch_for "$target")" >&2
                    return 1
                }
            done
            liblkl_main="$SRC_DIR/$lkl_macho/liblkl-kernel.dylib"
            ;;
    esac
    if [[ ! -f "$liblkl_main" ]]; then
        echo "ERROR: $liblkl_main not found." >&2
        echo "       Build LKL first: scripts/gen_lkl_config.sh + scripts/build_lkl.sh --targets=$target" >&2
        return 1
    fi

    # The kernel source tree is also required (provides tools/lkl/include/lkl.h
    # and arch/lkl/include sources that meson references at configure time).
    if [[ ! -f "$LKL_SRC/tools/lkl/include/lkl.h" ]]; then
        echo "ERROR: --lkl-src='$LKL_SRC' does not look like a Linux kernel tree" >&2
        echo "       (missing tools/lkl/include/lkl.h). Clone tavip/linux there" >&2
        echo "       or pass --lkl-src=PATH explicitly." >&2
        return 1
    fi

    # Per-target options
    local meson_opts=(
        "-Dlkl_dist=$lkl_dist"
        "-Dlkl_src=$LKL_SRC"
        "-Dlkl_shared=$lkl_shared_opt"
    )
    [[ -n "$lkl_macho" ]] && meson_opts+=("-Dlkl_macho_dir=$lkl_macho")

    # ── core: enable QEMU backend if a usable QEMU build is on disk ─
    local qbuild qartifact qshared
    qbuild="$(qemu_build_for "$target")"
    qshared="$(qemu_shared_for "$target")"
    qartifact="$(qemu_artifact_for "$target" "$qbuild")"
    if has_comp core && [[ -n "$qbuild" && -f "$qartifact" ]]; then
        meson_opts+=(
            "-Denable_qemu=true"
            "-Dqemu_root=$QEMU_ROOT"
            "-Dqemu_build=$qbuild"
            "-Dqemu_shared=$qshared"
        )
        echo "  qemu backend: ENABLED (qemu_shared=$qshared, probe=$(basename "$qartifact"))"
    else
        meson_opts+=("-Denable_qemu=false")
        if has_comp core; then
            echo "  qemu backend: SKIPPED ($([[ -z $qbuild ]] && echo 'no QEMU build configured for target' || echo "missing $qartifact"))"
        fi
    fi

    # ── core: hand-built libblkid ─────────────────────────────────
    # mingw: our own static archive from scripts/build_libblkid_mingw.sh;
    # linux-amd64: the sysroot's (see blkid_root_for).
    local blkid_root
    blkid_root="$(blkid_root_for "$target")"
    if has_comp core && [[ -n "$blkid_root" ]]; then
        meson_opts+=("-Dblkid_root=$blkid_root")
        echo "  blkid:        ENABLED ($(basename "$blkid_root"))"
    elif has_comp core; then
        case "$target" in
            mingw32|mingw64)
                echo "  blkid:        SKIPPED (run scripts/build_libblkid_mingw.sh $target first)"
                ;;
        esac
    fi

    # ── server: ksmbd-tools must be on disk ───────────────────────
    if has_comp server; then
        if [[ -d "$KSMBD_ROOT/mountd" ]]; then
            meson_opts+=(
                "-Denable_ksmbd=true"
                "-Dksmbd_tools_root=$KSMBD_ROOT"
            )
        else
            echo "  WARNING: $KSMBD_ROOT/mountd not found — server target disabled."
            meson_opts+=("-Denable_ksmbd=false")
        fi
    else
        meson_opts+=("-Denable_ksmbd=false")
    fi

    # ── fuse: Linux→fuse3 only (WinFSP removed) ────────────────────
    if has_comp fuse; then
        case "$target" in
            linux-amd64)
                if PKG_CONFIG_LIBDIR="$ANYFS_PATHS_LINUX_SYSROOT/lib/pkgconfig" \
                   pkg-config --exists fuse3 2>/dev/null; then
                    meson_opts+=("-Denable_fuse=true")
                else
                    echo "  WARNING: fuse3 pkg-config not found — fuse target disabled."
                    meson_opts+=("-Denable_fuse=false")
                fi
                ;;
            mingw32|mingw64)
                meson_opts+=("-Denable_fuse=false")
                ;;
            macos-*)
                # macFUSE's libfuse3 (link stub + headers), from
                # build_macos_sysroot.sh --only=macfuse; see docs/macos.md.
                if [[ -f "$ANYFS_PATHS_MACOS_SYSROOT/$(macos_arch_for "$target")/lib/pkgconfig/fuse3.pc" ]]; then
                    meson_opts+=("-Denable_fuse=true")
                else
                    echo "  fuse:         SKIPPED (run build_macos_sysroot.sh --arch=$(macos_arch_for "$target") --only=macfuse)"
                    meson_opts+=("-Denable_fuse=false")
                fi
                ;;
        esac
    else
        meson_opts+=("-Denable_fuse=false")
    fi

    # Cross-file argument (after options so meson sees it as a separate arg list)
    local setup_extra=()
    [[ -n "$cross_file" ]] && setup_extra+=(--cross-file "$cross_file")
    [[ -n "$native_file" ]] && setup_extra+=(--native-file "$native_file")

    # Configure (fresh or reconfigure)
    if [[ $RECONFIGURE -eq 1 ]]; then
        rm -rf "$builddir"
    fi
    # A build dir configured with another compiler or cross file (e.g. old
    # host-gcc layout or old cross-anyfs-mingw32.txt) can't switch in place.
    if [[ -n "$native_file" && -f "$builddir/meson-private/cmd_line.txt" ]] \
       && ! grep -qF "$native_file" "$builddir/meson-private/cmd_line.txt"; then
        echo "  $builddir was configured without $native_file — recreating"
        rm -rf "$builddir"
    fi
    if [[ -n "$cross_file" && -f "$builddir/meson-private/cmd_line.txt" ]] \
       && ! grep -qF "$cross_file" "$builddir/meson-private/cmd_line.txt"; then
        echo "  $builddir was configured without $cross_file — recreating"
        rm -rf "$builddir"
    fi
    if [[ ! -f "$builddir/build.ninja" ]]; then
        rm -rf "$builddir"
        ( cd "$SRC_DIR" && meson setup "$builddir" \
              "${setup_extra[@]}" "${meson_opts[@]}" )
    else
        ( cd "$SRC_DIR" && meson configure "$builddir" \
              "${meson_opts[@]}" )
        # meson configure only records the options; regenerate now, or the
        # introspection below still describes the old build graph and a
        # target the new options enable (e.g. anyfs-fuse) is skipped.
        ( cd "$builddir" && ninja build.ninja )
    fi

    # Build only the components we care about.
    mapfile -t want_names < <(component_target_names "$target")
    if [[ ${#want_names[@]} -eq 0 ]]; then
        echo "  (nothing to build for selected components)"
        return 0
    fi

    # Resolve each component name to its output filename(s) via
    # `meson introspect --targets`. Drop names that meson didn't
    # materialize for this configuration.
    local introspect_json
    introspect_json="$(meson introspect --targets "$builddir")"

    local ninja_paths=()
    local out_files=()
    for nm in "${want_names[@]}"; do
        local fns
        fns="$(printf '%s' "$introspect_json" | python3 -c '
import json, sys
name = sys.argv[1]
data = json.load(sys.stdin)
for t in data:
    if t["name"] == name:
        for f in t["filename"]:
            print(f)
        break
' "$nm")"
        if [[ -z "$fns" ]]; then
            echo "  note: meson target '$nm' not in build graph for this config, skipping"
            continue
        fi
        while IFS= read -r f; do
            # Convert absolute path to relative-to-builddir for ninja.
            local rel="${f#$builddir/}"
            ninja_paths+=("$rel")
            out_files+=("$f")
        done <<< "$fns"
    done

    if [[ ${#ninja_paths[@]} -eq 0 ]]; then
        echo "  ERROR: nothing to build (none of the requested components materialized)" >&2
        return 1
    fi

    echo "  ninja targets: ${ninja_paths[*]}"
    if ! ( cd "$builddir" && ninja -j"$JOBS" "${ninja_paths[@]}" ); then
        echo "  ERROR: ninja failed for $target" >&2
        return 1
    fi

    # ── Stage everything (exes + runtime DLLs) into <builddir>/bin/ ──
    stage_bin "$target" "$builddir" "$lkl_root" "$qbuild" "${out_files[@]}"

    if [[ "$target" == mingw32 ]]; then
        "$SCRIPT_DIR/check_winxp_abi.sh" "$builddir/bin" || return 1
    fi

    echo
    echo "Outputs for $target (in $builddir/bin/):"
    ls -lh "$builddir/bin/" 2>/dev/null
}

# Discover the host sysroot(s) a given mingw target installs DLLs into.
# Returns colon-separated search roots (searched in order) or empty string for
# linux-amd64. On mingw32 the XP overlay sysroot takes precedence over MSYS2.
mingw_sysroot_for() {
    case "$1" in
        mingw32) echo "$ANYFS_PATHS_MINGW32_SYSROOT:$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32" ;;
        mingw64) echo "$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw64" ;;
        *) echo "" ;;
    esac
}

# Pick the right objdump for inspecting PE imports.
objdump_for() {
    local tool=""
    case "$1" in
        mingw32) tool="i686-w64-mingw32-objdump" ;;
        mingw64) tool="x86_64-w64-mingw32-objdump" ;;
        *) echo ""; return ;;
    esac
    if [[ -x "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/$tool" ]]; then
        echo "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/$tool"
    else
        echo "$tool"
    fi
}

# Find a runtime DLL named $name in one or more colon-separated sysroot dirs.
# Returns absolute path or empty string.
find_sysroot_dll() {
    local name="$1" sysroots="$2"
    local root p
    local -a roots=()
    IFS=':' read -ra roots <<< "$sysroots"
    for root in "${roots[@]}"; do
        [[ -n "$root" ]] || continue
        p="$root/bin/$name"
        [[ -f "$p" ]] && { echo "$p"; return; }
        # Some DLLs (libwinpthread, libgcc_s, libstdc++) live alongside the
        # toolchain in lib/ when GCC is the supplier.
        p="$root/lib/$name"
        [[ -f "$p" ]] && { echo "$p"; return; }
    done
    echo ""
}

# Walk a PE's import table and symlink every non-system DLL it imports
# (transitively) from the msys2-cross sysroot into $bin_dir.
stage_pe_imports() {
    local exe="$1" bin_dir="$2" sysroot="$3" objdump="$4"
    local -A seen=()
    local queue=("$exe")
    while [[ ${#queue[@]} -gt 0 ]]; do
        local cur="${queue[0]}"
        queue=("${queue[@]:1}")
        # PE "DLL Name:" entries are exactly the names the loader looks up.
        local imports
        imports=$("$objdump" -p "$cur" 2>/dev/null \
                  | awk '/DLL Name:/ {print $3}')
        local d
        while IFS= read -r d; do
            [[ -z "$d" ]] && continue
            # Skip Windows system DLLs and anything already staged.
            case "${d,,}" in
                kernel32.dll|user32.dll|gdi32.dll|advapi32.dll|ws2_32.dll|\
                iphlpapi.dll|msvcrt.dll|ole32.dll|oleaut32.dll|comdlg32.dll|\
                shell32.dll|comctl32.dll|winspool.drv|uuid.dll|crypt32.dll|\
                userenv.dll|secur32.dll|bcrypt.dll|netapi32.dll|version.dll|\
                shlwapi.dll|dnsapi.dll|psapi.dll|imm32.dll|winmm.dll|\
                rpcrt4.dll|api-ms-win-*|ext-ms-*|ntdll.dll|dbghelp.dll|\
                msimg32.dll|dwmapi.dll|dwrite.dll|usp10.dll|uxtheme.dll|\
                hid.dll|setupapi.dll|cfgmgr32.dll|powrprof.dll)
                    continue ;;
            esac
            [[ -n "${seen[$d]:-}" ]] && continue
            seen[$d]=1
            local src
            src="$(find_sysroot_dll "$d" "$sysroot")"
            if [[ -z "$src" ]]; then
                # Not in msys2-cross — could be the LKL DLL itself (already
                # staged separately) or a user-supplied DLL like WinFSP.
                if [[ ! -f "$bin_dir/$d" ]]; then
                    echo "    note: $d not in $sysroot — caller must supply"
                fi
                continue
            fi
            ln -sfn "$src" "$bin_dir/$d"
            queue+=("$src")
        done <<< "$imports"
    done
}

# Copy/symlink built artifacts + their runtime DLL closure into bin/.
stage_bin() {
    local target="$1" builddir="$2" lkl_root="$3" qbuild="$4"
    shift 4
    local out_files=("$@")
    local bin_dir="$builddir/bin"
    rm -rf "$bin_dir"
    mkdir -p "$bin_dir"

    # Absolutize qbuild for the symlink farm. -Dqemu_build is kept relative
    # (meson's include_directories rejects an absolute path into the source
    # tree), but the bin/ symlinks must point at an absolute target: a
    # relative target (e.g. deps/qemu/build-anyfs-mingw64) resolves against
    # bin/ and dangles, so package_*.sh's `cp -L` silently drops the DLL.
    if [[ -n "$qbuild" && "$qbuild" != /* && -d "$SRC_DIR/$qbuild" ]]; then
        qbuild="$(cd "$SRC_DIR/$qbuild" && pwd)"
    fi

    # All built executables / libraries.
    for f in "${out_files[@]}"; do
        [[ -f "$f" ]] || continue
        ln -sfn "$f" "$bin_dir/$(basename "$f")"
    done

    # macOS: the executables find liblkl-kernel.dylib next to themselves
    # (LC_RPATH @loader_path); everything else is linked statically.
    if [[ "$target" == macos-* ]]; then
        ln -sfn "$SRC_DIR/build/macos/$(macos_arch_for "$target")/liblkl-kernel.dylib" \
            "$bin_dir/liblkl-kernel.dylib"
    fi

    # For mingw targets, also stage liblkl.dll + transitive DLL closure.
    if [[ "$target" == mingw* ]]; then
        local lkl_dll="$lkl_root/lib/liblkl.dll"
        if [[ -f "$lkl_dll" ]]; then
            ln -sfn "$lkl_dll" "$bin_dir/liblkl.dll"
        fi
        # QEMU block backend DLL, when this target was built with --enable_qemu.
        # The .exes import libanyfs-qemublk.dll directly; stage it from the
        # QEMU build dir so stage_pe_imports can chase its DLL closure.
        if [[ -n "$qbuild" && -f "$qbuild/libanyfs-qemublk.dll" ]]; then
            ln -sfn "$qbuild/libanyfs-qemublk.dll" "$bin_dir/libanyfs-qemublk.dll"
        fi
        local sysroot objdump
        sysroot="$(mingw_sysroot_for "$target")"
        objdump="$(objdump_for "$target")"
        if [[ -n "$sysroot" && -n "$objdump" ]]; then
            # Walk imports for every .exe AND for the staged DLLs that
            # weren't sourced from the sysroot — libanyfs-qemublk.dll and
            # liblkl.dll have their own non-system import chains.
            local probe
            for probe in "$bin_dir"/*.exe "$bin_dir/libanyfs-qemublk.dll" \
                         "$bin_dir/liblkl.dll"; do
                [[ -f "$probe" ]] || continue
                stage_pe_imports "$probe" "$bin_dir" "$sysroot" "$objdump"
            done
        fi
    fi
}

# Validate targets up front
for T in "${TARGETS_ARR[@]}"; do
    case "$T" in
        linux-amd64|mingw32|mingw64|macos-arm64|macos-x86_64) ;;
        *) echo "Unknown target: $T" >&2; exit 1 ;;
    esac
done
# Validate components
for C in "${COMPONENTS_ARR[@]}"; do
    case "$C" in
        core|server|fuse) ;;
        *) echo "Unknown component: $C" >&2; exit 1 ;;
    esac
done

FAILED=()
for T in "${TARGETS_ARR[@]}"; do
    if ! build_one "$T"; then
        FAILED+=("$T")
    fi
done

echo
if [[ ${#FAILED[@]} -eq 0 ]]; then
    echo "=== anyfs build complete for: ${TARGETS_ARR[*]} ==="
else
    echo "=== anyfs build FAILED for: ${FAILED[*]} ==="
    exit 1
fi
