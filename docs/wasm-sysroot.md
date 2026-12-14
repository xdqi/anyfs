# Prebuilt sysroot provisioning

The `wasm`, `linux`, `macos`, and `mingw32` (Windows XP SP3 overlay) builds
consume prebuilt dependency sysroots published as GitHub Release tarballs by
`.github/workflows/sysroots.yml` and installed into
`<repo>/.toolchain/<target>-sysroot/` via `scripts/fetch_sysroot.sh`.

For `wasm`, the sysroot holds 17 prebuilt static libraries (glib/gio, pcre2,
libffi, zlib, bzip2, zstd, blkid/uuid, a libresolv stub — see
`scripts/lib/wasm_sysroot.manifest`). All four prebuilt sysroots share the same
three roles:

| Role | mingw base analogue | Prebuilt sysroot piece |
|---|---|---|
| Recipe (how to build it from pinned sources) | PKGBUILD | `scripts/build_<target>_sysroot.sh` |
| Prebuilt artifact (what consumers download) | `bootstrap.tar.xz` | `<target>-sysroot-*.tar.xz` GitHub release asset, built by `.github/workflows/sysroots.yml` |
| Installer / integrity check | pacman | `scripts/fetch_sysroot.sh` + manifest-completeness check + prefix relocation |

`scripts/fetch_sysroot.sh <wasm|linux|macos|mingw32|all>` downloads the release
tarball(s) into `<repo>/.toolchain/<target>-sysroot/` (gitignored;
`scripts/fetch_wasm_sysroot.sh` is kept as a thin wrapper for `fetch_sysroot.sh
wasm`). It reuses an installation when its `.release-tag` matches the default
pin in `scripts/lib/sysroot_tags.sh` and every entry in the manifest is present.
After extraction, it verifies the manifest and relocates build-time prefixes in
`lib/pkgconfig/*.pc` and `bin/*-config`. `scripts/lib/config.sh` auto-prefers
`.toolchain/<target>-sysroot/` whenever `paths.<target>_sysroot` is unset/empty;
an explicit `build.user.toml` value or environment variable always wins.

## Per-target dependency provisioning

| Target | Library dependencies come from | Release tag / asset |
|---|---|---|
| `linux-amd64` | prebuilt static sysroot (`scripts/fetch_sysroot.sh linux` / `scripts/build_linux_sysroot.sh`) | `linux-sysroot-rN` / `linux-sysroot-x86_64.tar.xz` |
| `macos` (`arm64` / `x86_64`) | prebuilt static sysroots (`scripts/fetch_sysroot.sh macos` / `scripts/build_macos_sysroot.sh`) | `macos-sysroot-rN` / `macos-sysroot-{arm64,x86_64}.tar.xz` |
| `mingw64` (Win7+) | msys.kosaka.moe pacman repo (`msys2-cross` packages) | — |
| `mingw32` (WinXP SP3) | msys.kosaka.moe base packages + prebuilt XP overlay (`scripts/fetch_sysroot.sh mingw32` / `scripts/build_mingw32_sysroot.sh`) | `mingw32-sysroot-rN` / `mingw32-sysroot-i686.tar.xz` |
| `wasm` | prebuilt static sysroot (`scripts/fetch_sysroot.sh wasm` / `scripts/build_wasm_sysroot.sh`) | `wasm-sysroot-rN` / `wasm-sysroot-linux.tar.xz` |

## Version-bump procedure

1. Edit the shared version pins (`*_V` / `*_URL` / `*_SHA`) in
   `scripts/lib/sysroot_sources.sh` and update the affected
   `scripts/lib/<target>_sysroot.manifest`. For a GLib update, check the
   versioned patches in `scripts/lib/` and `patches/sysroot/` against the new
   tarball and rename them to match `GLIB_V`.
2. Dispatch `.github/workflows/sysroots.yml` with `target=<target>` (or `all`)
   and a new tag (`<target>-sysroot-rN`). The workflow rebuilds from source —
   each recipe's built-in manifest parity check (plus `check_winxp_abi.sh` for
   `mingw32`) is the acceptance gate — and publishes the release.
3. Bump the corresponding `*_SYSROOT_TAG` default in
   `scripts/lib/sysroot_tags.sh`.

## The two excavated glib hacks

Both were reverse-engineered from the known-good hand-built sysroot and are
applied by the recipe (see the comments in `build_glib()` in
`scripts/build_wasm_sysroot.sh`):

1. **`scripts/lib/glib-2.90.2-emscripten-fd-query-path.patch`** — Emscripten
   port patch applied to the glib tree before `meson setup` (rationale in the
   patch header).
2. **config.h post-edit** — Emscripten's libc *declares* `posix_spawn{,p}`
   and `pthread_getname_np` (so meson's compile-only checks pass) but does
   not *define* them, which breaks the tool executables at wasm-ld. The
   recipe deletes `HAVE_POSIX_SPAWN` and `HAVE_PTHREAD_GETNAME_NP` from the
   generated `_build/config.h` after setup, matching the known-good sysroot's
   preserved config.h.

## Local rebuild

```sh
./scripts/build_wasm_sysroot.sh                     # into paths.wasm_sysroot
SYSROOT=/tmp/sysroot ./scripts/build_wasm_sysroot.sh
```

Takes ~12 minutes. Requires emsdk (the recipe was validated with emcc 7.0.5
— the same version `.github/workflows/wasm-sysroot.yml` pins), meson, ninja,
pkg-config, and a util-linux v2.42.4 checkout with a generated `./configure`
(`./autogen.sh`); the tree is located via `paths.util_linux` or the `UL_SRC`
env override. Full runs end with the manifest parity check and fail on any
drift.
