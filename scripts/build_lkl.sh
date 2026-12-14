#!/bin/bash
# Build LKL (tools/lkl) for one or more pre-configured out-of-tree build dirs.
#
# Usage: ./build_lkl.sh [OPTIONS]
#
# Options:
#   --linux=DIR         Kernel source tree (default: from build.config.toml; linux_src or deps/linux)
#   --out=DIR           Parent dir containing lkl-<target>/ build trees
#                       (default: repo root)
#   --targets=LIST      Comma-separated subset of:
#                         linux-amd64,linux-arm64,mingw32,mingw64
#                       (default: linux-amd64,mingw32,mingw64)
#   --clean             Run `make clean` in each target before building
#   --cc=CMD            C compiler override passed to make as CC= (wins over
#                       the per-target default, including linux-amd64's
#                       gcc/zig dispatcher)
#   --sccache           Compile through sccache (and its dist farm), wired the
#                       way each target needs; see cc_for. For linux-amd64
#                       both halves: kernel gcc via lib/lkl-linux-cc.sh, zig
#                       via ANYFS_ZIG_SCCACHE.
#   -j N                Parallelism (default: nproc)
#
# Expects each lkl-<target>/ to already contain a .config and (for mingw
# targets) tools/lkl/Makefile.conf + include/lkl_autoconf.h. Generate them
# with the companion script: gen_lkl_config.sh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"

# LINUX_DIR / OUT_PARENT: CLI --linux= / --out= win; config.sh provides defaults.
LINUX_DIR="${LINUX_DIR:-$ANYFS_PATHS_LINUX_SRC}"
OUT_PARENT="${OUT_PARENT:-$(cd "$(dirname "$0")/.." && pwd)}"
TARGETS_REQ=""
DO_CLEAN=0
JOBS="$(nproc)"

# Fixed kbuild identity: utsversion.h and compile.h otherwise carry the
# build time, user and host, so every build recompiled init/version.o and
# relinked vmlinux (three kallsyms passes) even when nothing changed. A
# caller's own values win.
export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-1970-01-01 00:00:00 UTC}"
export KBUILD_BUILD_VERSION="${KBUILD_BUILD_VERSION:-1}"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-anyfs}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-anyfs}"
CC_OVERRIDE=""
USE_SCCACHE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --linux=*)   LINUX_DIR="${1#--linux=}"; shift ;;
        --linux)     LINUX_DIR="$2"; shift 2 ;;
        --out=*)     OUT_PARENT="${1#--out=}"; shift ;;
        --out)       OUT_PARENT="$2"; shift 2 ;;
        --targets=*) TARGETS_REQ="${1#--targets=}"; shift ;;
        --targets)   TARGETS_REQ="$2"; shift 2 ;;
        --clean)     DO_CLEAN=1; shift ;;
        --cc=*)      CC_OVERRIDE="${1#--cc=}"; shift ;;
        --cc)        CC_OVERRIDE="$2"; shift 2 ;;
        --sccache)   USE_SCCACHE=1; shift ;;
        -j)          JOBS="$2"; shift 2 ;;
        -j*)         JOBS="${1#-j}"; shift ;;
        -h|--help)
            awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

TARGETS_REQ="${TARGETS_REQ:-linux-amd64,mingw32,mingw64}"

if [[ ! -d "$LINUX_DIR/tools/lkl" ]]; then
    echo "Error: $LINUX_DIR/tools/lkl not found. Is --linux=$LINUX_DIR correct?" >&2
    exit 1
fi

cross_for() {
    case "$1" in
        linux-amd64) echo "" ;;
        linux-arm64) echo "aarch64-linux-gnu-" ;;
        mingw32)     echo "i686-w64-mingw32-" ;;
        mingw64)     echo "x86_64-w64-mingw32-" ;;
        *) echo "Unknown target: $1" >&2; return 1 ;;
    esac
}

# CC for target $1 (cross prefix $2). linux-amd64 always goes through
# lib/lkl-linux-cc.sh: the kernel half on the host gcc, tools/lkl on zig at
# the glibc floor. With --sccache the compilers go to sccache by absolute
# path, so sccache hashes and ships the real toolchain. mingw64 has two
# compilers (the tools/lkl/bin shim sends kernel code to cygwin-gcc), so it
# goes through lib/lkl-mingw-cc.sh; mingw32 has no shim (ILP32 long is
# pointer-sized) and uses its gcc directly. Prints nothing when the target
# keeps make's default CC.
cc_for() {
    local name="$1" cross="$2" cc scc=""
    if [[ "$name" == linux-amd64 ]]; then
        cc="$(command -v gcc)" || { echo "Error: gcc not on PATH" >&2; return 1; }
        [[ $USE_SCCACHE -eq 1 ]] && scc=" --sccache"
        echo "$SCRIPT_DIR/lib/lkl-linux-cc.sh$scc $cc $SCRIPT_DIR/lib/zig-cc"
        return
    fi
    [[ $USE_SCCACHE -eq 1 ]] || return 0
    if [[ "$name" == mingw64 ]]; then
        cc="$(command -v x86_64-pc-cygwin-gcc)" \
            || { echo "Error: x86_64-pc-cygwin-gcc not on PATH" >&2; return 1; }
        # The launcher passes the assembler's directory to cygwin-gcc as -B;
        # see lib/lkl-mingw-cc.sh for why a dist worker needs it.
        local as
        as="$("$cc" -print-prog-name=as)"
        [[ "$as" == /* && -x "$as" ]] \
            || { echo "Error: x86_64-pc-cygwin-gcc has no assembler ($as)" >&2; return 1; }
        echo "$SCRIPT_DIR/lib/lkl-mingw-cc.sh $cc $(realpath "$(dirname "$as")") ${cross}gcc"
        return
    fi
    cc="$(command -v "${cross}gcc")" \
        || { echo "Error: ${cross}gcc not on PATH" >&2; return 1; }
    echo "sccache $cc"
}

build_one() {
    local NAME="$1"
    local CROSS="$2"
    local OUT="$OUT_PARENT/lkl-$NAME"

    if [[ ! -f "$OUT/.config" ]]; then
        echo "Error: $OUT/.config not found. Run gen_lkl_config.sh first." >&2
        return 1
    fi

    echo
    echo "=============================================================="
    echo "  Building lkl-$NAME (CROSS=${CROSS:-<native>})"
    echo "  OUT: $OUT"
    echo "=============================================================="

    local cross_arg=()
    [[ -n "$CROSS" ]] && cross_arg=(CROSS_COMPILE="$CROSS")

    local cc_arg=() scc
    scc="$(cc_for "$NAME" "$CROSS")" || return 1
    [[ -n "$scc" ]] && cc_arg=(CC="$scc")
    [[ -n "$CC_OVERRIDE" ]] && cc_arg=(CC="$CC_OVERRIDE")
    [[ ${#cc_arg[@]} -gt 0 ]] && echo "  ${cc_arg[0]}"

    # linux-arm64 is also the kernel for macOS on Apple Silicon, converted by
    # scripts/macho/build_kernel_dylib.sh. Darwin reserves x18 and may clear
    # it at any time, and GCC's outline atomics need getauxval(), which macOS
    # lacks. Both flags are harmless on Linux. An exported KCFLAGS is kept and
    # the required flags come last, so they win.
    local kcflags_arg=()
    [[ "$NAME" == linux-arm64 ]] && kcflags_arg=(KCFLAGS="${KCFLAGS:+$KCFLAGS }-ffixed-x18 -mno-outline-atomics")
    # linux-amd64: pin the kernel half to the x86-64 baseline. GitHub's
    # ubuntu-26.04 images build gcc for amd64v3, which predefines __AVX2__;
    # LKL's zstd then includes <immintrin.h> under -nostdinc and fails, and
    # the rest would silently need AVX2. KCFLAGS comes last in kbuild, so it
    # wins over the compiler default. (The zig half pins its CPU by -target.)
    [[ "$NAME" == linux-amd64 ]] && kcflags_arg=(KCFLAGS="${KCFLAGS:+$KCFLAGS }-march=x86-64 -mtune=generic")

    # lkl-linux-cc.sh routes on sub_make_done; a value inherited from an
    # outer kernel build would send tools/lkl to gcc.
    unset sub_make_done
    [[ $USE_SCCACHE -eq 1 ]] && export ANYFS_ZIG_SCCACHE=1

    # OUTPUT must go through the environment, not as a make CLI arg — the
    # tools/lkl Makefile rewrites OUTPUT to "$OUTPUT/tools/lkl/", and a CLI
    # assignment would defeat that rewrite (GNU make precedence).
    if [[ $DO_CLEAN -eq 1 ]]; then
        OUTPUT="$OUT" make -C "$LINUX_DIR/tools/lkl" \
             ARCH=lkl "${cross_arg[@]}" "${cc_arg[@]}" clean || true
    fi

    # Ensure ANYFS_TOOLCHAINS_MSYS2_CROSS/bin wins on PATH for mingw targets
    # (supports isolated local toolchains without mutating the default prefix).
    local mingw_path_env=()
    if [[ "$NAME" == mingw* && -d "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin" ]]; then
        mingw_path_env=(PATH="$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin:$PATH")
    fi

    # Upstream tools/lkl/lib/Build compiles virtio_net_wintap.o only under
    # LKL_HOST_CONFIG_NT64, whereas tools/lkl/include/lkl.h declares
    # lkl_netdev_wintap_create under LKL_HOST_CONFIG_NT, breaking tests/net-test.exe
    # on mingw32. Build liblkl.a via make and link liblkl.dll directly below so
    # Windows XP SP3 link flags (libwinwrap.a + Subsystem 5.01) never leak into
    # recursive kbuild.
    local make_targets=()
    if [[ "$NAME" == mingw32 ]]; then
        if [[ ! -f "$ANYFS_PATHS_MINGW32_SYSROOT/lib/libwinwrap.a" ]]; then
            echo "Error: mingw32 XP overlay sysroot missing at $ANYFS_PATHS_MINGW32_SYSROOT (lib/libwinwrap.a not found)." >&2
            echo "       Run scripts/fetch_sysroot.sh mingw32 or scripts/build_mingw32_sysroot.sh first." >&2
            return 1
        fi
        make_targets=("$OUT/tools/lkl/liblkl.a")
    fi

    # tools/lkl compiles userspace objects without fixdep, so its .*.o.cmd
    # files record raw absolute compiler header paths with no phony rules.
    # After a toolchain upgrade (e.g. zig-0.16.0 -> zig-0.17.1 in a restored
    # CI cache), make aborts with "No rule to make target '<old-header>'".
    # Prune any stale userspace .o.cmd/.d/.o while preserving the kernel build
    # (vmlinux and tools/lkl/lib/lkl.o).
    if [[ -d "$OUT/tools/lkl" ]]; then
        python3 - "$OUT/tools/lkl" <<'PY'
import os
import re
import sys

root = os.path.abspath(sys.argv[1])
abs_path_re = re.compile(r"(?:^|\s)(/[^\s\\]+)")
stale = []

for dirpath, _, filenames in os.walk(root):
    for fn in filenames:
        if not (fn.startswith(".") and fn.endswith(".o.cmd")):
            continue
        p = os.path.join(dirpath, fn)
        with open(p, "r", encoding="utf-8", errors="ignore") as f:
            dep_lines = []
            for line in f:
                if line.startswith("cmd_"):
                    break
                if line.startswith("#"):
                    continue
                dep_lines.append(line)
        dep_block = "".join(dep_lines)
        colon = dep_block.find(": ")
        if colon < 0:
            continue
        prereqs = dep_block[colon + 2:]
        for m in abs_path_re.finditer(prereqs):
            cand = os.path.normpath(m.group(1))
            if cand == root or cand.startswith(root + os.sep):
                continue
            if not os.path.exists(cand):
                stale.append((dirpath, fn))
                break

for dirpath, fn in stale:
    obj = fn[1:-4]  # ".foo.o.cmd" -> "foo.o"
    for name in (fn, f".{obj}.d", obj):
        if name == "lkl.o":
            continue
        target = os.path.join(dirpath, name)
        if os.path.exists(target):
            os.remove(target)

if stale:
    print(f"  pruned {len(stale)} stale tools/lkl .o.cmd file(s) with missing header paths")
PY
    fi

    # build_one runs as `if ! build_one …`, where bash suspends `set -e`:
    # without the explicit return a failed make still reports success.
    env "${mingw_path_env[@]}" OUTPUT="$OUT" make -C "$LINUX_DIR/tools/lkl" -j"$JOBS" \
         ARCH=lkl "${cross_arg[@]}" "${cc_arg[@]}" "${kcflags_arg[@]}" \
         "${make_targets[@]}" || return 1

    if [[ "$NAME" == mingw32 ]]; then
        local lkl_dll="$OUT/tools/lkl/lib/liblkl.dll"
        local winwrap_a="$ANYFS_PATHS_MINGW32_SYSROOT/lib/libwinwrap.a"
        local lkl_cc="${CROSS}gcc"
        [[ -x "$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/${CROSS}gcc" ]] \
            && lkl_cc="$ANYFS_TOOLCHAINS_MSYS2_CROSS/bin/${CROSS}gcc"
        if [[ ! -f "$lkl_dll" || "$OUT/tools/lkl/liblkl.a" -nt "$lkl_dll" || "$winwrap_a" -nt "$lkl_dll" ]] \
           || ! "$SCRIPT_DIR/check_winxp_abi.sh" "$lkl_dll" >/dev/null 2>&1; then
            echo "  LINK $lkl_dll (Windows XP SP3 + libwinwrap.a)"
            mkdir -p "$(dirname "$lkl_dll")"
            "$lkl_cc" -shared -static-libgcc \
                -Wl,--subsystem,windows:5.01 \
                -Wl,--major-os-version,5 -Wl,--minor-os-version,1 \
                -o "$lkl_dll" \
                "$OUT/tools/lkl/lib/liblkl-in.o" "$OUT/tools/lkl/lib/lkl.o" \
                -L"$ANYFS_PATHS_MINGW32_SYSROOT/lib" \
                -Wl,--undefined=_winwrap_static_redirects -lwinwrap \
                -ladvapi32 -lws2_32 -liphlpapi || return 1
        fi
        "$SCRIPT_DIR/check_winxp_abi.sh" "$lkl_dll" || return 1
    fi

    echo
    echo "Output for lkl-$NAME:"
    ls -lh "$OUT/tools/lkl/liblkl.a" \
           "$OUT/tools/lkl/lib/liblkl."* 2>/dev/null || true
}

IFS=',' read -ra TARGETS_ARR <<< "$TARGETS_REQ"

# Validate target names up front
for T in "${TARGETS_ARR[@]}"; do
    cross_for "$T" >/dev/null
done

FAILED=()
for T in "${TARGETS_ARR[@]}"; do
    if ! build_one "$T" "$(cross_for "$T")"; then
        FAILED+=("$T")
    fi
done

echo
if [[ ${#FAILED[@]} -eq 0 ]]; then
    echo "=== Build complete for: ${TARGETS_ARR[*]} ==="
else
    echo "=== Build FAILED for: ${FAILED[*]} ==="
    echo "=== Succeeded:        $(comm -23 <(printf '%s\n' "${TARGETS_ARR[@]}" | sort) <(printf '%s\n' "${FAILED[@]}" | sort) | tr '\n' ' ')==="
    exit 1
fi
