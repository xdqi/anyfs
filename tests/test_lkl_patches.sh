#!/usr/bin/env bash
# Exercise the platform patches without changing the source or driver trees.
# Supply a pristine peru export or a Git checkout of the pinned LKL revision.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
src=${1:-${LINUX_DIR:-$root/deps/linux}}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export LINUX_DIR="$work/linux" OOT_DIR="$work/oot"
mkdir -p "$LINUX_DIR" "$OOT_DIR"

# Only copy the files touched by the series and the OOT hooks. For a Git
# checkout read HEAD so this also works after a local platform build.
mapfile -t files < <(awk '/^--- a\// {print substr($2, 3)}' "$root"/patches/linux/*/*.patch | sort -u)
files+=(fs/Kconfig fs/Makefile)
if [[ -e "$src/.git" ]]; then
    git -C "$src" archive HEAD -- "${files[@]}" | tar -xf - -C "$LINUX_DIR"
else
    (cd "$src" && cp --parents "${files[@]}" "$LINUX_DIR/")
fi

snapshot() {
    (cd "$LINUX_DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum)
}
oot() { "$root/scripts/oot_fs.sh" "$@" >/dev/null; }

snapshot > "$work/original"
for first in wasm macho; do
    second=macho
    if [[ $first == macho ]]; then second=wasm; fi
    oot stage "--$first"
    snapshot > "$work/first"
    oot stage "--$first"
    snapshot | diff -u "$work/first" -
    oot stage --mingw "--$second"
    snapshot > "$work/all-$first"

    # The driver cache and kernel cache can be restored independently.
    rm -f "$OOT_DIR"/.applied.*
    oot stage --macho --wasm --mingw
    snapshot | diff -u "$work/all-$first" -
    for series in posix wasm macho mingw; do
        test -s "$OOT_DIR/.applied.$series"
    done
    oot unstage "--$second" --mingw
    snapshot | diff -u "$work/first" -
    oot unstage "--$first"
    snapshot | diff -u "$work/original" -
    test -z "$(ls -A "$OOT_DIR")"
done
diff -u "$work/all-wasm" "$work/all-macho"
echo 'OK: LKL platform patches compose, restage and reverse cleanly'
