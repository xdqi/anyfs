#!/usr/bin/env bash
# Reproduce unavailable sources and successful HTTP responses with wrong bytes.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../scripts/lib/sysroot_sources.sh
source "$root/scripts/lib/sysroot_sources.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf 'pinned archive\n' > "$work/good"
sha=$(sha256sum "$work/good" | cut -d' ' -f1)
dest="$work/cached archive"

# Stub just the transport. Exercise the real digest check and cache writes.
curl() {
    while [[ $1 != -o ]]; do shift; done
    echo "$3" >> "$work/requests"
    case "$3" in
        missing) printf 'partial' > "$2"; return 22 ;;
        html) printf '<html>try again later</html>' > "$2" ;;
        good) cp "$work/good" "$2" ;;
        *) return 1 ;;
    esac
}

fetch missing "$sha" "$dest" html good
cmp "$work/good" "$dest"
fetch good "$sha" "$dest"
diff -u <(printf '%s\n' missing html good) "$work/requests"

printf 'stale cache' > "$dest"
fetch html "$sha" "$dest" good
cmp "$work/good" "$dest"
rm "$dest"
if fetch html "$sha" "$dest" missing 2>/dev/null; then
    echo 'FAIL: accepted an unverified download' >&2
    exit 1
fi
[[ ! -e "$dest" ]]
if compgen -G "$dest.*" >/dev/null; then
    echo 'FAIL: left temporary files after a failed download' >&2
    exit 1
fi
fetch good "$sha" "$dest"
cmp "$work/good" "$dest"
echo 'OK: verified mirror fallback, cache reuse, cache repair and failure cleanup'
