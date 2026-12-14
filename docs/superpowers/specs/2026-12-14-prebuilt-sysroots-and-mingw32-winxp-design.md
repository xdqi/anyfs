# 统一预编译 Sysroot 与 `mingw32` 全栈 Windows XP SP3 兼容设计文档

- **日期**：2026-12-14
- **状态**：已确认设计（待审阅后进入实施计划）
- **范围**：
  1. 将 `wasm`、`linux`、`macos`、`mingw32` 四套在 Linux 主机上交叉/静态构建的第三方依赖 sysroot 统一收口为「源码配方 + 按需发布 GitHub Release + 统一拉取脚本」模式（方案 A）；
  2. 将 `mingw32`（`i686` / `ia32`）全部产物——CLI 工具（`anyfs-lspart.exe`、`anyfs-ksmbd.exe`、`anyfs-nfsd.exe`）、`liblkl.dll`、`libanyfs-qemublk.dll`、Electron 原生插件（`anyfs_native.node`、`drivelist.node`）及其运行时 DLL 闭包——统一兼容至 **Windows XP SP3（NT 5.1）**。

---

## 背景与目标

### 1. 现有痛点
- **Sysroot 构建耗时且易失效**：当前仅 `wasm` 使用预编译 Release（`.github/workflows/wasm-sysroot.yml` + `scripts/fetch_wasm_sysroot.sh`）；`linux` 和 `macos`（`arm64` + `x86_64`）依赖 `actions/cache@v6` 且 cache key 绑定 `build.config.toml`，改任何配置或缓存淘汰后需在 CI 现编 10–15 分钟；`mingw32` 将自编 GLib 塞入 `/opt/msys2-cross` 缓存并绑定 `mingw64.yml` 全文，极易触发整套重建。
- **`mingw32` 目标面向旧版 Windows**：项目已通过 `electron-legacy v44.12.2`（`ia32`）支持老旧 32 位 Windows，但当前 `mingw32` 构建链仍沿用 MSYS2 默认的 Vista/Win7 运行库（`libwinpthread-1.dll`、`libcurl-4.dll`、`libcrypto-3.dll`、`libssl-3.dll`、`libzstd.dll`）与 GLib 2.90.2，包含 `GetTickCount64`、`SRWLOCK`、`CONDITION_VARIABLE`、`BCryptGenRandom`、`WSAPoll`、`strtok_s`、`SHGetKnownFolderPath` 等后 XP 导入，无法在 Windows XP SP3 加载。

### 2. 设计目标与非目标
- **目标**：
  - 统一四套 sysroot 的发布、拉取、manifest 校验与 `.pc` 路径重定位基础设施，保持各目标独立 Release Tag（兼容现有 `wasm-sysroot-r1..r4`）；
  - 通过独立的 `mingw32` Windows XP Overlay Sysroot + 静态 `libwinwrap.a` + 最小自有代码适配，在不退回旧版 GLib/QEMU、不污染 `/opt/msys2-cross`、不修改 `drivelist-anyfs` 仓库的前提下，实现全量 `mingw32` 产物 PE32 Subsystem ≤ `5.01`、零后 XP 静态导入；
  - 新增自动化 PE32 门禁 `scripts/check_winxp_abi.sh` 并在本地完成 32 位 Wine XP 模式端到端验证。
- **非目标**：
  - `mingw64`（`x86_64`）维持 Windows 7 SP1（NT 6.1）及 `msys2-cross` pacman 依赖不变，不新建 `mingw64` overlay；
  - `macos` 的可选 `macfuse` 桩（`build_macos_sysroot.sh --only=macfuse`）维持本地按需构建，不纳入 Release tarball；
  - 不修改宿主机 `/opt/msys2-cross`；本地验证期间不推送远端、不触发 GitHub Actions。

---

## 第一部分：统一预编译 Sysroot 基础设施（方案 A）

### 1. 目标矩阵与目录约定

所有四套 sysroot 均在 `ubuntu-26.04` 上构建，拉取后统一落盘至仓库根目录下的 `.toolchain/`（已 `.gitignore`）：

| Target | 源码构建脚本 | Manifest 清单 | 默认 Release Tag | Release Asset 文件名 | 默认本地安装路径 |
|---|---|---|---|---|---|
| `wasm` | `scripts/build_wasm_sysroot.sh` | `scripts/lib/wasm_sysroot.manifest` | `wasm-sysroot-r4` | `wasm-sysroot-linux.tar.xz` | `.toolchain/wasm-sysroot` |
| `linux` | `scripts/build_linux_sysroot.sh` | `scripts/lib/linux_sysroot.manifest` | `linux-sysroot-r1` | `linux-sysroot-x86_64.tar.xz` | `.toolchain/linux-sysroot` |
| `macos` | `scripts/build_macos_sysroot.sh` | `scripts/lib/macos_sysroot.manifest` | `macos-sysroot-r1` | `macos-sysroot-arm64.tar.xz`、`macos-sysroot-x86_64.tar.xz` | `.toolchain/macos-sysroot/arm64`、`.toolchain/macos-sysroot/x86_64` |
| `mingw32` | `scripts/build_mingw32_sysroot.sh` | `scripts/lib/mingw32_sysroot.manifest` | `mingw32-sysroot-r1` | `mingw32-sysroot-i686.tar.xz` | `.toolchain/mingw32-sysroot` |

### 2. 版本钉定与统一拉取脚本

#### 2.1 集中管理 Tag Pin（`scripts/lib/sysroot_tags.sh`）
新增单一真相源文件 `scripts/lib/sysroot_tags.sh`，供 `fetch_sysroot.sh` 与 `sysroots.yml` 共同读取，并允许同名环境变量覆盖：

```bash
WASM_SYSROOT_TAG="${WASM_SYSROOT_TAG:-wasm-sysroot-r4}"
LINUX_SYSROOT_TAG="${LINUX_SYSROOT_TAG:-linux-sysroot-r1}"
MACOS_SYSROOT_TAG="${MACOS_SYSROOT_TAG:-macos-sysroot-r1}"
MINGW32_SYSROOT_TAG="${MINGW32_SYSROOT_TAG:-mingw32-sysroot-r1}"
```

#### 2.2 统一拉取脚本（`scripts/fetch_sysroot.sh`）
用法：

```sh
./scripts/fetch_sysroot.sh <wasm|linux|macos|mingw32|all> [--arch=arm64|x86_64] [--from-dir=DIR]
```

行为规范：
1. **目标解析**：`macos` 未指定 `--arch` 时依次拉取 `arm64` 与 `x86_64`；`all` 依次拉取全部四个目标。`--from-dir=DIR` 支持从本地目录读取预打包的 `.tar.xz`（用于无网络本地测试解压、manifest 校验与路径重定位）。
2. **命中跳过**：检查目标目录中 `.release-tag` 内容与期望 tag 一致，且 manifest 中列出的全部库/DLL 文件均存在时，直接打印已就绪并退出 0。
3. **下载解压与校验**：
   - 默认下载 URL：`https://github.com/xdqi/anyfs/releases/download/<tag>/<asset>`（`curl -fsSL --retry 3`）；
   - 清空并重建目标目录后 `tar -xJf` 解压，随后执行与构建脚本一致的 manifest 完整性检查：若 manifest 行包含 `/`，检查 `<dest>/<line>`（如 `mingw32` 的 `bin/libwinpthread-1.dll`、`lib/libwinwrap.a`）；若不含 `/`，沿用既有约定检查 `<dest>/lib/<line>`（兼容现有 `wasm`/`linux`/`macos` 清单）。
4. **路径重定位**：
   - 遍历 `<dest>/lib/pkgconfig/*.pc`，提取每份 `.pc` 首行 `prefix=` 对应的构建期旧前缀，将该旧前缀全局替换为 `<dest>`；
   - 遍历 `<dest>/bin/*-config`（如 `curl-config`、`pcre2-config` 等可执行文本脚本），同样替换记录的旧 `prefix`；
   - 写入 `<dest>/.release-tag`。
5. **向后兼容**：保留 `scripts/fetch_wasm_sysroot.sh` 作为薄包装，直接 `exec "$SCRIPT_DIR/fetch_sysroot.sh" wasm "$@"`，继续兼容已有调用与文档。

### 3. 配置发现与体检集成

- **`build.config.toml`**：在 `[paths]` 下新增 `mingw32_sysroot = ""`（并更新 `linux_sysroot`/`macos_sysroot` 注释说明 `.toolchain/` 优先行为）。
- **`scripts/lib/config.sh`**：四个 sysroot 统一按三级优先级解析：
  1. 显式配置（`build.user.toml` 或 `ANYFS_PATHS_<TARGET>_SYSROOT` 环境变量）始终优先；
  2. 已拉取或本地构建好的 `<repo>/.toolchain/<target>-sysroot`（存在 `lib` 或对 macOS 存在 `arm64/lib` / `x86_64/lib` 时生效）；
  3. 历史默认路径回退：
     - `wasm` → `<repo>/wasm-sysroot`
     - `linux` → `${XDG_CACHE_HOME:-$HOME/.cache}/anyfs-linux-sysroot/x86_64-linux-gnu.2.11`
     - `macos` → `${XDG_CACHE_HOME:-$HOME/.cache}/anyfs-macos-sysroot`
     - `mingw32` → `<repo>/.toolchain/mingw32-sysroot`
  - 同时导出 `ANYFS_PATHS_MINGW32_SYSROOT`。
- **`scripts/doctor.sh`**：扩展检查项，支持检查 `wasm`、`linux`、`macos`（`arm64`/`x86_64`）与 `mingw32` 的 manifest 完整性，缺失时明确提示运行 `scripts/fetch_sysroot.sh <target>` 或对应 `scripts/build_*_sysroot.sh`。

### 4. 统一发布 Workflow（`.github/workflows/sysroots.yml`）

取代原 `.github/workflows/wasm-sysroot.yml`，仅支持 `workflow_dispatch` 手动触发：
- **输入参数**：
  - `target`（choice：`wasm`、`linux`、`macos`、`mingw32`、`all`）
  - `tag`（string，可选：单目标时覆盖默认 tag，如 `mingw32-sysroot-r2`；留空或 `target=all` 时自动从 `scripts/lib/sysroot_tags.sh` 读取对应默认 tag）
- **并行 Job 结构**（全部运行于 `ubuntu-26.04`，`permissions: contents: write`）：
  1. `wasm`：安装 `emsdk 7.0.5` + `util-linux v2.42.4` → `SYSROOT="$PWD/out-sysroot" ./scripts/build_wasm_sysroot.sh` → 清理 `lib/*.la` → 打包 `wasm-sysroot-linux.tar.xz` → 发布。
  2. `linux`：安装 `fetch_zig.sh` → `SYSROOT="$PWD/out-sysroot" ./scripts/build_linux_sysroot.sh` → 清理 `lib/*.la` → 打包 `linux-sysroot-x86_64.tar.xz` → 发布。
  3. `macos`：使用矩阵 `arch: [arm64, x86_64]` 并行跑 `SYSROOT="$PWD/out-sysroot" ./scripts/build_macos_sysroot.sh --arch=${{ matrix.arch }}` 并清理 `lib/*.la`，上传两个 `.tar.xz` 中间产物，由汇合 job `macos-release` 一次性创建同一个 `macos-sysroot-rN` Release 挂载双架构资产。
  4. `mingw32`：从 `msys.kosaka.moe/repo/bootstrap.tar.xz` 装入最小 `mingw32` 工具链与构建依赖 → `SYSROOT="$PWD/out-sysroot" ./scripts/build_mingw32_sysroot.sh` → 清理 `lib/*.la` → 自检 `check_winxp_abi.sh` → 打包 `mingw32-sysroot-i686.tar.xz` → 发布。
- **Release 规范**：统一使用 `gh release create "$TAG" ... --target "$GITHUB_SHA" --latest=false`，避免 sysroot 抢占仓库 `Latest` Release 标签。若 `target=all` 时某个 tag 已存在于远端，则跳过该目标而非报错中断。

### 5. 消费端 CI 切换与零红灯过渡策略

- **目标态 CI 变更**：
  - `.github/workflows/linux.yml`：移除 `Cache linux sysroot` 与 `Build linux sysroot`，替换为 `./scripts/fetch_sysroot.sh linux`；同时 `qemu-linux-amd64-zig-*` cache key 改依赖 `scripts/lib/sysroot_tags.sh` 而非 `build_linux_sysroot.sh`。
  - `.github/workflows/macos.yml`：移除 `Cache macOS sysroot` 与 `macOS dependency sysroot`，替换为 `./scripts/fetch_sysroot.sh macos --arch=${{ matrix.arch }}`。
  - `.github/workflows/wasm.yml`：保持拉取流程，指向 `./scripts/fetch_sysroot.sh wasm`（或沿用兼容包装 `fetch_wasm_sysroot.sh`）。
  - `.github/workflows/mingw64.yml`（`build-mingw32` job）：
    - `msys-pacman` 仅安装 `msys-cross-mingw32-{binutils,gcc,pkgconf}` 和 `mingw-w64-i686-{zlib,bzip2,pcre2,gettext-runtime}`（去掉 `curl`、`zstd`、`libffi`）；
    - 移除 `build_glib_mingw32.sh` 调用，cache key 不再绑定 `build_glib_mingw32.sh` 与 `sysroot_sources.sh`（QEMU 缓存 key 改绑 `scripts/lib/sysroot_tags.sh`）；
    - 新增一步 `./scripts/fetch_sysroot.sh mingw32`，并将后续 `pkg-config --modversion glib-2.0` 体检改在拉取后附带 `PKG_CONFIG_LIBDIR` 运行；LKL / QEMU / anyfs / addon 构建自动消费 `.toolchain/mingw32-sysroot`。
  - 文档同步：更新 `docs/wasm-sysroot.md` 的各目标供给表与发布步骤，指向新的 `sysroots.yml` 与 `fetch_sysroot.sh`。
- **推送发布顺序（避免首次推送因 Release 尚未生成导致 `on: push` CI 失败）**：
  - 将「消费端 CI 切换至 `fetch_sysroot.sh`」保持为独立末尾提交（或等首批推送时先推 `sysroots.yml` + 配方脚本 + XP 改造提交 → 手动 `gh workflow run sysroots.yml -f target=all` 发布首批 Release → 再推消费端 CI 切换提交）。

---

## 第二部分：`mingw32` 独立 Windows XP Overlay Sysroot

### 1. 架构分层与 MSYS2 边界

`mingw32` 依赖严格分为两层，**Overlay 路径在头文件、库文件、`pkg-config`、DLL 收集四处全部优先于 MSYS2**：

1. **基础层（只读，来自 `msys2-cross`）**：
   - 工具链：`i686-w64-mingw32-{gcc,g++,ar,ld,objdump,strip,windres,pkg-config}`
   - 经 PE 导入表实测零后 XP 导入的运行库：`zlib1.dll`、`libbz2-1.dll`、`libpcre2-8-0.dll`、`libintl-8.dll`、`libiconv-2.dll`
   - （仅构建 `mingw32-sysroot` 期间临时安装 `mingw-w64-i686-libffi` 以满足 GLib `meson setup` 探测；运行时不依赖、不打包。）
2. **XP Overlay 层（`$ANYFS_PATHS_MINGW32_SYSROOT`，默认 `.toolchain/mingw32-sysroot`）**：
   - 由 `scripts/build_mingw32_sysroot.sh` 按顺序从钉定源码构建以下 6 个组件；
   - 取代并删除原 `scripts/build_glib_mingw32.sh`。

### 2. 新增源码钉定（`scripts/lib/sysroot_sources.sh`）

复用现有 `ZSTD_V=1.6.0`、`GLIB_V=2.90.2`、`OPENSSL_V=4.1.1`、`CURL_V=8.24.0`，补充两项 `mingw32` 专用源码 pin（SHA-256 在实现阶段下载校验后写入）：
- **`WINWRAP_V=0.5.5`**（`Alex313031/winwrap` 固定 commit `7a58069efad9`，BSD-3-Clause）
- **`MINGW_W64_V=14.0.0`**（SourceForge / GitHub `mingw-w64` v14.0.0 release tarball，与 `msys2-cross` 头文件主版本一致）

### 3. 六个组件构建规格

按严格依赖顺序构建：

1. **`libwinwrap.a`（`Alex313031/winwrap v0.5.5`）**：
   - 命令：`make CROSS=i686-w64-mingw32- static`（上游 `GNUmakefile` 使用 `-std=c++17 -fno-exceptions -fno-rtti -D_WIN32_WINNT=0x0501`，不依赖 `libstdc++`）。
   - 安装：`lib/libwinwrap.a`。
   - **必须静态链接而非动态 `winwrap.dll` 的三个原因**：
     1. `electron-legacy v44.12.2` 目录自带旧版 `winwrap.dll`（`v0.5.2`），若动态链接会被宿主遮蔽或产生版本冲突；
     2. `src/crt/crt_secure.cc`（`strcpy_s`、`wcscpy_s`、`strncpy_s`、`wcsncpy_s`、`strcat_s`、`wcscat_s`、`strncat_s`、`wcsncat_s`、`swprintf_s`、`vswprintf_s`、`_wsplitpath_s`）仅通过静态重定向表 `_winwrap_static_redirects` 生效，`winwrap.def` 不导出任何 `*_s`；
     3. 已核查本栈全部边界：`liblkl.dll`、`libanyfs-qemublk.dll`、`libglib-2.0-0.dll`、`anyfs_native.node`、`drivelist.node` 及 CLI 之间不跨 DLL 共享 `SRWLOCK`/`CONDITION_VARIABLE`/`FLS`/`PTP_TIMER` 句柄；LKL `nt-host.c` 使用真实 OS 线程（`CreateThread`）而非 Fiber，与 `winwrap/src/fls.cc` 语义完全一致。

2. **`winpthreads`（`mingw-w64 v14.0.0`）**：
   - 构建子目录 `mingw-w64-libraries/winpthreads`：
     `./configure --host=i686-w64-mingw32 --prefix="$SYSROOT" --with-winnt=0x0501 --enable-shared --enable-static CFLAGS="-O2" LDFLAGS="-static-libgcc -Wl,--subsystem,windows:5.01"`
   - 上游源码在 `_WIN32_WINNT < 0x0600` 下已内置 `GetProcAddress("GetTickCount64")` 回退并设 PE Subsystem `5.01`。
   - 产物：`bin/libwinpthread-1.dll`、`lib/libwinpthread.dll.a`、`lib/libpthread.a`、`lib/libwinpthread.a`，并将 `pthread.h`、`pthread_compat.h`、`pthread_time.h`、`pthread_unistd.h`、`sched.h`、`semaphore.h` 装入 `include/`，确保与运行时 DLL 的 `nanosleep32`/`clock_gettime64` ABI 绝对一致。

3. **`libzstd.a`（`zstd 1.6.0`，静态单线程）**：
   - MSYS2 现成 `libzstd.dll` 实测导入了 4 个 Vista `CONDITION_VARIABLE` 符号；本 overlay 以纯 C 单线程静态方式编译（不传 `-DZSTD_MULTITHREAD`），彻底消除 `libzstd.dll`。
   - 产物：`lib/libzstd.a`、`include/zstd*.h`、`include/zdict.h`、`lib/pkgconfig/libzstd.pc`（仅导出 `-L${libdir} -lzstd`）。

4. **`OpenSSL 4.1.1`（静态 `libcrypto.a` + `libssl.a`）**：
   - 配置：`perl ./Configure mingw --cross-compile-prefix=i686-w64-mingw32- --prefix="$SYSROOT" --libdir=lib --openssldir=/etc/ssl no-shared no-module no-tests no-docs no-apps -D_WIN32_WINNT=0x0501`
   - 源码在 `< 0x0600` 下自动退回 `CryptGenRandom`（`rand_win.c`）、`ConvertThreadToFiber`（`async_win.c`）与 `CRITICAL_SECTION`（`threads_win.c`）。
   - 产物：`lib/libcrypto.a`、`lib/libssl.a`、`include/openssl/`、`lib/pkgconfig/{libcrypto,libssl,openssl}.pc`。

5. **`curl 8.24.0`（静态极简 `libcurl.a`）**：
   - 配置与 Linux/macOS sysroot 保持一致：`--host=i686-w64-mingw32 --disable-shared --enable-static --with-openssl="$SYSROOT" --with-zlib="$MSYS_SYSROOT" --without-ca-bundle --without-ca-path --with-ca-fallback --without-ca-embed --disable-openssl-auto-load-config` 并关闭 `ldap/ldaps/rtsp/dict/telnet/tftp/pop3/imap/smtp/gopher/mqtt/smb/manual/docs` 及 `libpsl/libidn2/brotli/zstd/nghttp2/nghttp3/ngtcp2/quiche/libssh/libssh2/libgsasl/libuv`（HTTP/HTTPS/FTP/FTPS 全部保留，满足 QEMU `CURLOPT_PROTOCOLS_STR` 校验，且保留 Windows 原生 CA `CURLSSLOPT_NATIVE_CA`）。
   - 编译保持 `_WIN32_WINNT=0x0600`（绕过 `lib/curl_setup.h:158` 硬门槛），并应用补丁 **`patches/sysroot/curl-8.24.0-winxp-compat.patch`**：
     1. `lib/curlx/winapi.c`：`BCryptGenRandom` 改为动态 `LoadLibraryA("bcrypt.dll")` + `GetProcAddress`，失败时回退至 `advapi32` `CryptAcquireContextA` + `CryptGenRandom`（同时在配置/链接层移除 `-lbcrypt`）；
     2. 动态 `GetProcAddress("iphlpapi.dll", "if_nametoindex")`（失败返回 `0`，保留 IPv6 scope-id 优雅降级）。
     （`curl` 其余 `SRWLOCK`/`InitializeCriticalSectionEx`/`*_s` 均由消费方链接的 `libwinwrap.a` 接管。）
   - **`.pc` 静态扁平化**：安装后重写 `lib/pkgconfig/libcurl.pc`，使 `Cflags:` 包含 `-DCURL_STATICLIB -I${includedir}`，`Libs:` 直接展开为 `-L${libdir} -lcurl -lssl -lcrypto -lz -lws2_32 -lcrypt32 -ladvapi32`。这样在混合「共享 GLib + 静态 curl/zstd」环境下，消费端无需向 `pkg-config` 传全局 `--static` 即可正确编译链接。

6. **`GLib 2.90.2`（仅 `libglib-2.0-0.dll` + `libgthread-2.0-0.dll`）**：
   - 经实查，`mingw32` 下 QEMU `libanyfs-qemublk.dll` 与 `anyfs-reader` 全部目标仅依赖 `glib-2.0` 与 `gthread-2.0`，不使用 `gio-2.0`/`gobject-2.0`/`gmodule-2.0`。
   - 应用补丁 **`patches/sysroot/glib-2.90.2-winxp-compat.patch`**（仅改 `glib/` 3 处）：
     1. `glib/gpoll.c`：`nfds > MAXIMUM_WAIT_OBJECTS`（>64 句柄轮询）分支还原为 `CreateThread` 辅助线程，消除 Vista `Create/Submit/WaitFor/CloseThreadpoolWork`；
     2. `glib/gtimezone.c`：`RegLoadMUIStringW` 改为运行时 `GetProcAddress("advapi32.dll", "RegLoadMUIStringW")`，XP 探测失败自动回退到紧邻其下的现成 `RegQueryValueExW` 路径；
     3. `glib/gwin32.c`：将 `_snwprintf_s` / `_ui64toa_s` 替换为 XP 原生 `_snwprintf` / `_ui64toa`（确保空终止）。
   - Cross file 优先搜索 `$SYSROOT/{include,lib}` 并给 C/C++ 链接参数注入 `-L$SYSROOT/lib -Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 -static-libgcc -Wl,--subsystem,windows:5.01`。
   - 仅用 `ninja` 编译 `glib/libglib-2.0-0.dll` 与 `gthread/libgthread-2.0-0.dll`（跳过 `gio`/`gobject`/`gmodule`/`girepository`，大幅提速且规避 `gio` 内的 Vista+ API），安装 `bin/lib{glib,gthread}-2.0-0.dll`、`lib/lib{glib,gthread}-2.0.dll.a`、头文件（`include/glib-2.0/` 与 `lib/glib-2.0/include/glibconfig.h`）以及 `lib/pkgconfig/{glib,gthread}-2.0.pc`。

### 4. 清单与内置自检
- 清理 `$SYSROOT/lib/*.la`；
- 校验 `scripts/lib/mingw32_sysroot.manifest`（涵盖 `bin/libwinpthread-1.dll`、`bin/libglib-2.0-0.dll`、`bin/libgthread-2.0-0.dll`、`lib/libwinwrap.a`、`lib/libwinpthread.dll.a`、`lib/libpthread.a`、`lib/libzstd.a`、`lib/libcrypto.a`、`lib/libssl.a`、`lib/libcurl.a`、`lib/libglib-2.0.dll.a`、`lib/libgthread-2.0.dll.a`）；
- 构建末尾自动执行 `scripts/check_winxp_abi.sh "$SYSROOT/bin"`，任何后 XP 导入或 Subsystem > `5.01` 立即失败。

---

## 第三部分：`mingw32` 全栈 XP SP3 接入与自有代码适配

### 1. 自有代码与内核补丁（零破坏 `mingw64`）

1. **`patches/linux/mingw/03-winxp-strtok.patch`**（并加入 `patches/linux/mingw/series`）：
   - 将 `tools/lkl/include/lkl.h:33` 的 `#define strtok_r strtok_s` 替换为标准 `static inline char *lkl_strtok_r(char *str, const char *delim, char **saveptr)` 实现并 `#define strtok_r lkl_strtok_r`，消除 `liblkl.dll` 及所有包含 `lkl.h` 的目标对 Vista `msvcrt!strtok_s` 的依赖。
2. **`src/win32/anyfs_u8.c`**：
   - 对 `MultiByteToWideChar` / `WideCharToMultiByte` 中的 `WC_ERR_INVALID_CHARS` 做线程安全的一次性探测：首次若调用失败且 `GetLastError() == ERROR_INVALID_FLAGS`（XP 上 `CP_UTF8` 不支持该标志），缓存降级掩码为 `0` 并重试。Win7+ 维持严格 UTF-8 校验。
   - 文件内既有 `GetTickCount64` 与 `SRWLOCK` 调用由静态 `libwinwrap.a` 透明承接。
3. **`src/host_proxy/host_proxy.c`**：
   - `WSAPoll` 改为运行时 `GetProcAddress(GetModuleHandleA("ws2_32.dll"), "WSAPoll")` 探测；在 XP 上返回 `NULL` 时回退到基于 `select()` 的等语义实现（正确映射 `POLLIN`/`POLLOUT`/`POLLERR`/`POLLHUP` 与超时毫秒数）。此改动同时覆盖 `anyfs-ksmbd.exe` 和 `anyfs-nfsd.exe`。
4. **`src/ksmbd/fastsync_win.c`**：
   - 无需改动（提交 `8fd529a` 已实现 `WaitOnAddress` 动态探测回退至 `SRWLOCK`+`CONDITION_VARIABLE`，XP 下由 `libwinwrap.a` 静态承接）。

### 2. 全栈构建脚本与插件接入

对 `mingw32` / `ia32` 统一定义如下注入规则（`mingw64` / `x64` 维持原 Win7 规则不变）：
- **前置路径**：`-I$ANYFS_PATHS_MINGW32_SYSROOT/include`、`-L$ANYFS_PATHS_MINGW32_SYSROOT/lib`、`PKG_CONFIG_LIBDIR="$ANYFS_PATHS_MINGW32_SYSROOT/lib/pkgconfig:$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/lib/pkgconfig"`；
- **静链垫片**：`-Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32`；
- **PE 版本**：可执行文件 `-Wl,--subsystem,console:5.01`，共享库与 `.node` 插件 `-Wl,--subsystem,windows:5.01`。

具体接入点：
- **`scripts/build_lkl.sh`**：`mingw32` 构建 `liblkl.dll` 时检查 `$ANYFS_PATHS_MINGW32_SYSROOT/lib/libwinwrap.a` 存在，并将上述 `LDFLAGS`/`LDLIBS` 传入 `tools/lkl` `make`（将 `libwinwrap.a` 静链入 `liblkl.dll` 并钉定 Subsystem `5.01`）。
- **`scripts/build_qemu.sh`**：
  - `mingw32` 的 configure `extra-cflags` / `extra-ldflags` 与 `pkg_libs_for` 优先指向 `$ANYFS_PATHS_MINGW32_SYSROOT`；
  - `libanyfs-qemublk.dll` 链接阶段注入 `-L$ANYFS_PATHS_MINGW32_SYSROOT/lib -Wl,--undefined=_winwrap_static_redirects -lwinwrap -ladvapi32 -static-libgcc -Wl,--subsystem,windows:5.01`；
  - QEMU 11.1.4 源码 **0 新增补丁**（继续复用既有 `0018-win7-compat.patch` + `0019-curl-win32-native-ca.patch`）；
  - 产物 ABI 门禁：`mingw32` 调用 `scripts/check_winxp_abi.sh`，`mingw64` 保持调用 `scripts/check_win7_abi.sh`。
- **`scripts/build_anyfs.sh` 与 `scripts/cross-anyfs-mingw32.txt`**：
  - `mingw_cross_file_for mingw32` 生成 `.toolchain/meson-cross-mingw32.ini`，写入 overlay 优先的 `c_args` / `c_link_args` / `pkg_config_libdir`，并在 `c_link_args` 注入 `libwinwrap.a`、`-ladvapi32`、`-static-libgcc` 与 `-Wl,--subsystem,console:5.01`；
  - `stage_mingw_dlls` 对 `mingw32` 优先搜索 `$ANYFS_PATHS_MINGW32_SYSROOT/bin`，再回退 `$ANYFS_TOOLCHAINS_MSYS2_CROSS/mingw32/bin`，避免误拷贝 MSYS2 的 Win7 `libwinpthread-1.dll`。
- **`scripts/package_mingw64.sh`**：按目标分流 ABI 门禁（`mingw32` → `check_winxp_abi.sh`，`mingw64` → `check_win7_abi.sh`）。
- **`ts/packages/anyfs-native/scripts/build-win64.sh`**（`--arch=ia32`）：优先搜索 `$ANYFS_PATHS_MINGW32_SYSROOT`，链接注入 `libwinwrap.a` + `-ladvapi32` + `-Wl,--subsystem,windows:5.01`，编译结束调用 `check_winxp_abi.sh`。
- **`ts/examples/electron-demo/scripts/build-drivelist-win.sh`**（`--arch=ia32`）：注入 `libwinwrap.a` + `-ladvapi32` + `-Wl,--subsystem,windows:5.01`（零改动 `drivelist-anyfs` 源码，由 `libwinwrap.a` 透明承接 `SHGetKnownFolderPath`），编译结束调用 `check_winxp_abi.sh`。
- **`ts/examples/electron-demo/scripts/collect-win64-dlls.sh`**（`--arch=ia32`）：DLL 查找目录优先 `$ANYFS_PATHS_MINGW32_SYSROOT/bin`，收口跑 `check_winxp_abi.sh`。

### 3. 最终 `mingw32` 运行时 DLL 闭包

相较现状（~24 个 DLL），移除 `libcurl-4.dll`、`libcrypto-3.dll`、`libssl-3.dll`、`libzstd.dll`、`libnghttp2-14.dll`、`libssh2-1.dll`、`libbrotli*.dll`、`libidn2-0.dll`、`libunistring-5.dll`、`libpsl-5.dll`、`libgcc_s_dw2-1.dll` 等后，最终闭包精简至最多 10 个全 XP 干净 DLL：
- **自编 XP 产物**：`liblkl.dll`、`libanyfs-qemublk.dll`、`libglib-2.0-0.dll`、`libgthread-2.0-0.dll`（仅当被引用）、`libwinpthread-1.dll`
- **MSYS2 XP 干净基础库**：`zlib1.dll`、`libbz2-1.dll`、`libpcre2-8-0.dll`、`libintl-8.dll`、`libiconv-2.dll`

---

## 第四部分：ABI 门禁与本地端到端验证方案

### 1. `scripts/check_winxp_abi.sh`

参照 `scripts/check_win7_abi.sh` 使用纯 Python 解析 PE32 头部与常规导入表（忽略 delay-load 表），逐一校验所有 `.exe` / `.dll` / `.node`：

1. **PE32 与版本头**：
   - 必须为 PE32（Optional Header Magic `0x010b`，拒绝误混入 PE32+ x64 二进制）；
   - `MajorSubsystemVersion.MinorSubsystemVersion <= 5.1`；
   - `MajorOperatingSystemVersion.MinorOperatingSystemVersion <= 5.1`。
2. **禁止静态导入 DLL**：
   - 前缀：`api-ms-win-*`、`ext-ms-win-*`；
   - 精确名（小写比对）：`ucrtbase.dll`、`bcrypt.dll`、`bcryptprimitives.dll`、`kernelbase.dll`、`shcore.dll`、`combase.dll`、`ncrypt.dll`、`dwmapi.dll`、`wevtapi.dll`、`wer.dll`、`icu.dll`、`icuuc.dll`、`icuin.dll`、`winwrap.dll`（强制禁止误链动态版 `winwrap.dll`）。
3. **禁止静态导入的后 XP 符号**：
   - **`msvcrt.dll`**：禁止所有 `*_s` 结尾的 Vista+ 安全 CRT 函数（XP SP3 `msvcrt.dll` 无此类导出）；
   - **`kernel32.dll` / `advapi32.dll` / `ws2_32.dll` / `shell32.dll` / `iphlpapi.dll` / `ole32.dll`**：禁止所有 Vista / Win7 / Win8+ API，包括但不限于：
     - `SRWLOCK` 与 `CONDITION_VARIABLE` 家族、`InitializeCriticalSectionEx`、`InitOnce*`、`Fls*`、`*Threadpool*`；
     - `GetTickCount64`、`CancelIoEx`、`CancelSynchronousIo`、`CreateSymbolicLink*`、`GetFinalPathNameByHandle*`、`SetFileInformationByHandle`、`GetFileInformationByHandleEx`、`CompareStringEx`、`LCIDToLocaleName`、`LocaleNameToLCID`、`GetLocaleInfoEx`、`GetUserPreferredUILanguages`、`SetThreadErrorMode`、`K32*`、`GetProductInfo`；
     - `WSAPoll`、`InetPton*`、`InetNtop*`、`if_nametoindex`、`if_indextoname`；
     - `RegLoadMUIString*`、`RegDeleteTree*`、`RegGetValue*`；
     - `SHGetKnownFolderPath`；
     - 全部 `check_win7_abi.sh` 既有的 Win8+ 禁止符号（`WaitOnAddress`、`WakeByAddress*`、`PathCch*`、`GetSystemTimePreciseAsFileTime`、`CreateFile2`、`ProcessPrng` 等）。

### 2. 自动化单测与本地全链路验证

在本地完成全部验证，**不推送、不触发 GHA**：

1. **单元测试**：
   - `scripts/test_check_winxp_abi.py`：以合成 PE32 样本测试通过项与全部负例（PE32+、Subsystem 6.0、OSVersion 6.0、`bcrypt.dll`、`winwrap.dll`、`msvcrt!strtok_s`、`kernel32!AcquireSRWLockExclusive`、`ws2_32!WSAPoll`、`shell32!SHGetKnownFolderPath`）；
   - `scripts/test_fetch_sysroot.sh`：用本地生成的 mock tarball 验证 `fetch_sysroot.sh --from-dir` 的解压、manifest 校验、`.release-tag` 跳过与 `.pc`/`*-config` 前缀重定位。
2. **独立本地 `mingw32` 工具链环境**：
   - 在 `~/.cache/anyfs-mingw32-cross` 通过 `msys.kosaka.moe/repo/bootstrap.tar.xz` 搭建干净的 `mingw32` 工具链（绝不改动 `/opt/msys2-cross`）。
3. **XP Overlay Sysroot 实编与打包验证**：
   - 运行 `ANYFS_TOOLCHAINS_MSYS2_CROSS=~/.cache/anyfs-mingw32-cross ./scripts/build_mingw32_sysroot.sh`，输出至 `.toolchain/mingw32-sysroot/`；
   - 通过 `mingw32_sysroot.manifest` 校验与 `check_winxp_abi.sh` 门禁；
   - 打包成临时 `mingw32-sysroot-i686.tar.xz`，用 `fetch_sysroot.sh mingw32 --from-dir=...` 实测重定位后可用。
4. **全栈交叉编译与门禁**：
   - 依次构建 `lkl-mingw32` → `qemu`（`mingw32`）→ `anyfs`（`mingw32`）→ `package_mingw64.sh --target=mingw32` → `anyfs_native.node`（`ia32`）→ `drivelist.node`（`ia32`）→ `collect-win64-dlls.sh --arch=ia32`；
   - 对 CLI 打包目录与 Electron `ia32` 插件+DLL 目录全量执行 `check_winxp_abi.sh`（零违规）。
5. **32 位 Wine Windows XP 运行时实测**：
   - 创建临时 `WINEARCH=win32` 的独立 `WINEPREFIX`（配 `WINEDLLOVERRIDES="mscoree,mshtml="`），设置 Windows 版本为 `winxp`（5.1.2600）；
   - 实测 `anyfs-lspart.exe` 读取 raw ext4 与 qcow2（含 zstd 压缩）镜像、`anyfs-ksmbd.exe --help`、`anyfs-nfsd.exe --help`（以及基本挂载/启动冒烟）；
   - 验证 `mingw64`（Win7）与 `linux-amd64` 现有构建及 `check_win7_abi.sh` 未受回归影响。
