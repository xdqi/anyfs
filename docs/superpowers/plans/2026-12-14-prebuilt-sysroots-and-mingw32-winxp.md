# Unified Prebuilt Sysroots and `mingw32` Windows XP SP3 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Consolidate the `wasm`, `linux`, `macos`, and `mingw32` third-party dependency sysroots onto per-target prebuilt GitHub Release tarballs (`sysroots.yml` + `fetch_sysroot.sh`) and unify all `mingw32` (`i686`/`ia32`) artifacts onto Windows XP SP3 (NT 5.1) compatibility with full local verification.

**Architecture:** All four cross/static sysroots share a single release tag registry (`scripts/lib/sysroot_tags.sh`), a single fetch/verify/relocate installer (`scripts/fetch_sysroot.sh`), `.toolchain/<target>-sysroot/` auto-discovery in `scripts/lib/config.sh`, and a single manual-dispatch publishing workflow (`.github/workflows/sysroots.yml`). For `mingw32`, an isolated XP overlay sysroot (`scripts/build_mingw32_sysroot.sh`) supplies static `libwinwrap.a`, XP-targeted `libwinpthread-1.dll` (`mingw-w64 v14.0.0`), single-threaded static `libzstd.a`, XP-targeted static `OpenSSL 4.1.1` + minimal static `curl 8.24.0`, and patched `GLib 2.90.2` (`libglib-2.0-0.dll` + `libgthread-2.0-0.dll`), combined via a relocatable `pkgconf --define-prefix` wrapper (`scripts/lib/mingw32-pkg-config.sh`) with the read-only XP-clean MSYS2 base packages (`zlib`, `bzip2`, `pcre2`, `gettext-runtime`, `libiconv`, `libgcc_s_dw2`). Every `mingw32` binary, DLL, and `.node` addon statically links `libwinwrap.a`, declares PE32 subsystem `<= 5.01`, and is gated by `scripts/check_winxp_abi.sh`.

**Tech Stack:** Bash, Python 3 (PE32 parser + unittest), Meson/Ninja, GNU Make, `pkgconf --define-prefix`, MinGW-w64 (`i686-w64-mingw32-gcc` 16.2.0 + Binutils 2.47 + `ld.lld`), `Alex313031/winwrap v0.5.5`, `mingw-w64 v14.0.0` `winpthreads`, `zstd 1.6.0`, `OpenSSL 4.1.1`, `curl 8.24.0`, `GLib 2.90.2`, 32-bit Wine (`winxp` mode).

**Safety / Session Constraints:**
- Never modify `/opt/msys2-cross`; use `~/.cache/anyfs-mingw32-cross` for local `mingw32` validation.
- Keep all scratch/builds off `/tmp` (small tmpfs); use `~/.cache`.
- Do NOT push commits or trigger GitHub Actions until explicitly requested by the user.
- Keep consumer CI migration in a dedicated final commit so the eventual push can publish initial sysroot releases before switching consumer workflows.

---

## File Map

### Created
- `scripts/check_winxp_abi.sh` — PE32 Windows XP SP3 (NT 5.1) ABI gate (header version + forbidden DLLs + forbidden post-XP symbols + `msvcrt!*_s` ban).
- `scripts/test_check_winxp_abi.py` — Synthetic PE32 unit tests for `check_winxp_abi.sh`.
- `scripts/lib/sysroot_tags.sh` — Single source of truth for default per-target sysroot release tags (`WASM_SYSROOT_TAG`, `LINUX_SYSROOT_TAG`, `MACOS_SYSROOT_TAG`, `MINGW32_SYSROOT_TAG`).
- `scripts/fetch_sysroot.sh` — Unified downloader, manifest verifier, `.release-tag` stamper, and `.pc`/`*-config` prefix relocator (`--from-dir` supported for offline tests).
- `scripts/test_fetch_sysroot.sh` — Offline unit test suite for `fetch_sysroot.sh` and `fetch_wasm_sysroot.sh`.
- `scripts/lib/mingw32-pkg-config.sh` — Relocatable `pkgconf --define-prefix` wrapper searching `$ANYFS_PATHS_MINGW32_SYSROOT` before `$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32` without `PKG_CONFIG_SYSROOT_DIR` corruption.
- `scripts/lib/mingw32_sysroot.manifest` — Contract listing expected overlay `bin/*.dll` and `lib/*.{a,dll.a}`.
- `patches/sysroot/curl-8.24.0-winxp-compat.patch` — Dynamic `BCryptGenRandom` with `CryptGenRandom` fallback and removal of static `-lbcrypt` in `curl 8.24.0`.
- `patches/sysroot/glib-2.90.2-winxp-compat.patch` — XP compatibility fixes for `glib/gpoll.c` (`CreateThread` worker), `glib/gtimezone.c` (dynamic `RegLoadMUIStringW`), `glib/gwin32.c` (`_snwprintf`/`_ui64toa`), and `meson.build` (`anyfs_glib_only` option).
- `scripts/build_mingw32_sysroot.sh` — Reproducible recipe building all 6 XP overlay components into `$ANYFS_PATHS_MINGW32_SYSROOT` with manifest and `check_winxp_abi.sh` self-gates.
- `patches/linux/mingw/03-winxp-strtok.patch` — Inline `lkl_strtok_r` replacing Vista `msvcrt!strtok_s` in `tools/lkl/include/lkl.h`.
- `.github/workflows/sysroots.yml` — Unified manual-dispatch sysroot publisher replacing `wasm-sysroot.yml`.

### Modified / Removed
- `scripts/fetch_wasm_sysroot.sh` — Thin wrapper delegating to `scripts/fetch_sysroot.sh wasm`.
- `build.config.toml` — Add `paths.mingw32_sysroot = ""` and document `.toolchain/` auto-preference.
- `scripts/lib/config.sh` — 3-tier resolution for all four sysroots + export `ANYFS_PATHS_MINGW32_SYSROOT`.
- `scripts/doctor.sh` — Check manifests for `wasm`, `linux`, `macos`, and `mingw32` sysroots.
- `docs/wasm-sysroot.md` — Update per-target table and release instructions to reference `sysroots.yml` and `fetch_sysroot.sh`.
- `scripts/lib/sysroot_sources.sh` — Add pinned `WINWRAP_V` / `WINWRAP_COMMIT` / `WINWRAP_URL` / `WINWRAP_SHA` and `MINGW_W64_V` / `MINGW_W64_URL` / `MINGW_W64_SHA`.
- `patches/linux/mingw/series` — Register `03-winxp-strtok.patch`.
- `src/win32/anyfs_u8.c` — Dynamic fallback when `WC_ERR_INVALID_CHARS` fails with `ERROR_INVALID_FLAGS` on XP.
- `src/host_proxy/host_proxy.c` — `FD_SETSIZE 512` and dynamic `ws2_32!WSAPoll` with `select()` fallback.
- `scripts/build_lkl.sh` — `mingw32` links `libwinwrap.a`, `-ladvapi32`, `-static-libgcc`, `--subsystem,windows:5.01`, and gates `liblkl.dll` with `check_winxp_abi.sh`.
- `scripts/build_qemu.sh` — `mingw32` uses `mingw32-pkg-config.sh`, overlay includes/libs, `libwinwrap.a`, `--subsystem,windows:5.01`, and gates with `check_winxp_abi.sh`.
- `scripts/build_libblkid_mingw.sh` — Optional smoke link prefers `$ANYFS_PATHS_MINGW32_SYSROOT/lib` on `mingw32`.
- `scripts/build_anyfs.sh` & `scripts/cross-anyfs-mingw32.txt` — `mingw32` cross file injects overlay paths, `mingw32-pkg-config.sh`, `libwinwrap.a`, `-static-libgcc`, `--subsystem,console:5.01`; `stage_pe_imports` searches overlay `bin/` before MSYS2 `bin/`.
- `scripts/package_mingw64.sh` — Gate `mingw32` with `check_winxp_abi.sh` and `mingw64` with `check_win7_abi.sh`.
- `ts/packages/anyfs-native/scripts/build-win64.sh` — `ia32` uses overlay paths, `libwinwrap.a`, `--subsystem,windows:5.01`, and `check_winxp_abi.sh`.
- `ts/examples/electron-demo/scripts/build-drivelist-win.sh` — `ia32` links `libwinwrap.a`, `--subsystem,windows:5.01`, and `check_winxp_abi.sh`.
- `ts/examples/electron-demo/scripts/collect-native.sh` — `win32/ia32` searches overlay `bin/` before MSYS2 `bin/` and gates with `check_winxp_abi.sh`.
- `.github/workflows/wasm-sysroot.yml` — Removed (replaced by `sysroots.yml`).
- `.github/workflows/{linux,macos,wasm,mingw64}.yml` — Switched to `fetch_sysroot.sh` in final dedicated commit; remove obsolete `scripts/build_glib_mingw32.sh` in that same commit.

---

### Task 1: Windows XP SP3 ABI Gate (`scripts/check_winxp_abi.sh`) — TDD

**Files:**
- Create: `scripts/test_check_winxp_abi.py`
- Create: `scripts/check_winxp_abi.sh`

- [ ] **Step 1: Write failing unit tests (`scripts/test_check_winxp_abi.py`)**
  Build minimal synthetic PE32 (and PE32+) binaries in a temporary directory covering:
  - valid XP PE32 (Subsystem `5.01`, OS `5.01`, `KERNEL32.dll` `CreateFileW`, `msvcrt.dll` `memcpy`) → exit 0
  - valid NT4 PE32 (Subsystem `4.0`, OS `4.0`, `KERNEL32.dll` `Sleep`, `libgcc_s_dw2-1.dll`) → exit 0
  - PE32+ (64-bit magic `0x20B`) → exit 1
  - Subsystem `6.0` (Vista) → exit 1
  - OS version `6.0` → exit 1
  - forbidden DLLs: `bcrypt.dll`, `winwrap.dll`, `api-ms-win-crt-runtime-l1-1-0.dll`, `ucrtbase.dll` → exit 1
  - forbidden `msvcrt.dll` Vista+ `*_s` symbol (`strtok_s`, `_snwprintf_s`, `_ui64toa_s`) → exit 1
  - forbidden post-XP system symbols (`KERNEL32.dll!AcquireSRWLockExclusive`, `KERNEL32.dll!GetTickCount64`, `KERNEL32.dll!WaitOnAddress`, `WS2_32.dll!WSAPoll`, `SHELL32.dll!SHGetKnownFolderPath`, `ADVAPI32.dll!RegLoadMUIStringW`, `IPHLPAPI.dll!if_nametoindex`) → exit 1
- [ ] **Step 2: Run test to verify it fails**
  Run: `python3 scripts/test_check_winxp_abi.py -v`
  Expected: FAIL (`check_winxp_abi.sh` missing).
- [ ] **Step 3: Implement `scripts/check_winxp_abi.sh`**
  Mirror `scripts/check_win7_abi.sh`'s pure-Python PE parser, enforce PE32 (`0x10B`), check both `(os_major, os_minor) <= (5, 1)` and `(sub_major, sub_minor) <= (5, 1)`, ban post-XP DLLs (including `bcrypt.dll`, `winwrap.dll`, `kernelbase.dll`, `ucrtbase.dll`, `api-ms-win-*`, `ext-ms-win-*`), ban all `*_s` symbols from `msvcrt.dll`, and ban the full Vista/Win7/Win8+ symbol set. Make executable (`chmod +x`).
- [ ] **Step 4: Run tests to verify they pass**
  Run: `python3 scripts/test_check_winxp_abi.py -v`
  Expected: All tests PASS.
- [ ] **Step 5: Commit**
  `git add scripts/check_winxp_abi.sh scripts/test_check_winxp_abi.py && git commit -m "build(win32): add Windows XP SP3 PE32 ABI gate and unit tests"`

---

### Task 2: Unified Prebuilt Sysroot Fetcher & Config Discovery — TDD

**Files:**
- Create: `scripts/lib/sysroot_tags.sh`
- Create: `scripts/fetch_sysroot.sh`
- Create: `scripts/test_fetch_sysroot.sh`
- Modify: `scripts/fetch_wasm_sysroot.sh`
- Modify: `build.config.toml`
- Modify: `scripts/lib/config.sh`
- Modify: `scripts/doctor.sh`
- Modify: `docs/wasm-sysroot.md`

- [ ] **Step 1: Write failing offline test suite (`scripts/test_fetch_sysroot.sh`)**
  Build synthetic `.tar.xz` archives in a temp dir for `wasm`, `linux`, `macos` (both arches), and `mingw32` (with `bin/*.dll`, `lib/*.a`, `lib/pkgconfig/*.pc` containing `/runner/fake-prefix`, and `bin/curl-config` containing `/runner/fake-prefix`), and test:
  - `fetch_sysroot.sh <target> --from-dir=<dir> --dest=<tmp>` extracts, verifies manifest (both `lib/<item>` and `<item>` when containing `/`), relocates `.pc` and `*-config` prefixes, and writes `.release-tag`.
  - Second invocation with matching tag skips re-extraction.
  - Bumping `*_SYSROOT_TAG` replaces the older sysroot.
  - Missing manifest entry causes non-zero exit.
  - `fetch_wasm_sysroot.sh` thin wrapper delegates cleanly.
- [ ] **Step 2: Run test to verify it fails**
  Run: `bash scripts/test_fetch_sysroot.sh`
  Expected: FAIL (`fetch_sysroot.sh` missing).
- [ ] **Step 3: Implement `scripts/lib/sysroot_tags.sh`, `scripts/fetch_sysroot.sh`, thin `scripts/fetch_wasm_sysroot.sh`, `build.config.toml`, `scripts/lib/config.sh`, `scripts/doctor.sh`, and `docs/wasm-sysroot.md`**
  - `sysroot_tags.sh`: pins `WASM_SYSROOT_TAG=wasm-sysroot-r4`, `LINUX_SYSROOT_TAG=linux-sysroot-r1`, `MACOS_SYSROOT_TAG=macos-sysroot-r1`, `MINGW32_SYSROOT_TAG=mingw32-sysroot-r1`.
  - `fetch_sysroot.sh`: supports `wasm|linux|macos|mingw32|all`, `--arch=arm64|x86_64`, `--from-dir=DIR`, `--dest=DIR` (for testing/overrides). Relocates both `lib/pkgconfig/*.pc` and text scripts `bin/*-config`.
  - `config.sh`: 3-tier resolution for all 4 sysroots (`build.user.toml`/env → `.toolchain/<target>-sysroot` → legacy fallback) and exports `ANYFS_PATHS_MINGW32_SYSROOT`.
  - `doctor.sh`: checks manifests for `wasm`, `linux`, `macos` (`arm64`/`x86_64`), and `mingw32`.
- [ ] **Step 4: Run tests to verify they pass**
  Run: `bash scripts/test_fetch_sysroot.sh`
  Expected: PASS (note: run `mingw32` test case with a temporary manifest or after creating `mingw32_sysroot.manifest` — include `scripts/lib/mingw32_sysroot.manifest` in Task 2 or Task 3; better yet, create `scripts/lib/mingw32_sysroot.manifest` right here in Task 2 so `doctor.sh` and `test_fetch_sysroot.sh` can immediately validate all 4 targets!).
- [ ] **Step 5: Commit**
  `git commit -m "build(sysroot): unify prebuilt sysroot tags, fetcher, and config discovery"`

---

### Task 3: `mingw32` Windows XP Overlay Sysroot Recipe & Patches

**Files:**
- Modify: `scripts/lib/sysroot_sources.sh`
- Create: `scripts/lib/mingw32-pkg-config.sh`
- Create: `patches/sysroot/curl-8.24.0-winxp-compat.patch`
- Create: `patches/sysroot/glib-2.90.2-winxp-compat.patch`
- Create: `scripts/build_mingw32_sysroot.sh`

- [ ] **Step 1: Add pinned `WINWRAP` and `MINGW_W64` entries to `scripts/lib/sysroot_sources.sh`**
  - `WINWRAP_V=0.5.5`, `WINWRAP_COMMIT=7a58069efad91a7a558fef79996e724702ef56f2`, `WINWRAP_SHA=edf40b7bbb8fe1602257813d9847ec5a12ae897258c9868f38864fc37e85fdc1`
  - `MINGW_W64_V=14.0.0`, `MINGW_W64_SHA=6eaf921d9eb987d3820b364ea9775bc19b965ec81490b6fdd716526c28e1995c`
- [ ] **Step 2: Create `scripts/lib/mingw32-pkg-config.sh`**
  Relocatable wrapper invoking `$ANYFS_TOOLCHAINS_MSYS2_CROSS/libexec/pkgconf --define-prefix` with `PKG_CONFIG_LIBDIR="$ANYFS_PATHS_MINGW32_SYSROOT/lib/pkgconfig:$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/lib/pkgconfig:$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/share/pkgconfig"` and `PKG_CONFIG_SYSROOT_DIR` unset.
- [ ] **Step 3: Create `patches/sysroot/curl-8.24.0-winxp-compat.patch` and `patches/sysroot/glib-2.90.2-winxp-compat.patch`**
  - `curl-8.24.0-winxp-compat.patch`: dynamically loads `bcrypt.dll!BCryptGenRandom` with `advapi32!CryptAcquireContextA` + `CryptGenRandom` fallback in `lib/curlx/winapi.c`, and removes static `LIBS="-lbcrypt $LIBS"` in `configure` (paired with `ac_cv_func_if_nametoindex=no` at configure time).
  - `glib-2.90.2-winxp-compat.patch`: replaces Vista threadpool in `glib/gpoll.c` (`nfds > 64`) with `CreateThread`, dynamically resolves `advapi32!RegLoadMUIStringW` in `glib/gtimezone.c` with existing `RegQueryValueExW` fallback, replaces `_snwprintf_s`/`_ui64toa_s` in `glib/gwin32.c` with `_snwprintf`/`_ui64toa`, and adds `anyfs_glib_only` meson property in `meson.build` to build/install only `glib` + `gthread`.
- [ ] **Step 4: Create `scripts/build_mingw32_sysroot.sh`**
  Builds in order: `winwrap` → `winpthreads` → `zstd` (static single-threaded) → `openssl` (`-D_WIN32_WINNT=0x0501` static) → `curl` (static minimal + flattened `libcurl.pc` with `-DCURL_STATICLIB`) → `glib` (`glib-2.0` + `gthread-2.0` DLLs linked against `libwinwrap.a`, `-ladvapi32`, `-static-libgcc`, `--subsystem,windows:5.01`). Removes `lib/*.la`, verifies `scripts/lib/mingw32_sysroot.manifest`, and runs `scripts/check_winxp_abi.sh "$SYSROOT/bin"`.
- [ ] **Step 5: Build locally into `.toolchain/mingw32-sysroot/` and verify end-to-end**
  Run:
  ```bash
  ANYFS_TOOLCHAINS_MSYS2_CROSS="$HOME/.cache/anyfs-mingw32-cross" \
  WORK="$HOME/.cache/anyfs-build-mingw32-sysroot" \
    ./scripts/build_mingw32_sysroot.sh
  ```
  Verify manifest parity, `check_winxp_abi.sh .toolchain/mingw32-sysroot/bin`, `mingw32-pkg-config.sh --cflags --libs glib-2.0 gthread-2.0 libcurl libzstd zlib`, and offline tarball round-trip via `fetch_sysroot.sh mingw32 --from-dir=...`.
- [ ] **Step 6: Commit**
  `git commit -m "build(mingw32): add Windows XP SP3 overlay sysroot recipe and patches"`

---

### Task 4: Own-Code Windows XP SP3 Compatibility Fixes

**Files:**
- Create: `patches/linux/mingw/03-winxp-strtok.patch`
- Modify: `patches/linux/mingw/series`
- Modify: `src/win32/anyfs_u8.c`
- Modify: `src/host_proxy/host_proxy.c`

- [ ] **Step 1: Add `patches/linux/mingw/03-winxp-strtok.patch` and append to `patches/linux/mingw/series`**
  Replace `#define strtok_r strtok_s` in `tools/lkl/include/lkl.h` with a clean `static inline char *lkl_strtok_r(...)` implementation.
- [ ] **Step 2: Patch `src/win32/anyfs_u8.c`**
  Add one-shot cached flag fallback for `WC_ERR_INVALID_CHARS` in `anyfs_u16_to_u8` (on XP `WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, ...)` returns 0 with `GetLastError() == ERROR_INVALID_FLAGS`; fall back to `0` and cache atomically so Win7+ retains strict validation and XP works cleanly).
- [ ] **Step 3: Patch `src/host_proxy/host_proxy.c`**
  Define `#ifndef FD_SETSIZE\n#define FD_SETSIZE 512\n#endif` before `#include <winsock2.h>`, and replace `#define hsock_poll WSAPoll` with `static int hsock_poll(hpollfd_t *fds, unsigned long nfds, int timeout_ms)` that dynamically resolves `ws2_32.dll!WSAPoll` once and falls back to `select()` on Windows XP (mapping `POLLIN`/`POLLOUT`/`POLLERR`/`POLLHUP` and handling `nfds == 0` with `Sleep`).
- [ ] **Step 4: Compile-check `anyfs_u8.c` and `host_proxy.c` for `mingw32` and `linux-amd64` (quick syntax sanity)**
  Verify zero warnings/errors and verify `03-winxp-strtok.patch` applies cleanly with `git apply --check`.
- [ ] **Step 5: Commit**
  `git commit -m "fix(win32): add Windows XP SP3 fallbacks for strtok_r, WC_ERR_INVALID_CHARS, and WSAPoll"`

---

### Task 5: Full-Stack `mingw32` / `ia32` Build, Addon, and Packaging Wiring

**Files:**
- Modify: `scripts/build_lkl.sh`
- Modify: `scripts/build_qemu.sh`
- Modify: `scripts/build_libblkid_mingw.sh`
- Modify: `scripts/build_anyfs.sh`
- Modify: `scripts/cross-anyfs-mingw32.txt`
- Modify: `scripts/package_mingw64.sh`
- Modify: `ts/packages/anyfs-native/scripts/build-win64.sh`
- Modify: `ts/examples/electron-demo/scripts/build-drivelist-win.sh`
- Modify: `ts/examples/electron-demo/scripts/collect-native.sh`

- [ ] **Step 1: Wire `scripts/build_lkl.sh` for `mingw32` XP**
  When `NAME == mingw32`: verify `$ANYFS_PATHS_MINGW32_SYSROOT/lib/libwinwrap.a` exists, pass `LDFLAGS` / `LDLIBS` (or `EXTRA_LDFLAGS`) to link `liblkl.dll` with `-L$ANYFS_PATHS_MINGW32_SYSROOT/lib -Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 -static-libgcc -Wl,--subsystem,windows:5.01`, and run `scripts/check_winxp_abi.sh "$OUT/tools/lkl/lib/liblkl.dll"` right after building.
- [ ] **Step 2: Wire `scripts/build_qemu.sh` for `mingw32` XP**
  - `configure_for mingw32`: prepend `-I$ANYFS_PATHS_MINGW32_SYSROOT/include` and `-L$ANYFS_PATHS_MINGW32_SYSROOT/lib` ahead of MSYS2 paths.
  - `build_one` (`target == mingw32`): set `pkgcfg_env=(PKG_CONFIG="$SCRIPT_DIR/lib/mingw32-pkg-config.sh")`, verify `$ANYFS_PATHS_MINGW32_SYSROOT/lib/pkgconfig/glib-2.0.pc` exists.
  - `pkg_libs_for mingw32`: invoke `"$SCRIPT_DIR/lib/mingw32-pkg-config.sh" --libs "$@"`.
  - `extra_libs_for mingw32`: prepend `-L$ANYFS_PATHS_MINGW32_SYSROOT/lib -Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 -Wl,--subsystem,windows:5.01` ahead of `-lpthread -lws2_32 -liphlpapi -lbz2 -lm`.
  - ABI gate: `mingw32` → `check_winxp_abi.sh`, `mingw64` → `check_win7_abi.sh`.
- [ ] **Step 3: Wire `scripts/build_anyfs.sh`, `scripts/cross-anyfs-mingw32.txt`, `scripts/build_libblkid_mingw.sh`, and `scripts/package_mingw64.sh`**
  - `build_anyfs.sh`: generate `.toolchain/meson-cross-mingw32.ini` dynamically (always, not only when `MSYS2_CROSS` differs from default) with `pkg-config = '$SCRIPT_DIR/lib/mingw32-pkg-config.sh'`, overlay `-I`/`-L` ahead of MSYS2, and `c_link_args` containing `-Wl,--undefined=_winwrap_static_redirects`, `-lwinwrap`, `-ladvapi32`, `-static-libgcc`, `-Wl,--subsystem,console:5.01`. Update `find_sysroot_dll` / `stage_pe_imports` on `mingw32` to search `$ANYFS_PATHS_MINGW32_SYSROOT/bin` BEFORE `$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/bin`.
  - `package_mingw64.sh`: run `check_winxp_abi.sh` for `mingw32`, `check_win7_abi.sh` for `mingw64`.
- [ ] **Step 4: Wire Electron `ia32` addon scripts (`build-win64.sh`, `build-drivelist-win.sh`, `collect-native.sh`)**
  - `build-win64.sh` (`--arch=ia32`): source `scripts/lib/config.sh` (or honor `MINGW32_SYSROOT` / `ANYFS_PATHS_MINGW32_SYSROOT`), search overlay headers/libs (`libglib-2.0.dll.a`, `libwinpthread.dll.a`, `libwinwrap.a`) before MSYS2, link `-Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 -Wl,--subsystem,windows:5.01`, and run `check_winxp_abi.sh "$OUT/anyfs_native.node"`.
  - `build-drivelist-win.sh` (`--arch=ia32`): link `-L"$MINGW32_SYSROOT/lib" -Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 -Wl,--subsystem,windows:5.01` and run `check_winxp_abi.sh "$OUT/drivelist.node"`.
  - `collect-native.sh` (`win32/ia32`): put `$MINGW32_SYSROOT/bin` before `$mingw/bin` in `collect-win64-dlls.sh` search dirs and run `check_winxp_abi.sh "$dest"`.
- [ ] **Step 5: Commit**
  `git commit -m "build(mingw32): wire XP overlay sysroot, libwinwrap, and XP ABI gate across full stack"`

---

### Task 6: Unified Sysroot Publishing Workflow & Consumer CI Migration (2 Atomic Commits)

**Files (Commit 6a — Publisher):**
- Create: `.github/workflows/sysroots.yml`
- Delete: `.github/workflows/wasm-sysroot.yml`

**Files (Commit 6b — Consumer Switch, kept separate for zero-downtime push order):**
- Modify: `.github/workflows/linux.yml`
- Modify: `.github/workflows/macos.yml`
- Modify: `.github/workflows/wasm.yml`
- Modify: `.github/workflows/mingw64.yml`
- Delete: `scripts/build_glib_mingw32.sh`

- [ ] **Step 1: Create `.github/workflows/sysroots.yml` and remove `.github/workflows/wasm-sysroot.yml`**
  Implement `workflow_dispatch` inputs (`target: wasm|linux|macos|mingw32|all`, optional `tag`), parallel jobs for `wasm`, `linux`, `macos` (2-arch matrix + `macos-release` fan-in), and `mingw32`, stripping `lib/*.la`, gating `mingw32` with `check_winxp_abi.sh`, skipping existing tags when `target == all`, and creating releases with `--latest=false`.
- [ ] **Step 2: Validate YAML syntax locally with Python `yaml.safe_load` and commit (Commit 6a)**
  `git commit -m "ci(sysroots): replace wasm-sysroot.yml with unified sysroots.yml publisher"`
- [ ] **Step 3: Migrate consumer workflows (`linux.yml`, `macos.yml`, `wasm.yml`, `mingw64.yml`) to `fetch_sysroot.sh` and remove `scripts/build_glib_mingw32.sh`**
  - Update cache keys (bind `scripts/lib/sysroot_tags.sh` instead of `build_*_sysroot.sh` / `build_glib_mingw32.sh`), remove old sysroot cache/build steps, drop `mingw-w64-i686-{curl,zstd,libffi}` from `mingw64.yml`'s `build-mingw32` job, update `prune-caches.sh` prefixes, and run `mingw32-pkg-config.sh --modversion glib-2.0` after `fetch_sysroot.sh mingw32`.
- [ ] **Step 4: Validate all workflow YAML files locally and commit (Commit 6b)**
  `git commit -m "ci: consume prebuilt sysroots via fetch_sysroot.sh across all targets"`

---

### Task 7: Full Local End-to-End Build, ABI Gate, Wine XP Runtime Smoke, and Regression Check

- [ ] **Step 1: Full `mingw32` stack build**
  Using `ANYFS_TOOLCHAINS_MSYS2_CROSS="$HOME/.cache/anyfs-mingw32-cross"` and `.toolchain/mingw32-sysroot`:
  1. Stage `patches/linux/mingw` (`01`, `02`, `03`) cleanly via `gen_lkl_config.sh` / `oot_fs.sh`
  2. `scripts/build_lkl.sh --targets=mingw32` → verify `check_winxp_abi.sh lkl-mingw32/tools/lkl/lib/liblkl.dll`
  3. `scripts/build_qemu.sh --targets=mingw32 --reconfigure` → verify `check_winxp_abi.sh .../libanyfs-qemublk.dll`
  4. `scripts/build_libblkid_mingw.sh mingw32`
  5. `scripts/build_anyfs.sh --targets=mingw32 --components=core,server`
  6. `scripts/package_mingw64.sh --target=mingw32` (to `~/.cache/anyfs-win32-pkg`) → verify `check_winxp_abi.sh` passes on the entire closure
  7. `ts/packages/anyfs-native/scripts/build-win32.sh` + `ts/examples/electron-demo/scripts/build-drivelist-win.sh --arch=ia32` + `collect-native.sh win32 --arch=ia32 ~/.cache/anyfs-native-win32-ia32` → verify `check_winxp_abi.sh` passes on the entire staging dir
- [ ] **Step 2: 32-bit Wine Windows XP SP3 runtime verification**
  Create fresh `WINEARCH=win32 WINEPREFIX=~/.cache/wine-xp-test` configured to Windows XP (`winxp` / 5.1.2600) with `WINEDLLOVERRIDES="mscoree,mshtml="`, and run:
  - `anyfs-lspart.exe` against a raw ext4 image AND a zstd-compressed qcow2 image (verifying LKL + QEMU + zstd + GLib + winpthreads + libwinwrap all work together under XP mode!)
  - `anyfs-ksmbd.exe --help` and `anyfs-nfsd.exe --help`
  - Inspect `WINEDEBUG=+loaddll` or stderr to confirm zero missing imports or post-XP DLL loads.
- [ ] **Step 3: Regression checks**
  - Run `python3 scripts/test_check_winxp_abi.py -v`
  - Run `bash scripts/test_fetch_sysroot.sh`
  - Run `scripts/check_win7_abi.sh` on existing `build-anyfs-mingw64/bin` (if present) or verify `mingw64` build isn't broken by `anyfs_u8.c` / `host_proxy.c` / `03-winxp-strtok.patch`.
  - Check `git status` is clean, `/opt/msys2-cross` untouched, nothing pushed, no GHA dispatched.
