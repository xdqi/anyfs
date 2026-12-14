# Distribution

## Targets

| Platform | Arch          | Toolchain                                                              |
| -------- | ------------- | ---------------------------------------------------------------------- |
| Linux    | amd64         | `zig cc` 0.17.1, target `x86_64-linux-gnu.2.11` (glibc ≥ 2.11, x86-64 baseline); LKL kernel half on the host `gcc` |
| Windows  | i386 (Win32)  | `i686-w64-mingw32-` cross (Windows XP SP3 overlay sysroot via `fetch_sysroot.sh mingw32` / `build_mingw32_sysroot.sh` + XP-clean MSYS2 base libs + binutils-2.47 patches) |
| Windows  | x86_64 (Win64)| `x86_64-w64-mingw32-` cross (MSYS2 headers/libs + binutils-2.47 patches)|
| macOS    | arm64, x86_64 | `zig cc` 0.17.1, `aarch64-macos.11.0` / `x86_64-macos.10.13`; LKL kernel = the ELF kernel converted to `liblkl-kernel.dylib` (see [macos.md](macos.md)) |

The mingw targets need the patched binutils-2.46 (LKL weak-symbol fixes) installed
into `$BINUTILS_DIR` (default `$HOME/binutils-gdb/build-combined/install/bin`). The
2.25.1 binutils shipped under `linux/tools/lkl/bin/` is below the 2.30 minimum kernel
6.13+ Kconfig requires, so `scripts/gen_lkl_config.sh` writes absolute `LD`/`AR`/etc.
paths into each per-target `Makefile.conf` to force the patched binutils.

linux-amd64 builds every artifact with `scripts/lib/zig-cc` (a wrapper around
`zig cc -target x86_64-linux-gnu.2.11` that undoes zig's non-gcc defaults; see the
header of `scripts/lib/zig-cc.sh`), so neither the build host's glibc nor its CPU
(GitHub's runners are x86-64-v3 images) reaches the output. The exception is the
LKL kernel: it is freestanding and stays on the host gcc with
`KCFLAGS=-march=x86-64`; `scripts/lib/lkl-linux-cc.sh` sends the whole kernel
sub-make to gcc and tools/lkl to zig. Third-party libraries come from a static
sysroot (`scripts/build_linux_sysroot.sh`), and `scripts/check_linux_abi.sh`
gates every shipped ELF. Code loaded into Electron (`anyfs_native.node`,
`drivelist.node`) targets `x86_64-linux-gnu.2.25`, Electron 45's own floor, with
libc++ linked statically.

## Binary naming

Every shipped executable uses the `anyfs-` prefix:

| Source target          | Distributed name      |
| ---------------------- | --------------------- |
| `anyfs-ksmbd`          | `anyfs-ksmbd[.exe]`   |
| `anyfs-nfsd`           | `anyfs-nfsd[.exe]`    |
| `anyfs-fuse`           | `anyfs-fuse` (Linux)  |
| `anyfs-winfsp`         | `anyfs-winfsp.exe`    |
| `anyfs-lspart`         | `anyfs-lspart[.exe]`  |

The retired binaries (`anyfs-shell`, `anyfs-gui`, the 7-Zip plugin) are not part of
any distribution.

## Layout

### Linux (`anyfs-reader-<version>-linux-amd64.tar.gz`)

```
anyfs-reader/
├── bin/
│   ├── anyfs-ksmbd        (RUNPATH = $ORIGIN/../lib)
│   ├── anyfs-nfsd
│   ├── anyfs-lspart
│   └── anyfs-fuse         (when built)
└── lib/
    ├── liblkl.so                  (LKL kernel + host library)
    └── libanyfs-qemublk.so        (QEMU block layer)
```

The binaries link LKL and the QEMU block layer statically; the two libraries are
shipped for embedders.

System dependencies: only glibc ≥ 2.11 (`libc`, `libm`, `libpthread`, `librt`,
`libdl`) on x86-64. glib, zlib, zstd, bzip2, libblkid, libaio, liburing, libfuse3,
OpenSSL and curl are linked statically from the sysroot. `anyfs-fuse` uses the
host's `/usr/bin/fusermount3` when not run as root. HTTPS images use the host's CA
bundle (OpenSSL's `/etc/ssl` defaults, or `SSL_CERT_FILE`, which anyfs points at
the RHEL/SUSE bundle when that is what exists).

### Windows (`anyfs-reader-<version>-win32.tar.gz` / `…-win64.tar.gz`)

```
anyfs-win{32,64}/
├── anyfs-ksmbd.exe
├── anyfs-nfsd.exe
├── anyfs-lspart.exe
├── anyfs-winfsp.exe       (Win32 only, requires WinFSP installed system-wide)
├── liblkl.dll
├── libanyfs-qemublk.dll
├── libglib-2.0-0.dll
├── libintl-8.dll
├── libiconv-2.dll
├── libpcre2-8-0.dll
├── libbz2-1.dll
├── libzstd.dll
├── zlib1.dll
├── libwinpthread-1.dll
├── libgcc_s_*.dll
└── libstdc++-6.dll
```

`libslirp-*.dll` is **not** shipped: `anyfs-ksmbd` and `anyfs-nfsd` use the
`host_proxy` TCP splice, and no other distributed binary imports slirp.

### macOS (`anyfs-reader-<version>-macos-<arm64|x86_64>.tar.gz`)

```
anyfs-reader-<version>-macos-<arch>/
├── bin/anyfs-ksmbd
├── bin/anyfs-nfsd
├── bin/anyfs-lspart
├── bin/anyfs-fuse          (when built; needs macFUSE installed by the user)
└── lib/liblkl-kernel.dylib
```

Everything else is linked statically. The tools find the kernel through
`LC_RPATH @loader_path/../lib`. `scripts/package_macos.sh` writes the tarball after
`scripts/macho/check_macho.sh` passes on every file. Build steps, the toolchain rules and
the runtime test bundle are in [macos.md](macos.md).

## Build Configuration

### Backend selection

Distribution builds enable **QEMU block backend only** (covers raw/qcow2/vmdk/vdi/vhd
etc.). The GIO and raw-only backends are not part of the dist set — they exist as
build options for development.

### LKL kernel config

`scripts/gen_lkl_config.sh` generates `lkl-<target>/.config` plus
`tools/lkl/Makefile.conf` and `tools/lkl/include/lkl_autoconf.h` for each requested
target. The overlay enables:

- ext2/ext3/ext4 (incl. journal), xfs, btrfs, vfat/exfat, ntfs3, f2fs, squashfs,
  iso9660, udf, hfsplus, minix, reiserfs, jfs, nilfs2, erofs (plus 15+ more — see
  the script).
- proc, sysfs, debugfs (LKL internals).
- nfsd v4 + ksmbd (server features).
- `CONFIG_DEBUG_INFO_NONE=y` to keep `liblkl.so` around 20 MiB.

**Do not edit `arch/lkl/configs/defconfig` or anything under `~/linux/` directly** —
all anyfs-specific overrides live in `gen_lkl_config.sh`'s `apply_common_config()`
overlay. Editing the kernel tree leaks state across targets.

### QEMU shared library

The shipped `libanyfs-qemublk.{so,dll}` bundles QEMU's `libblock.a`, `libqemuutil.a`,
`libio.a`, `libqom.a`, `libcrypto.a`, `libauthz.a`, and `libevent-loop-base.a` into a
single shared object.

Prereqs: QEMU is built with `-fPIC` + `b_pie=false` (linux-amd64: configure's
`--disable-pie`), and `util/fdmon-poll.c` is
patched to drop the `static` from its `static __thread` declarations. GCC always
uses local-exec TLS for `static __thread`, which produces `R_X86_64_TPOFF32`
relocations that cannot live in a shared library.

```bash
scripts/build_qemu.sh --targets=linux-amd64
# → <qemu_src>/build-anyfs-linux-amd64/libanyfs-qemublk.so
```

Internals of the merge (handled by `scripts/build_qemu.sh`; linux-amd64 links with
`scripts/lib/zig-cc` against the static sysroot, with `-z defs` so a symbol missing
at the glibc floor fails the link):

```bash
zig-cc -shared -o libanyfs-qemublk.so \
    -Wl,--whole-archive libblock.a \
    -Wl,--no-whole-archive \
    -Wl,--start-group libqemuutil.a libio.a libqom.a libcrypto.a libauthz.a \
                      libevent-loop-base.a -Wl,--end-group \
    $(pkg-config --static --libs glib-2.0 gthread-2.0 zlib libzstd libcurl liburing) \
    -laio -lbz2 -lm -Wl,-z,defs
```

Use `--whole-archive` only on `libblock.a` — pulling `libqemuutil.a` whole forces
QMP command registration, which in turn drags in symbols only the full system
emulator provides. The remaining archives go in `--start-group` to resolve the
circular dependencies between them.

## Build Steps

### Phase 0 — linux-amd64 toolchain and sysroot

```bash
./scripts/fetch_zig.sh            # pinned zig → ~/zig-<version> (build.config.toml)
./scripts/build_linux_sysroot.sh  # static deps → ~/.cache/anyfs-linux-sysroot/…
```

### Phase 1 — LKL kernels (one tree per target)

```bash
cd ~/anyfs-reader
./scripts/gen_lkl_config.sh \
    --linux=${LINUX_SRC} \
    --targets=linux-amd64,mingw32,mingw64
./scripts/build_lkl.sh \
    --linux=${LINUX_SRC} \
    --targets=linux-amd64,mingw32,mingw64 \
    -j$(nproc)
```

Outputs: `lkl-<target>/tools/lkl/lib/liblkl.{a,so,dll}` for each requested target.

### Phase 2 — QEMU shared library

```bash
./scripts/build_qemu.sh \
    --targets=linux-amd64,mingw32,mingw64 \
    --qemu-src=$HOME/qemu
```

Produces `~/qemu/build-anyfs-<target>/libanyfs-qemublk.{so,dll}`.

### Phase 3 — anyfs-reader binaries

```bash
./scripts/build_anyfs.sh \
    --targets=linux-amd64,mingw32,mingw64 \
    --components=core,server,fuse \
    --qemu-root=$HOME/qemu \
    --ksmbd-root=$HOME/ksmbd-tools \
    --winfsp-root=$HOME/winfsp \
    -j$(nproc)
```

Per target this drives:

- `meson setup build-anyfs-<target>` with the right `lkl_dist`, `enable_*`, and
  cross-file flags.
- `meson compile -C build-anyfs-<target>`.

Missing optional inputs (no ksmbd-tools, no WinFSP, …) skip the affected
components with a warning rather than failing the whole build.

### Phase 4 — Package

```bash
# Linux (runs check_linux_abi.sh 2.11 on every ELF before writing the tarball)
./scripts/package_linux.sh build-anyfs-linux-amd64
# /tmp/anyfs-reader-<YYYYMMDD>-linux-amd64.tar.gz

# Win32
./scripts/package_mingw64.sh --target=mingw32 0.1.0
# /tmp/anyfs-reader-0.1.0-win32.tar.gz

# Win64
./scripts/package_mingw64.sh 0.1.0
# /tmp/anyfs-reader-0.1.0-win64.tar.gz
```

Each script dereference-copies the binaries, strips them, sets `RUNPATH=$ORIGIN`
on Linux, and tars the output.

## Runtime Dependency Matrix

### Linux

| Library                 | Source       | Notes                                |
| ----------------------- | ------------ | ------------------------------------ |
| `liblkl.so`             | self-built   | LKL kernel + nfsd + ksmbd            |
| `libanyfs-qemublk.so`   | self-built   | QEMU block layer                     |
| glibc ≥ 2.11            | system       | the only system dependency           |

### Windows

| DLL                     | Source              |
| ----------------------- | ------------------- |
| `liblkl.dll`            | self-built (mingw)  |
| `libanyfs-qemublk.dll`  | self-built (mingw)  |
| `libglib-2.0-0.dll`     | MSYS2 cross         |
| `libintl-8.dll`         | MSYS2 cross         |
| `libiconv-2.dll`        | MSYS2 cross         |
| `libpcre2-8-0.dll`      | MSYS2 cross         |
| `libbz2-1.dll`          | MSYS2 cross         |
| `libzstd.dll`           | MSYS2 cross         |
| `zlib1.dll`             | MSYS2 cross         |
| `libwinpthread-1.dll`   | mingw-w64 runtime   |
| `libgcc_s_*.dll`        | mingw-w64 runtime   |
| `libstdc++-6.dll`       | mingw-w64 runtime   |

WinFSP must be installed system-wide (`winfsp.msi` from <https://winfsp.dev>) before
running `anyfs-winfsp.exe`.

## Desktop app (Electron)

The desktop app (`ts/examples/electron-demo`) ships as one archive per platform/arch,
built by `.github/workflows/electron.yml` from the artifacts that `linux.yml`
(`anyfs-native-linux-x64`), `mingw64.yml` (`anyfs-native-win32-x64`, `anyfs-native-win32-ia32`),
`macos.yml` (`anyfs-native-darwin-<arch>`, `drivelist-darwin-<arch>`) and `wasm.yml`
(`anyfs-web-dist`) produced for the same commit. No kernel or wasm build runs in that workflow.

| Archive | Contents |
| ------- | -------- |
| `anyfs-electron-<version>-linux-x64.tar.gz` | Official Electron 45 runtime, `resources/app/` (bundled main process), `resources/renderer/` (web UI + wasm fallback), `resources/native/`: `anyfs_native.node` (LKL, QEMU block layer, glib, libblkid, curl/OpenSSL, zstd/bzip2/zlib linked statically; glibc 2.25 floor) and `drivelist.node` |
| `anyfs-electron-<version>-windows-<x64\|ia32>.zip` | `Alex313031/electron-legacy` v44 runtime (selected by `scripts/electron-version.mjs --platform=win32`), `resources/app/`, `resources/renderer/`, and `resources/native/` holding `anyfs_native.node`, `drivelist.node`, `liblkl.dll`, `libanyfs-qemublk.dll` and the MSYS2 DLLs they import |
| `anyfs-electron-<version>-macos-<arm64\|x64>.zip` | Official Electron 45 runtime in `anyfs-demo.app`, with `Contents/Resources/native/` holding `anyfs_native.node`, `liblkl-kernel.dylib` (see [macos.md](macos.md)) and `drivelist.node`; signed ad hoc |

`<version>` is `sha-<short commit>` for builds of `main` and `X.Y.Z` for a `vX.Y.Z` tag.
Each archive has a `.sha256` next to it; a release also carries `SHA256SUMS` for all of
them. Nothing is signed with a publisher identity: no Authenticode signature on Windows; on
macOS an ad hoc signature (needed to run at all on Apple silicon) and no notarization.

`drivelist.node` comes from [xdqi/drivelist-anyfs](https://github.com/xdqi/drivelist-anyfs)
(a fork of balena's drivelist that adds partition details), pinned to one commit in
`ts/examples/electron-demo/scripts/fetch-drivelist.sh`. Linux and Windows build it next to
the anyfs addon (`scripts/build-drivelist-win.sh` cross-builds both `x64` and `ia32`
against `electron-legacy` headers); macOS builds it on a macOS runner, because it links
Apple's Disk Arbitration framework.

Runtime floors are Electron's, not the C libraries': Linux x64 with glibc 2.25 and the
desktop libraries Chromium needs (GTK 3, NSS, libgbm); Windows x64/ia32 on `electron-legacy`
(older-Windows Electron shell; note that the bundled QEMU/addon DLLs still import a few
Win8+ kernel/path APIs such as `WaitOnAddress` and `PathCchSkipRoot`); macOS 13 (Ventura).
The CLI tarballs keep their lower floors (glibc 2.11; macOS 11.0 arm64 and 10.13 x86_64).

Every package is checked before it is uploaded (`scripts/verify-package.sh`: both addons
present, binary format and architecture, glibc gate on Linux, complete DLL closure on
Windows, the Mach-O gate of `stage-native-macos.sh` on macOS, drivelist bundled into the
main process) and then run on a runner of its own OS (Ubuntu 26.04, Windows Server 2025,
macOS 15 on Apple silicon and on Intel):

- a headless pass that loads the staged addon, opens a qcow2 GPT fixture, checks partition
  types, filesystems and labels, mounts the ext4 partition, hashes a 3 MiB file and halts
  the kernel;
- a headless drive listing through the staged `drivelist.node`, which must report the
  runner's disks with partition filesystems and mountpoints;
- a Playwright pass that drives the packaged GUI on the native backend, including the
  *Open system drive* dialog;
- virtual block device I/O: the job attaches the device fixture (`tests/macos/make-fixtures.sh`'s
  `parts.img`, reference data in `tests/macos/reference/`) as a read-only disk it creates
  itself — Linux `losetup --read-only` (and a read-only `qemu-nbd` export for the GUI, since
  drivelist hides loop devices), Windows `Mount-DiskImage -Access ReadOnly` of a VHDX, macOS
  `hdiutil attach -readonly -nomount` — using `scripts/ci/test-device.{sh,ps1}`, which take the
  device only from the attach command's answer and verify it against the image. Then: the app
  without access to the device must fail with a permission error (Linux/macOS: root-owned
  0600 nodes; Windows: a restricted non-admin token); with access it reads the partitions and
  hashes the reference files (macOS also through `/dev/rdiskN`); the GUI opens the device's
  whole-disk row and its partition row in *Open system drive*; and the CLI tools
  (`tests/device/run-cli-device-tests.sh`) list it and serve it over SMB and NFS (no NFSv4
  client on Windows). On detach the image's SHA-256 must be unchanged.

Not tested: physical external disks, and reading the runners' own disks (they are only
listed).

macOS packages are assembled on Linux and signed on the Mac runner (`sign-macos.sh`) before
the archive is written, so the tests run on the zip a user downloads.

**Releases.** Tag a commit that was the head of a push to `main` (so its `linux`,
`mingw64`, `wasm` and `macos` runs exist) with `vX.Y.Z` and push the tag; `electron.yml`
packages that commit and attaches the archives and `SHA256SUMS` to the `vX.Y.Z` GitHub
release, creating it if needed (a tag containing `-` makes a prerelease). If the tag is
pushed while those runs are still going, re-run the workflow once they finish.
