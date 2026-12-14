#!/usr/bin/env bash
# Download prebuilt dependency sysroots (published by .github/workflows/
# sysroots.yml) into <repo>/.toolchain/<target>-sysroot/.
#
# Usage:
#   scripts/fetch_sysroot.sh <wasm|linux|macos|mingw32|all> [options]
#
# Options:
#   --arch=arm64|x86_64   Limit macos fetch to a single architecture (default: both)
#   --from-dir=DIR        Read release tarballs from local DIR instead of GitHub
#   --dest=DIR            Override install directory (single target only)
#   --repo=OWNER/REPO     Override GitHub repository (default: xdqi/anyfs)
#
# Release tag pins live in scripts/lib/sysroot_tags.sh and can be overridden via
# WASM_SYSROOT_TAG, LINUX_SYSROOT_TAG, MACOS_SYSROOT_TAG, or MINGW32_SYSROOT_TAG.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/sysroot_tags.sh
source "$ROOT/scripts/lib/sysroot_tags.sh"

usage() {
    cat <<'EOF'
Usage: scripts/fetch_sysroot.sh <wasm|linux|macos|mingw32|all> [options]

Options:
  --arch=arm64|x86_64   Limit macos fetch to a single architecture (default: both)
  --from-dir=DIR        Read tarballs from local DIR instead of GitHub Releases
  --dest=DIR            Override destination directory (single target only)
  --repo=OWNER/REPO     Override GitHub repo (default: xdqi/anyfs)
  -h, --help            Show this help
EOF
}

TARGET=""
MACOS_ARCH=""
FROM_DIR=""
DEST_OVERRIDE=""
GH_REPO="${ANYFS_SYSROOT_REPO:-xdqi/anyfs}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        wasm|linux|macos|mingw32|all)
            if [[ -n "$TARGET" ]]; then
                echo "error: multiple targets specified: '$TARGET' and '$1'" >&2
                exit 2
            fi
            TARGET="$1"
            ;;
        --arch=*)
            MACOS_ARCH="${1#*=}"
            ;;
        --from-dir=*)
            FROM_DIR="${1#*=}"
            ;;
        --dest=*)
            DEST_OVERRIDE="${1#*=}"
            ;;
        --repo=*)
            GH_REPO="${1#*=}"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

if [[ -z "$TARGET" ]]; then
    usage >&2
    exit 2
fi

if [[ "$TARGET" == "all" && -n "$DEST_OVERRIDE" ]]; then
    echo "error: --dest cannot be combined with target 'all'" >&2
    exit 2
fi

if [[ -n "$MACOS_ARCH" && "$MACOS_ARCH" != "arm64" && "$MACOS_ARCH" != "x86_64" ]]; then
    echo "error: --arch must be 'arm64' or 'x86_64' (got '$MACOS_ARCH')" >&2
    exit 2
fi

check_manifest() {
    local dir="$1" manifest="$2" missing=0 entry rel
    while IFS= read -r entry; do
        case "$entry" in ''|'#'*) continue ;; esac
        if [[ "$entry" == */* ]]; then
            rel="$entry"
        else
            rel="lib/$entry"
        fi
        if [[ ! -f "$dir/$rel" ]]; then
            echo "  missing: $dir/$rel" >&2
            missing=1
        fi
    done < "$manifest"
    return "$missing"
}

relocate_prefix() {
    local dir="$1"
    python3 - "$dir" "$ROOT" <<'PY'
import glob
import os
import re
import sys

dest = os.path.abspath(sys.argv[1])
repo_root = os.path.abspath(sys.argv[2])
sdk_stubs_re = re.compile(r"-F[^\s'\"]+/scripts/macho/sdk-stubs/Frameworks")
sdk_stubs_replacement = f"-F{repo_root}/scripts/macho/sdk-stubs/Frameworks"
pc_count = 0
cfg_count = 0
discovered_prefixes = set()

for pc in sorted(glob.glob(os.path.join(dest, "lib", "pkgconfig", "*.pc"))):
    if not os.path.isfile(pc):
        continue
    with open(pc, "r", encoding="utf-8", errors="surrogateescape") as f:
        text = f.read()
    m = re.search(r"^prefix=(.+)$", text, re.MULTILINE)
    old_prefix = m.group(1).strip() if m else ""
    new_text = text
    if old_prefix:
        discovered_prefixes.add(old_prefix)
        if old_prefix != dest:
            new_text = new_text.replace(old_prefix, dest)
    new_text = sdk_stubs_re.sub(sdk_stubs_replacement, new_text)
    if new_text != text:
        with open(pc, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write(new_text)
    if old_prefix:
        pc_count += 1

for cfg in sorted(glob.glob(os.path.join(dest, "bin", "*-config"))):
    if not os.path.isfile(cfg):
        continue
    with open(cfg, "rb") as f:
        raw = f.read()
    if b"\x00" in raw:
        continue
    text = raw.decode("utf-8", errors="surrogateescape")
    old_prefixes = set(discovered_prefixes)
    m = re.search(r"^prefix=(.+)$", text, re.MULTILINE)
    if m:
        val = m.group(1).strip().strip("'\"")
        if val and val.startswith("/"):
            old_prefixes.add(val)
    new_text = text
    for old_prefix in sorted(old_prefixes, key=len, reverse=True):
        if old_prefix and old_prefix != dest:
            new_text = new_text.replace(old_prefix, dest)
    new_text = sdk_stubs_re.sub(sdk_stubs_replacement, new_text)
    if new_text != text:
        with open(cfg, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write(new_text)
        cfg_count += 1

print(f"relocated {pc_count} .pc files and {cfg_count} *-config scripts to {dest}")
PY
}

fetch_one() {
    local label="$1" tag="$2" asset="$3" dest="$4" manifest="$5"
    local stamp="$dest/.release-tag"

    if check_manifest "$dest" "$manifest" 2>/dev/null && [[ "$(cat "$stamp" 2>/dev/null || true)" == "$tag" ]]; then
        echo "$label $tag already present: $dest"
        return 0
    fi

    local tmp="" tarball=""
    if [[ -n "$FROM_DIR" ]]; then
        tarball="$FROM_DIR/$asset"
        if [[ ! -f "$tarball" ]]; then
            echo "error: local tarball not found: $tarball" >&2
            return 1
        fi
        echo "installing $label from $tarball"
    else
        local url="https://github.com/$GH_REPO/releases/download/$tag/$asset"
        echo "fetching $url"
        tmp="$(mktemp)"
        if ! curl -fsSL --retry 3 -o "$tmp" "$url"; then
            rm -f "$tmp"
            echo "download failed (does release tag '$tag' and asset '$asset' exist?)" >&2
            return 1
        fi
        tarball="$tmp"
    fi

    rm -rf "$dest"
    mkdir -p "$dest"
    if ! tar -xJf "$tarball" -C "$dest"; then
        [[ -n "$tmp" ]] && rm -f "$tmp"
        echo "error: failed to extract $tarball" >&2
        return 1
    fi
    [[ -n "$tmp" ]] && rm -f "$tmp"

    if ! check_manifest "$dest" "$manifest"; then
        echo "error: fetched $label fails manifest check ($manifest)" >&2
        return 1
    fi

    relocate_prefix "$dest"
    echo "$tag" > "$stamp"
    echo "OK: $dest ($tag)"
}

fetch_target() {
    local t="$1"
    local dest="${DEST_OVERRIDE:-$ROOT/.toolchain/${t}-sysroot}"
    case "$t" in
        wasm)
            fetch_one "wasm sysroot" "$WASM_SYSROOT_TAG" \
                "wasm-sysroot-linux.tar.xz" "$dest" \
                "$ROOT/scripts/lib/wasm_sysroot.manifest"
            ;;
        linux)
            fetch_one "linux sysroot" "$LINUX_SYSROOT_TAG" \
                "linux-sysroot-x86_64.tar.xz" "$dest" \
                "$ROOT/scripts/lib/linux_sysroot.manifest"
            ;;
        macos)
            local arches=(arm64 x86_64)
            [[ -n "$MACOS_ARCH" ]] && arches=("$MACOS_ARCH")
            local arch
            for arch in "${arches[@]}"; do
                fetch_one "macos-$arch sysroot" "$MACOS_SYSROOT_TAG" \
                    "macos-sysroot-${arch}.tar.xz" "$dest/$arch" \
                    "$ROOT/scripts/lib/macos_sysroot.manifest"
            done
            ;;
        mingw32)
            fetch_one "mingw32 XP overlay sysroot" "$MINGW32_SYSROOT_TAG" \
                "mingw32-sysroot-i686.tar.xz" "$dest" \
                "$ROOT/scripts/lib/mingw32_sysroot.manifest"
            ;;
    esac
}

if [[ "$TARGET" == "all" ]]; then
    for t in wasm linux macos mingw32; do
        fetch_target "$t"
    done
else
    fetch_target "$TARGET"
fi
