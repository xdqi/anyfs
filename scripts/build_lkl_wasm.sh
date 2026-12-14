#!/bin/bash
# Build LKL for the WebAssembly target (browser disk viewer).
#
# Usage: ./build_lkl_wasm.sh [OPTIONS]
#
# Options:
#   --linux=DIR   Kernel source tree (default: linux_src from build.config.toml; falls back to deps/linux)
#   --out=DIR     Parent dir containing lkl-wasm/ (default: repo root)
#   --emsdk=DIR   emsdk install root (default: toolchains.emsdk from build.config.toml)
#   --clean       Run `make clean` before building
#   -j N          Parallelism (default: nproc)
#
# Expects lkl-wasm/ to already have a .config + tools/lkl/Makefile.conf +
# include/lkl_autoconf.h. Generate them with gen_lkl_config_wasm.sh.
#
# Toolchain dispatch:
#   - CC=emcc / AR=emar (Emscripten wraps clang and wasm-ld with the right
#     target/sysroot/libc-stubs)
#   - LD=emcc, since the kernel uses partial linking ($(LD) -r vmlinux); emcc
#     forwards -r to wasm-ld and keeps the output in wasm format
#   - No CROSS_COMPILE (it would prefix the tool names, defeating emcc/emar)
set -e -o pipefail

# shellcheck source=lib/config.sh
source "$(dirname "$0")/lib/config.sh"

# CLI --linux=/--out=/--emsdk= win; config.sh provides the defaults.
LINUX_DIR="${LINUX_DIR:-$ANYFS_PATHS_LINUX_SRC}"
OUT_PARENT="${OUT_PARENT:-$(cd "$(dirname "$0")/.." && pwd)}"
EMSDK_DIR="${EMSDK_DIR:-$ANYFS_TOOLCHAINS_EMSDK}"
DO_CLEAN=0
JOBS="$(nproc)"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --linux=*) LINUX_DIR="${1#--linux=}"; shift ;;
        --linux)   LINUX_DIR="$2"; shift 2 ;;
        --out=*)   OUT_PARENT="${1#--out=}"; shift ;;
        --out)     OUT_PARENT="$2"; shift 2 ;;
        --emsdk=*) EMSDK_DIR="${1#--emsdk=}"; shift ;;
        --emsdk)   EMSDK_DIR="$2"; shift 2 ;;
        --clean)   DO_CLEAN=1; shift ;;
        -j)        JOBS="$2"; shift 2 ;;
        -j*)       JOBS="${1#-j}"; shift ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

OUT="$OUT_PARENT/lkl-wasm"
if [[ ! -f "$OUT/.config" ]]; then
    echo "Error: $OUT/.config not found. Run gen_lkl_config_wasm.sh first." >&2
    exit 1
fi
if [[ ! -d "$LINUX_DIR/tools/lkl" ]]; then
    echo "Error: $LINUX_DIR/tools/lkl not found. Is --linux=$LINUX_DIR correct?" >&2
    exit 1
fi

# Post-processing tools vendored in scripts/lkl-wasm-tools/. Check early so a
# missing tool fails BEFORE any kernel compile rather than after liblkl.a is
# built, which would leave a half-processed archive that crashes at boot.
# APPLY_LDS/PREFIXER env vars override the vendored copies.
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS_DIR="$REPO_ROOT/scripts/lkl-wasm-tools"
APPLY_LDS="${APPLY_LDS:-$TOOLS_DIR/wasm_apply_lds.py}"
PREFIXER="${PREFIXER:-$TOOLS_DIR/wasm_prefix_kernel_symbols.py}"
for tool in "$APPLY_LDS" "$PREFIXER"; do
    if [[ ! -f "$tool" ]]; then
        echo "Error: required post-processing tool not found: $tool" >&2
        echo "Skipping it would produce a liblkl.a that crashes at boot." >&2
        exit 1
    fi
done

# Activate emsdk environment so emcc/emar resolve from $PATH.
# shellcheck disable=SC1091
source "$EMSDK_DIR/emsdk_env.sh" >/dev/null 2>&1

echo "=============================================================="
echo "  Building lkl-wasm"
echo "  OUT:   $OUT"
echo "  EMSDK: $EMSDK_DIR"
echo "=============================================================="

# The kernel detects CC as clang (emcc reports "Emscripten gcc/clang-like
# replacement") and pulls in scripts/Makefile.clang, which needs
# CLANG_TARGET_FLAGS_$(SRCARCH). Provide it via env so we don't have to edit
# the kernel tree.
export CLANG_TARGET_FLAGS_lkl="wasm32-unknown-emscripten"

# Fixed kbuild identity: utsversion.h and compile.h otherwise carry the
# build time, user and host, so every build recompiled init/version.o and
# relinked vmlinux (three kallsyms passes) even when nothing changed. A
# caller's own values win.
export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-1970-01-01 00:00:00 UTC}"
export KBUILD_BUILD_VERSION="${KBUILD_BUILD_VERSION:-1}"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-anyfs}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-anyfs}"

# wasm-ld wrapper:
#   1. -print-output-format: tools/lkl/Makefile.autoconf probes this to detect
#      NT_HOSTS / POSIX_HOSTS / KASAN_HOSTS; short-circuit with `wasm32`.
#   2. --start-group/--end-group: LLD already does iterative archive resolution
#      and rejects these flags. Strip them.
#   3. Empty .vmlinux.export.o: scripts/Makefile.modpost touches a 0-byte file
#      for non-ELF targets; wasm-ld rejects 0-byte inputs. Drop it.
#   4. --script=*.lds / -T *.lds: stock emsdk wasm-ld does not speak GNU-ld
#      SECTIONS{}. Strip the flag, link with stock emsdk wasm-ld -r, then run
#      scripts/lkl-wasm-tools/wasm_apply_lds.py to merge output sections into
#      contiguous DATA segments, drop /DISCARD/, and bind every linker-script
#      bracket symbol and alias (including jiffies = jiffies_64) as
#      segment-relative DATA symbols.
LD_WRAPPER="$OUT/wasm-ld-wrapper"
mkdir -p "$OUT"
cat > "$LD_WRAPPER" <<EOF
#!/bin/bash
set -e
lds_script=""
out_file=""
filtered=()
while [ \$# -gt 0 ]; do
    arg="\$1"
    shift
    case "\$arg" in
        -print-output-format) echo wasm32; exit 0 ;;
        --start-group|--end-group) continue ;;
        *.vmlinux.export.o|*/.vmlinux.export.o)
            [ -s "\$arg" ] || continue
            filtered+=("\$arg") ;;
        --script=*.lds)
            lds_script="\${arg#--script=}" ;;
        -T)
            lds_script="\$1"; shift ;;
        -T*.lds)
            lds_script="\${arg#-T}" ;;
        -o)
            out_file="\$1"
            filtered+=(-o "\$1")
            shift ;;
        -o*)
            out_file="\${arg#-o}"
            filtered+=("\$arg") ;;
        *)
            filtered+=("\$arg") ;;
    esac
done
"${EMSDK_DIR}/upstream/bin/wasm-ld" "\${filtered[@]}"
if [ -n "\$lds_script" ]; then
    if [ -z "\$out_file" ]; then
        echo "wasm-ld-wrapper: --script=\$lds_script given without -o" >&2
        exit 1
    fi
    python3 "$APPLY_LDS" --lds "\$lds_script" "\$out_file" "\$out_file.lds.tmp"
    mv "\$out_file.lds.tmp" "\$out_file"
fi
EOF
chmod +x "$LD_WRAPPER"

# OBJCOPY wrapper. llvm-objcopy on wasm only supports section dumping,
# removal, and addition. scripts/Makefile.vmlinux's `strip_relocs` step
# invokes objcopy twice, with the second call passing
# `-w --strip-unneeded-symbol=...` which llvm-objcopy rejects on wasm. We
# intercept that exact shape (single input that's already the output, with
# --strip-unneeded-symbol present) and make it a no-op. arch/lkl's own
# --dump-section syscall_defs call goes to llvm-objcopy.
OBJCOPY_WRAPPER="$OUT/llvm-objcopy-wrapper"
cat > "$OBJCOPY_WRAPPER" <<'EOF'
#!/bin/sh
# scripts/Makefile.vmlinux's cmd_strip_relocs hits llvm-objcopy with two
# invocations that wasm objects don't support:
#   1. --set-section-flags X=noload  vmlinux.unstripped vmlinux  (in→out copy)
#   2. --remove-section=X -w --strip-unneeded-symbol=...  vmlinux  (in-place)
# Keep the LKL syscall definition extraction intact.
skip_kind=
prev=
for arg in "$@"; do
    case "$arg" in
        --set-section-flags=*=noload) skip_kind=copy ;;
        --strip-unneeded-symbol=*)    skip_kind=inplace ;;
    esac
    if [ "$prev" = "--set-section-flags" ]; then
        case "$arg" in *=noload) skip_kind=copy ;; esac
    fi
    prev="$arg"
done
if [ -n "$skip_kind" ]; then
    case "$skip_kind" in
        copy)
            # Last two non-flag args are input, output.
            files=
            for arg in "$@"; do
                case "$arg" in
                    -*|*=*) ;;
                    *) files="$files $arg" ;;
                esac
            done
            # shellcheck disable=SC2086
            set -- $files
            cp "$1" "$2"
            ;;
        inplace) : ;;
    esac
    exit 0
fi
EOF
echo "exec \"${EMSDK_DIR}/upstream/bin/llvm-objcopy\" \"\$@\"" >> "$OBJCOPY_WRAPPER"
chmod +x "$OBJCOPY_WRAPPER"

# Tools — emcc/emar are python wrappers that call the right clang/lld/llvm-ar
# under emsdk/upstream/bin with the wasm32-emscripten target baked in.
TOOLS=(
    CC="emcc"
    LD="$LD_WRAPPER"
    AR="emar"
    HOSTCC="cc"
    HOSTCXX="c++"
    HOSTLD="ld"
    HOSTAR="ar"
    NM="${EMSDK_DIR}/upstream/bin/llvm-nm"
    OBJCOPY="$OBJCOPY_WRAPPER"
    OBJDUMP="${EMSDK_DIR}/upstream/bin/llvm-objdump"
    READELF="${EMSDK_DIR}/upstream/bin/llvm-readobj"
    STRIP="${EMSDK_DIR}/upstream/bin/llvm-strip"
)

if [[ $DO_CLEAN -eq 1 ]]; then
    OUTPUT="$OUT" make -C "$LINUX_DIR/tools/lkl" ARCH=lkl "${TOOLS[@]}" clean || true
fi

# Target liblkl.a directly — the default `all` target also pulls in the
# hijack LD_PRELOAD libs (POSIX-only, need sys/epoll.h), the FUSE tool, and
# the tests/ binaries, none of which are wanted or buildable for wasm.
#
# KCFLAGS=-D__CYGWIN__: lib/crypto/sha256.c line 275 gates the HMAC-SHA224/256
# functions behind `#if !defined(__DISABLE_EXPORTS) || defined(__CYGWIN__)`.
# arch/lkl/Makefile sets -D__DISABLE_EXPORTS globally for wasm/PE (it's needed
# to suppress EXPORT_SYMBOL's inline-asm that wasm-as rejects), which would
# strip those HMAC functions out — but crypto/sha256.c (the Crypto API
# wrapper) registers HMAC-SHA224/256 unconditionally and references them,
# producing undefined symbols at final link. __CYGWIN__ is only checked in
# this one place in the whole tree (verified by `grep -rn __CYGWIN__
# linux/{lib,crypto,include,kernel}`), so defining it here re-enables the
# HMAC defs without touching anything else.
#
# KCFLAGS=-D__linux__=1: emcc doesn't define __linux__ (target triple is
# wasm32-unknown-emscripten). ZFS source uses
# `#if defined(_KERNEL) && defined(__linux__)` to pick Linux-kernel code
# paths (zfs_file.h's `typedef struct file zfs_file_t`; simd_config.h's
# HAVE_SIMD → HAVE_KERNEL_*). Without this, zfs_file.h falls through to
# `#error "unknown OS"`. Force-define globally — we're building Linux
# kernel code regardless of which userspace runtime hosts the bundle.
OUTPUT="$OUT" make -C "$LINUX_DIR/tools/lkl" -j"$JOBS" ARCH=lkl "${TOOLS[@]}" \
    KCFLAGS="-D__CYGWIN__ -D__linux__=1" \
    "$OUT/tools/lkl/liblkl.a"

# The Wasm syscall patch emits the signatures into a custom section.
# Catch a missing section before linking a bundle against stale headers.
defs="$OUT/arch/lkl/include/generated/uapi/asm/syscall_defs.h"
if ! grep -q '^SYSCALL_DEFINE3(_read,' "$defs"; then
    echo "Error: missing Wasm syscall definitions in $defs" >&2
    exit 1
fi

# Post-process lkl.o: namespace kernel symbols that collide with libc/sysroot
# at final-link time (linker-script SECTIONS{} merging and bracket resolution
# already ran inside wasm-ld-wrapper via wasm_apply_lds.py when vmlinux was
# linked). Without prefixing, the kernel's vsnprintf / memcpy / etc. outrank
# musl's weak copies and any libc caller in user code ends up running the
# kernel implementation — which prints "(efault)" for any wasm pointer below
# PAGE_SIZE. ELF/PE LKL solves the same problem with `objcopy
# --prefix-symbols=_`; llvm-objcopy advertises that flag but actually rejects
# it on wasm objects, so we do the rewrite ourselves.
LKLO="$OUT/tools/lkl/lib/lkl.o"
LIBA="$OUT/tools/lkl/liblkl.a"
echo
echo "  NS   $LKLO (prefix kernel symbols)"
python3 "$PREFIXER" "$LKLO" "$LKLO.prefixed" | tail -10
mv "$LKLO.prefixed" "$LKLO"
if [[ -f "$LKLO" ]]; then
    "${EMSDK_DIR}/upstream/bin/llvm-ar" rs "$LIBA" "$LKLO" >/dev/null
fi

echo
echo "Output:"
ls -lh "$OUT/tools/lkl/liblkl.a" "$OUT/tools/lkl/lib/lkl.o" 2>/dev/null || true
