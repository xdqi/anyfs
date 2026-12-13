# E2E Suite — Findings (real app behavior surfaced by the tests)

These are **real application defects** the E2E suite surfaced while being built. Per the
project decision, tests that hit these are marked `test.fixme(...)` with a `// FINDING:` comment
rather than having their assertions weakened — the suite stays green while the bugs stay
documented. Each entry: what was observed, how to reproduce, suspected area.

Status legend: OPEN (unconfirmed root cause) · CONFIRMED · FIXED

---

> **Native-vs-wasm spike (Phase 3.2 follow-up):** A diagnostic spike drove the **native** LKL
> addon directly against the same fixtures. Result: **native mounts ext4 and btrfs fine**
> (ext4 → hello.txt/dir/empty/link/lost+found; btrfs-in-a-partition → whole.txt/sub). So
> **F1, F2, F3 were wasm-specific** — the Electron _native_ backend does not hang.
>
> **✅ FIXED (commit 03c1591):** Root cause was a kthread-spawn-while-blocked deadlock in the
> wasm worker — `session_enter` ran synchronously on the Module-owning Worker, which blocked in
> `Atomics.wait`, so the jbd2 (ext4) / worker (btrfs) kthread's `new Worker()` could never be
> created. Fix mirrors the existing boot-async pattern: `anyfs_ts_session_enter_async` runs the
> mount on a dedicated pthread while `worker.ts` polls + yields, keeping the Worker's event loop
> free to spawn the kthread. Verified in-browser: **ext4 now mounts** (lists
> dir/empty/hello.txt/link/lost+found); **F1, F2, F3 resolved.** F5 (below) is separate and
> remains. See memory `project_wasm_mount_kthread_deadlock`.

## F1 — ext4 partition mount hangs in the wasm backend (✅ FIXED 03c1591, was High)

**Observed (Phase 3.2, web/wasm):** Opening `multiRaw` (multi.img), `session.enter(1)` on the
ext4 partition dispatches `op=enter`, EXT4 probes run (`couldn't mount as ext3/ext2` — normal
probe noise), then the worker **never logs `op=enter ... took Xms`** and `enter` never resolves
or rejects. DiskView stays on "mounting partition #1…" indefinitely. Reproduced across multiple
runs.

**Repro:** web app `/?e2e=1` → load multi.img → select partition #1 (ext4) → hangs.

**Suspected area:** wasm LKL `session.enter` / ext4 mount path in the Web Worker (core
`worker.ts` `enter` op, or the LKL ext4 driver under wasm). Contrast: vfat (#2) mounts fine
(`op=enter took 13ms`). **Native mounts ext4 fine** → the bug is in the wasm build/worker, not
the ext4 driver or core session logic.

---

## F2 — whole-disk #0 (no filesystem) hangs instead of erroring [wasm] (✅ FIXED 03c1591 — now errors cleanly, was High)

**Observed:** Entering partition #0 (the whole disk, which has no filesystem on multi.img) —
all FS probes correctly fail to find a filesystem, but instead of surfacing a mount error, the
app **hangs** on "mounting partition #0…"; `enter` never settles.

**Repro:** web app → load multi.img → select whole-disk #0 → hangs (expected: a clean "no
filesystem / can't mount" error).

**Suspected area:** same `enter` path as F1; additionally a missing error path when no FS is
detected (should reject, not hang).

---

## F3 — btrfs mount hangs in the wasm backend (✅ FIXED 03c1591 — no longer hangs; whole-disk btrfs still hits F5, was High)

**Observed:** Opening `btrfsVmdk` (whole-disk btrfs, no PT). dmesg shows `Btrfs loaded`, then
the app is stuck on "mounting…", no rows render, no error. `enter` never settles. Same shape
as F1/F2.

**Repro:** web app → load btrfs-whole.vmdk → enter the whole-disk btrfs → hangs.

**Suspected area:** same wasm `enter`/mount path. Net effect with F1: in this wasm build, only
**vfat** mounts; the directory-bearing filesystems (ext4, btrfs) wedge.

---

## F4 — Service-Worker download fails under `vite preview` (✅ FIXED — preview/dev now send Service-Worker-Allowed, was Medium)

**Observed:** `download()` on the web path triggers SW registration of the hashed
`/assets/sw-download-*.js`, which throws
`SecurityError: ... scope ('/') is not under the max scope allowed ('/assets/')`. The browser
download event never fires; app logs `download failed: SecurityError`.

**Cause:** the SW needs the `Service-Worker-Allowed: /` response header to claim a scope above
its own path. `stream-download.ts` notes only the Caddy config ships that header; the
`vite preview` server (and the Electron `anyfs://` protocol) do not. So under Playwright's
preview-served prod build, the streaming SW download cannot register.

**Repro:** web app (vite preview) → mount any FS → open a file to download → SecurityError.

**Suspected area:** partly environment (preview server header), partly app (download path
assumes a `/`-scoped SW that only Caddy enables). For E2E: either (a) serve the preview with
`Service-Worker-Allowed: /` (a preview-middleware/header tweak), or (b) treat web download as a
known-fixme and assert the Electron IPC download instead. Decision pending.

**FIX (2026-05-31):** took option (a) plus a SW-source cleanup.
1. `vite.config.ts` now sends `Service-Worker-Allowed: /` on **both** the `server` (dev) and
   `preview` headers — a `devServerHeaders = { ...crossOriginIsolated, 'Service-Worker-Allowed':
   '/' }` set applied to both. Vite's static `headers` option applies to every response;
   browsers only read the header on SW script responses, so this is harmless and now matches the
   prod Caddy config (`public/Caddyfile` `@sw path /assets/sw-download-*.js` → `header @sw
   Service-Worker-Allowed "/"`, verified correct, unchanged). The SW now registers at scope `/`
   under dev, preview, and Caddy alike.
2. While here, the SW was converted from JS → TS (`src/sw-download.js` → `src/sw-download.ts`)
   to match the otherwise-all-TS project: `/// <reference lib="webworker" />`, a typed
   `const sw = self as unknown as ServiceWorkerGlobalScope` (the app tsconfig loads the DOM lib,
   not WebWorker, so the ambient `self` can't be re-`declare`d), a `PendingEntry` interface, and
   typed event handlers. Runtime logic is byte-identical. The `stream-download.ts` import was
   switched from `./sw-download.js?url` to `./sw-download.ts?worker&url` — a plain `?url` on a
   `.ts` file copies the source **verbatim** into `dist` (un-transpiled TypeScript the browser
   can't run); `?worker&url` runs it through the build pipeline and emits the hashed, transpiled
   `/assets/sw-download-<hash>.js` the Caddyfile glob already expects.

**Result:** the web `download hello.txt yields 13 bytes` test (was `test.skip` for web) now runs
and **passes** (SW registers, browser download event fires, 13 bytes, mechanism `service-worker`).
electron-wasm stays green (3/3) via the unaffected `electron-ipc` path. The web skip was removed.

---

## F5 — native whole-disk btrfs (no partition table) not auto-detected (✅ FIXED — libblkid whole-disk hint, was Medium)

**Observed (Phase 3.2 spike, native LKL):** Opening `btrfs-whole.vmdk` (whole-disk btrfs, no
PT) natively, `sessionListJson` returns 0 partitions and `sessionEnter(0)` fails cleanly
(`Error: operation: rc=-1`) — it does **not** hang. The whole-disk fstype-hint probe in
`src/core/anyfs_session.c` (`anyfs_session_open`, ~lines 272-292) only recognizes
ext4/xfs/ntfs/exfat superblock magics, so a whole-disk btrfs falls into NULL-hint
auto-detection (`anyfs_session_enter` part==0 path) which never attempts btrfs. **btrfs inside a
partition mounts fine natively** (verified with a GPT+btrfs-partition image →
`BTRFS info (device vda1): first mount`, listed contents). So this is a missing btrfs magic in
the open-time hint probe, not a btrfs driver problem.

**Repro (native):** open a whole-disk (no-PT) btrfs image → enter(0) → rc=-1 instead of mount.

**✅ FIX:** Rather than hand-add a btrfs magic, the whole-disk hint in `anyfs_session.c`
(`anyfs_session_open`) now calls `anyfs_probe_meta()` — the existing **libblkid** probe (already
used for per-partition fstype/label/uuid) — against the whole device. blkid authoritatively
identifies every filesystem it knows (btrfs, f2fs, bcachefs, xfs, ntfs, …), so the curated
4-magic check (ext4/xfs/ntfs/exfat) is gone entirely. Verified native: whole-disk
`btrfs-whole.vmdk` now mounts (`enter(0) → /lklmnt/anyfs_d0_whole`, lists `sub whole.txt`); no
regression (ext4 partition still mounts). Also rebuilt the wasm bundle. Separately, the
`ANYFS_HAS_BLKID` conditional was removed across the code + meson + wasm build — libblkid is now
unconditionally required (it was already linked in every target; the `#else` no-op path was dead
weight that made this bug's "silent empty hint" behaviour confusing).

**E2E impact:** native whole-disk btrfs now works. The `btrfsVmdk` whole-disk case is still
`test.fixme` on the WASM backends (that path's container-open is F10, separate from F5). A
native btrfs E2E case could now pass, but is gated by F9 (native Electron teardown hang).

---

## F6 — IndexedDB never settles on the `anyfs://` origin → "Open file…" hang (✅ FIXED — time-boxed openDb, was High)

**Observed (Phase 3.3, Electron prod renderer over `anyfs://app`):** `indexedDB.open(...)` on the
`anyfs://app` origin fires **neither** `onsuccess`, `onerror`, **nor** `onblocked` — the request
hangs forever (`typeof indexedDB === 'object'`, so the API is present; the open just never
settles). Because `recents.ts`'s `openDb()` awaits that request, every recents write hangs too.
The killer is `FilePicker.onOpenFile`: in native mode it does
`const p = await electronDialog.openImage(); … await addRecentPath(p, name); onSource(...)`. The
`dialog:openImage` IPC returns the path correctly (verified: returns the real
`ANYFS_TEST_LOCAL_PATH`), but `addRecentPath` → `openDb()` hangs, so **`onSource` is never
reached** and the disk never loads. The picker just sits there with no error. `onSubmitUrl`
(addRecentUrl) and drops (addRecentFile) hit the same wall.

`listRecents()` also calls `openDb()` but wraps it in try/catch with no timeout, so on mount it
hangs silently in the background (fire-and-forget useEffect) and the picker still renders — only
the _await-in-critical-path_ writes are fatal.

**Repro (Electron):** launch the packaged/prod renderer (`anyfs://app`, not the Vite dev server)
→ click "Open file…" (native dialog auto-answered via `ANYFS_TEST_LOCAL_PATH`) → the path comes
back but the picker never transitions to the disk view. Driver-side repro:
`win.evaluate(() => new Promise(r => { const q = indexedDB.open('x',1); q.onsuccess=()=>r('ok'); q.onerror=()=>r('err'); setTimeout(()=>r('TIMEOUT'),8000); }))`
→ resolves `TIMEOUT` on `anyfs://app`.

**Suspected area:** IndexedDB backing store for the privileged `anyfs://` custom scheme in
Electron 42's Chromium. The main process even logs
`service_worker_storage.cc … Failed to delete the database: Database IO error` at startup, which
points at storage-partition trouble for this origin. Likely the custom scheme isn't getting a
usable quota/storage partition, or the registration is missing a privilege. Either register the
scheme with whatever storage privilege IDB needs, serve the renderer from an `http(s)`-backed
origin, or make `recents.ts` time-box/guard `openDb()` so a dead IDB degrades to "no recents"
(as `listRecents` already does) instead of wedging the open flow.

**E2E impact / driver workaround:** `ElectronDriver.openImage` does **not** click the open
button. It calls the `__anyfsTest.openPath(path)` bridge (App.tsx), which sets the **same**
`{kind:'path', path}` source the button would (`path === ANYFS_TEST_LOCAL_PATH`) but skips the
broken recents write. This still drives the **real** native attachPath/listParts pipeline — only
the IndexedDB recents bookkeeping is bypassed. The native disk attach + partition listing was
verified real this way (multi.img → partitions `[0,1,2]`, `backendMode==='native'`).

---

## F7 — native `sessionEnter` (partition mount) hangs/crashes in the Electron main process (✅ FIXED — sync enter, was High; root cause removed 2026-10-05 by the dedicated QEMU thread, see F9)

**Observed (Phase 3.3, Electron native backend):** With the native addon active in Electron,
`sessionOpen` + `sessionListJson` work (multi.img → `vda: vda1 vda2`, partitions `[0,1,2]`
listed, `mode==='native'`), but selecting **any** partition wedges. DiskView shows
"mounting partition #N…" indefinitely; `session.enter(N)` (IPC `anyfs-native:diskEnter` →
addon `sessionEnter` AsyncWorker) **never resolves or rejects**. `getState().mountPath` stays
null forever and no mount-error surfaces. The LKL kernel log shows **no** `EXT4-fs (vda1):
mounted` line at all after the enter — the mount stalls before completion. Reproduced for
partition #1 (ext4) and partition #2 (vfat) → it's not fs-specific; it's the enter/mount op
itself.

**Critical isolation:** the **same** addon `.node` source, driven directly under **plain Node**
(`kernelInit; sessionOpen; await sessionListJson; await sessionEnter(h,1,1); await readdirJson`),
mounts ext4 **cleanly**: `EXT4-fs (vda1): mounted filesystem … ro without journal`,
mountPath `/lklmnt/anyfs_d0_p1`, readdir lists `empty/dir/lost+found/hello.txt/link`. So the
AsyncWorker enter path is correct in isolation — the deadlock is **specific to the Electron main
process**, where libuv's thread pool is integrated with Chromium's message loop. The mount op
runs on a libuv worker thread and the LKL mount needs to spawn an in-kernel kthread (a real
host thread); that spawn never makes progress under Electron's loop integration, so the
AsyncWorker hangs holding the addon mutex. This is the native analog of the (now-fixed) wasm F1
kthread-spawn-while-blocked deadlock, and it landed with the recent AsyncWorker conversion
(`3388c5b` "convert IO-heavy ops to AsyncWorker"): `sessionEnter` moved off the main thread.

**Repro (Electron):** native backend → open multi.img → click partition #1 or #2 → hangs on
"mounting…", forever, no error. **Counter-repro (Node, passes):** see
`packages/anyfs-native/test/` pattern — init/open/listJson/**enter**/readdir all resolve.

**Suspected fix area:** `packages/anyfs-native/src/binding.cc` `sessionEnter` AsyncWorker vs.
Electron's libuv/Chromium loop. Options mirror the wasm fix: run the enter/mount on a dedicated
host thread that keeps an event loop free to service the kthread spawn, or revert `sessionEnter`
to a synchronous op on the QEMU-affine thread (it was sync pre-`3388c5b`). Whole-disk enter(0)
likely hits the same wall.

**ROOT CAUSE (gdb, 2026-05-30) — it is NOT the threading/AsyncWorker, NOT QEMU BQL.** The
SIGABRT backtrace is conclusive:
```
electron: ../util/fdmon-io_uring.c:99: get_sqe: Assertion `ret > 1' failed.
#4 get_sqe → #5 add_poll_add_sqe → #9 aio_dispatch → #10 aio_ctx_dispatch
→ #13 g_main_context_iteration   (Electron's GLib main loop)
```
QEMU's AioContext registers itself as a **GLib source**. QEMU built with
`CONFIG_LINUX_IO_URING` uses the **io_uring fdmon** backend (`aio_context_setup` prefers it when
available). In the Electron **main process**, Electron's own **GLib main loop**
(`g_main_context_iteration`) dispatches QEMU's AioContext source — while QEMU *also* drives the
same io_uring ring from its own `aio_poll` (`bdrv_poll_co`). Two drivers on one io_uring SQ ring
→ submission-queue exhaustion → `assert(ret > 1)` → abort. Plain Node / `ELECTRON_RUN_AS_NODE`
do NOT crash because they use a libuv loop that does not adopt QEMU's GLib source — only ONE
thing drives the ring. Verified: under `ELECTRON_RUN_AS_NODE` the **same addon mounts ext4
cleanly** (`/lklmnt/anyfs_d0_p1`, exit 0). So the fault is the QEMU-libblock-AioContext ↔
Electron-GLib-main-loop entanglement, independent of how `sessionEnter` is threaded (the
`3388c5b` AsyncWorker change only changed the crash's *timing*, not its existence).

**Attempted fix 1 (dedicated pthread, mirroring wasm):** still crashes — the AioContext is still
dispatched by Electron's GLib loop regardless of which thread submits the syscall.
**Attempted fix 2 (force epoll fdmon via `ANYFS_NO_IO_URING` env + QEMU `aio_context_setup`
patch):** the io_uring assert is GONE (confirms the root cause), but the epoll path then
**SIGSEGVs** during enter under Electron (timing-sensitive: segv without gdb, hang under gdb) —
a second, race-shaped manifestation of the same fundamental problem.

**ARCHITECTURAL CONCLUSION:** Embedding QEMU's block layer (which owns an AioContext/event loop)
*inside the Electron main process* fundamentally conflicts with Electron's GLib/Chromium main
loop — every fdmon backend hits a different fatal interaction. The correct fix is **process
isolation**: run the native addon (LKL kernel + QEMU libblock) in a **separate process** with its
own libuv loop (Electron `utilityProcess`, or a child Node process), and IPC results to the main
process — exactly the context (`ELECTRON_RUN_AS_NODE`) already proven to work.

**✅ FIX APPLIED (sync enter):** `sessionEnter` reverted to a SYNCHRONOUS N-API call (like
`sessionOpen`/`kernelInit`) under `g_op_mutex`, instead of the `3388c5b` libuv-pool AsyncWorker.
Running the mount inline on the calling (main) thread keeps QEMU's AioContext work *within* the
blocking call rather than being dispatched later by Electron's GLib loop — so the io_uring
`get_sqe` / epoll fdmon collision never occurs. Verified end-to-end through the real Electron
renderer + ElectronDriver: ext4 partition **mounts**, browser **lists**
`dir/empty/hello.txt/link/lost+found`, and `hello.txt` **downloads** via Electron IPC (13 bytes,
`mechanism: electron-ipc`); also re-verified ext4 still mounts under plain Node (no regression).
Tradeoff accepted: the mount briefly blocks the JS main thread during the mount (same as
pre-`3388c5b` and as `sessionOpen` already does) in exchange for correctness. The
async/utilityProcess isolation route above remains the longer-term option if main-thread
blocking during mount becomes a UX problem. (The wasm backend was separately fixed for F1/F3.)

**E2E impact:** the **native** Electron backend can attach a disk and list partitions but cannot
mount any partition today, so native `enterPartition`/`listRows`/`download`-of-real-bytes are
`test.fixme` until this is fixed. The driver itself is verified correct: native attach + partition
list are real; and the Electron **IPC download mechanism** (`electronDownload.open/write/close` →
`download:open` writing to `ANYFS_TEST_DOWNLOAD_DIR`) was verified end-to-end independently
(13 bytes "hello, world\n" written + read back, `mechanism: 'electron-ipc'`). The full
mount→activate→download chain just can't complete in-app until F7 (and, for the picker button,
F6) are resolved. Note: the **wasm** Electron backend was also blocked for file sources by a
separate quirk (now **F8, fixed** — see below).

---

## F8 — Electron **wasm** backend rejected every local file (✅ FIXED, was High — blocked all electron-wasm flow specs)

**Observed (Phase 3.4, electron-wasm wire smoke):** With `ANYFS_DISABLE_NATIVE=1` (the
`electron-wasm` project), `window.anyfsNative` is correctly absent and `getState().mode==='wasm'`,
so `ElectronDriver.openImage` correctly takes its wasm branch and feeds the image through the
hidden legacy `<input type=file>` (streamed from disk, like WebDriver). But the renderer then
errored `source kind "path" is not supported by the wasm backend` and `status` went to `error`.

**Root cause (two compounding bugs):**

1. `examples/vite-demo/src/utils.ts` `fileToSource()` converted EVERY File to `{kind:'path'}`
   whenever `window.electronFile.pathFor` existed — but the `electronFile` bridge is exposed by
   preload in BOTH native and wasm modes. So even in wasm mode (native disabled), a picked/dropped
   File became a host-path source, which the wasm backend cannot consume.
2. `packages/core/src/dispatch.ts` `createSession('electron', …)` wasm fallback set
   `allowedKinds = {'url'}` only (comment: "blob is not [legal] (frontend resolves File→path
   before producing source)"). So even a `{kind:'blob'}` source would have been rejected — the
   electron-wasm path had **no** working local-file mechanism at all (and the vite-demo never wires
   the `pathLoopbackUrl` cap that would make `path` legal via the loopback proxy).

**Repro:** electron-wasm (`ANYFS_DISABLE_NATIVE=1`) → drop/pick any local image → "source kind
'path' is not supported by the wasm backend".

**✅ FIX APPLIED:**

- `utils.fileToSource` now gates the path conversion on `getAnyfsNative()` (the same
  `window.anyfsNative` signal `App.tsx` uses to choose `env`), not on `electronFile.pathFor`
  alone. Only the **native** backend (which can mount a host path directly) gets `{kind:'path'}`;
  in a plain browser OR in Electron-wasm the File stays `{kind:'blob'}` for the WORKERFS path.
- `dispatch.ts` electron-wasm `allowedKinds` now includes `'blob'` (`{'blob','url'}`, plus
  `'path'` only with the loopback-proxy cap). `WasmSession.attachBlob` mounts a File directly —
  exactly the web backend's path, which mounts ext4 since F1 was fixed.

Rebuilt `@anyfs/core` dist (`pnpm --filter @anyfs/core build`) since vite-demo consumes
`@anyfs/core/dist`. Verified: the electron-wasm wire smoke now opens multi.img and lists
partitions `[0,1,2]`; web and electron-native unaffected (web has no `anyfsNative` → still `blob`;
native doesn't use `fileToSource`). No regression in either.

---

## F9 — Electron **native** main process stalls after a native mount: `app.close()` / switching files hangs ~2 min (✅ FIXED on Linux 2026-10-05 — dedicated QEMU thread; real Windows still to be verified, was High)

**Observed (Phase 4, electron-native, open-browse-download flow):** Every test BODY on the
native backend PASSES in isolation — `flows/open-browse-download.spec.ts` run one test at a time
under `--project=electron-native` is green for all three:

- `@smoke open multiRaw, enter ext4, see known files` → passes (mount → partitions `[0,1,2]` →
  enter #1 → lists `dir/empty/lost+found/hello.txt/link`);
- `properties of hello.txt show a file with a size` → passes (5.3s; right-click → Properties →
  modal renders kind+size);
- `download hello.txt yields 13 bytes via the right mechanism` → passes (35.3s; real
  `download:open/write/close` IPC writes 13 bytes, `mechanism === 'electron-ipc'`).

But running the **whole spec file** (3 tests, 1 worker, sequential) fails: the FIRST test to run
in a worker passes its body, then the `driver` fixture's teardown — `await app.close()` after a
native QEMU+LKL mount — **never returns within the 120 s per-test timeout**:

```
Tearing down "driver" exceeded the test timeout of 120000ms.
Worker teardown timeout of 120000ms exceeded.
Failed worker ran 1 test: … @smoke open multiRaw …
```

Playwright then recycles the worker and the remaining tests pass on the fresh process, so the
failing test is non-deterministic in WHICH test it lands on (it's whichever ran first), but the
teardown hang itself is deterministic. No Electron process is left leaked (it does eventually
die) — `app.close()` just doesn't complete in time, and the error is purely in fixture teardown,
never in a test assertion.

**Repro (electron-native):** `npx playwright test --project=electron-native
flows/open-browse-download.spec.ts` → one test reports `Tearing down "driver" exceeded the test
timeout`, worker recycled. **Counter-repro:** the same tests run individually
(`-g "<single title>"`) ALL pass; electron-wasm runs all 3 in one worker green (no native QEMU,
clean shutdown); web runs green.

**Suspected area:** the same QEMU-block-AioContext ↔ Electron-GLib-main-loop entanglement
diagnosed for F7, surfacing now at process **SHUTDOWN** rather than at mount. F7's sync-enter fix
kept the AioContext work inside the blocking mount call so the io_uring/epoll fdmon collision
never fires *during* enter — but tearing the app down while QEMU's block layer is still
registered as a GLib source apparently stalls the exit path. The architectural fix is the same
as F7's long-term recommendation: run the native addon (LKL + QEMU libblock) in a separate
process (`utilityProcess` / child Node) with its own libuv loop, so closing the Electron window
doesn't have to unwind a QEMU AioContext from Chromium's main loop.

**Confirmed on real Windows (2026-05-31):** once F12 was fixed and native mode actually loads, the
same stall shows up in normal use — **switching/replacing the loaded file in native mode hangs** the
main process (a session close/re-open path that has to tear down the QEMU-backed disk while it's
still entangled with Electron's main loop, same root cause as the `app.close()` hang). So this is
not merely a test-teardown artifact; it blocks the user-facing "open another disk" gesture in native
mode.

**Decision (user, 2026-05-31): DEFERRED — will be redone with an IPC / process-isolation approach.**
The fix is to move the native engine (LKL + QEMU libblock) out of the Electron main process into a
dedicated `utilityProcess` (or child Node), with the renderer driving it over IPC and the disk's
QEMU AioContext owned by that process's own libuv loop. Tearing down a disk then means killing/idling
that worker, never unwinding a QEMU source from Chromium's loop. This is a larger refactor of the
`anyfs-native:*` IPC surface (`main.ts` + `preload.ts` + `native-session.ts`) and is intentionally
out of scope for now — tracked here until picked up.

**E2E impact / handling:** the flow spec marks the **electron-native** project `test.fixme` for
this whole spec (a `beforeEach` gate keyed on `testInfo.project.name === 'electron-native'`),
referencing this finding. Because the fixme aborts before the `driver` fixture is requested, no
Electron app is launched on native and the teardown hang can't fire — the suite stays green and
deterministic. **No assertion is weakened:** the native test bodies are verified to pass in
isolation, and the real 13-byte IPC-download proof (`mechanism === 'electron-ipc'`) still runs
green on the **electron-wasm** project (3/3), which exercises the identical
`download:open/write/close` IPC path. Web runs all three including `download` (the F4 skip was
removed once F4 was fixed — web now downloads via the service-worker mechanism).

**Resolution (2026-10-05, instead of the utilityProcess rework):** QEMU's block layer now runs
on one dedicated thread per process that owns its AioContext, attached to a private
GMainContext via the new `qemu_main_loop_set_gcontext()` patch (`patches/qemu/0010`); every
other thread hands it work and waits (`src/core/qemu_thread.c`). Chromium's GLib loop can no
longer dispatch QEMU's sources (F7's root cause), and teardown drains on the thread that is
always polling. With that, every addon op — `kernelInit`, `sessionOpen/Close/Enter`,
`kernelHalt` included — runs as an AsyncWorker off the Electron main thread. All F9 `test.fixme`
gates are removed: the electron-native project runs every flow (14 passed, 3 expected skips) with
`app.close()` completing in about a second. Un-gating surfaced F17 and F18 below. Real-Windows
verification is still pending; if the hang survives there, it has a Windows-specific cause and
the utilityProcess isolation above becomes the fallback. Design:
`docs/superpowers/specs/2026-10-05-qemu-dedicated-thread-design.md`.

---

## F10 — qcow2 not decoded on the wasm attach/attachUrl path (raw bytes -> no PT) (✅ FIXED — wasm core now built with -DANYFS_HAS_QEMU so auto-detect selects the QEMU backend, was Medium)

**Observed (Phase 5, web + electron-wasm, url-load flow):** Opening the trusty `qcow2` fixture
(either by URL through the local Range server *or* as a local `<input>` blob) attaches the source
and the disk reaches `status: 'ready'`, but `listParts` returns **only the whole-disk synthetic
index `[0]`** — never the real ext4 partition (index 1). Entering index 0 then probes the disk
as a *bare* filesystem and every probe fails in dmesg (`EXT4-fs (vda): VFS: Can't find ext4
filesystem`, `FAT-fs … bogus number of reserved sectors`, `exFAT-fs … invalid boot record
signature`, …), so the mount never produces a file list and `enterPartition` times out waiting
for either a `partition-1` button or a `file-entry` row.

**Smoking gun (dmesg):** the decoded block device is sized to the qcow2's **on-disk/compressed
file length, not its virtual size**:

```
[diag] attachUrl URLFS mounted, calling disk_open...
virtio_blk virtio0: [vda] 517377 512-byte logical blocks (265 MB/253 MiB)
```

`qemu-img info` reports the qcow2's *virtual* size as **2.2 GiB (2361393152 bytes)** with a real
MBR (one type-0x83 Linux partition at LBA 2048 → byte 1048576, host-verified by loop-mounting:
root has `bin boot dev etc home lib … etc/hostname`). But `vda` is **253 MiB** — exactly the raw
file length (264897024 bytes). So the qcow2 is handed to the kernel as a RAW image of its
*compressed* bytes; the qcow2 L1/L2 cluster mapping is never applied. The sector-0 bytes are the
qcow2 header, not an MBR, hence no partition table and no mountable filesystem.

**Root cause — CORRECTED (initial diagnosis was wrong):** The bundle is NOT missing QEMU.
Verified: `ts/packages/core/wasm/anyfs.wasm` **contains qcow2/bdrv decode symbols**
(`qcow2_cache_entry_mark_dirty`, `qcow2_mark_dirty`, `bdrv_*`), and `build_anyfs_wasm.sh` always
links the QEMU objects (`ANYFS_QEMU_OBJ`/`QEMU_BLK_OBJ` in `EXTRA_OBJS`, not env-gated). The
single `anyfs.mjs` IS the unified QEMU-enabled bundle — commit `d7bbf51`
*"drop anyfs.qemu.* filename — single unified bundle"* deliberately removed the separate
`anyfs.qemu.mjs`. (The memory note `feedback_anyfs_qemu_bundle_rebuild` predates that unification
and is now stale on the filename.)

So the real cause is NOT a missing bundle. The qcow2 decode capability is present but is **not
being applied on the wasm `attach`/`attachUrl` path**: the worker mounts the image via
WORKERFS/URLFS (presenting it as a *file*) and calls `anyfs_ts_session_open_p(fsPath, 1)`, and on
this path the image is opened as a **raw** block device rather than routed through the QEMU
backend (`qemu_blk_open`/`blk_new_open`) the way the *native* addon does (native logs show
`[qemu_blk] blk_new_open` decoding correctly). The exact gap — whether the wasm
`anyfs_ts_session_open` should detect the qcow2 magic and select `qemu_backend_ops`, or whether
the worker must pass a backend/format hint — is **not yet root-caused** (needs a dedicated dive
into `anyfs_kernel.c` backend registration + `anyfs_session_open` backend selection under
`ANYFS_HAS_QEMU`). Independent of URLFS — identical `[0]`-only result opening the same qcow2 as a
local blob.

**Root cause — FOUND (2026-05-31):** A **wasm-build-script bug**, not a C-logic bug. The backend
auto-detect lives in `anyfs_disk_add` (`src/core/anyfs_backend.c`):

```c
/* Auto-detect: prefer QEMU if available, else raw */
if (!ops) {
#ifdef ANYFS_HAS_QEMU
        ops = &qemu_backend_ops;
#else
        ops = &raw_backend_ops;
#endif
}
```

`build_anyfs_wasm.sh` compiled the whole core in Phase 1 **without** `-DANYFS_HAS_QEMU`, then
recompiled *only* `anyfs_kernel.c` with the macro (so `qemu_backend_ops` got *registered*). But
`anyfs_backend.c` — which holds the `#ifdef` above — stayed in `libanyfs_core.a` with the macro
**off**, so the auto-detect block was dead code and every no-flag open fell through to
`raw_backend_ops`. The qcow2 was opened raw → device sized to the file length → no PT → `[0]`
only. Native (meson) never hit this: meson applies `qemu_args = ['-DANYFS_HAS_QEMU=1']` to the
**entire** `anyfs_core` static_library, so `anyfs_backend.o` was always QEMU-aware there — which
is exactly why native logs showed `[qemu_blk] blk_new_open` decoding correctly while wasm didn't.

**Fix:** add `-DANYFS_HAS_QEMU=1` to the shared Phase-1 `CFLAGS` in `build_anyfs_wasm.sh` so the
whole core (incl. `anyfs_backend.c` and `anyfs_session.c`) sees it — mirroring meson. The separate
`anyfs_kernel.c` QEMU rebuild + its `ANYFS_QEMU_OBJ` `EXTRA_OBJS` entry are now redundant (Phase 1
builds `anyfs_kernel.o` with the macro into the archive) and were removed.

**Verified (2026-05-31, node wasm bundle, `scripts/repro-qcow2-wasm.mjs` against `debian.qcow2`,
3 GiB virtual / 324 MiB on disk):**

| | before fix | after fix |
|---|---|---|
| `[qemu_blk] open(...)` ran | no (silent raw) | **yes** |
| `[vda]` capacity | 325 MiB (file len) | **3.00 GiB (virtual)** |
| `meta.pt_type` | `""` | **`"gpt"`** |
| `listParts` | `[]` | **3 parts** (idx 1 ext4 root, idx 14 BIOS-boot, idx 15 vfat EFI) |

**No regression:** raw `multi.img` (GPT, 3 parts) still enumerates `[1 (xfs), 2, 3 (ext2)]` with
correct 512 MiB capacity and blkid fstype/label/uuid — QEMU's `raw` driver handles raw images
identically to the old raw backend, and the F5 blkid enrichment runs on both paths. Both the
**browser** (`anyfs.mjs`/`anyfs.wasm`, loaded by the demo) and **node** (`anyfs.node.*`) bundles
rebuilt with the fix.

**Repro (web):** `npx playwright test --project=web --grep-invert @network
flows/url-load.spec.ts` (remove the `test.fixme` gate) → `enterPartition(1)` times out;
`listPartitionIndices()` returns `[0]`; dmesg shows `[vda] … 253 MiB` and every fs probe failing
on `vda`. **Counter-repro:** the raw `multiRaw` (multi.img) image lists `[0,1,2]` and mounts ext4
fine — only the *qcow2-decoded* path is broken.

**E2E impact / handling:** `flows/url-load.spec.ts` marks the whole spec `test.fixme(true, …)`
referencing this finding (the qcow2-decode gap blocks the only fixture wired for the URL flow).
**No assertion is weakened.** Two genuine harness/accuracy fixes made while triaging F10 stand on
their own and are kept:

- **CORS on the local Range server** (`fixtures/range-server.ts`): URLFS's in-worker `fetch`/XHR
  is cross-origin (page `http://localhost:4199` / `anyfs://…` vs server `http://127.0.0.1:<port>`),
  so without `Access-Control-Allow-Origin` the browser blocked every byte
  (`blocked by CORS policy`) before URLFS could read. Added `Access-Control-Allow-Origin: *`,
  `OPTIONS` preflight, and `Access-Control-Expose-Headers: Content-Range, Accept-Ranges,
  Content-Length` to both `serveFileWithRange` and `serveFileNoRange`. With this, the URL open
  provably works end-to-end: source attaches, URLFS mounts, `vda` appears, disk → `ready`.
- **Manifest accuracy** (`fixtures/manifest.ts` `qcow2Url`): host loop-mount confirmed the ext4
  partition is index 1 and `etc/hostname` (7 bytes, "ubuntu") exists, so the manifest's
  `{index:1, fs:'ext4', tree:[{path:'etc/hostname'}]}` is correct and unchanged.

**E2E follow-up:** the qcow2 url-load spec's `test.fixme(true, …)` can now be lifted — the
qcow2 decodes through the QEMU block layer, `vda` becomes the full virtual disk, the PT is parsed,
and `listParts` reports the real partition(s). (The earlier "suggested fix" of pointing
`wasmModuleName` at a separate `anyfs.qemu.mjs` was obsolete — there is only one unified bundle
since commit `d7bbf51`; the real gap was the missing compile-time macro on `anyfs_backend.c`.)

---

## F11 — Electron **native** mode "native module not found" / silently falls back to wasm (✅ FIXED — the Linux .node was simply missing; ABI was a RED HERRING, was High)

**Observed:** With native mode enabled (`ANYFS_DISABLE_NATIVE` unset, so `preload.ts` injects
`window.anyfsNative`), the demo logged `[anyfs-native] addon not loadable: …` and degraded to wasm.
`main.ts`'s `loadNativeAddon()` caught the `require()` throw from `native-loader.ts` and returned
`null`, so the native bridge was never wired up.

**⚠️ Root cause — CORRECTED 2026-05-31 (the original ABI diagnosis below was WRONG):**

> Original (incorrect) claim: a node module-ABI mismatch — host node v24 builds ABI **137**, Electron
> 42 runs ABI **146**, so a host-built `.node` fails `require()` inside Electron.

The ABI numbers are real (host node v24 → V8 13.6 → NODE_MODULE_VERSION **137**; Electron 42's node
v24 → V8 14.8 → **146** — the ABI tracks V8, not the node version string), **but they are NOT why
the addon failed to load.** `anyfs_native` is a **pure N-API / node-addon-api module**
(`src/binding.cc` includes `<napi.h>`, no `v8::`/`node::` direct calls). N-API's whole purpose is
ABI stability: the loader validates the **napi version** (host and Electron are both napi **10**),
**not** NODE_MODULE_VERSION. **Proven by experiment (2026-05-31):** a host-ABI-137 `.node` built with
plain `node-gyp rebuild`, loaded into Electron (ABI 146) via `ELECTRON_RUN_AS_NODE=1 electron`,
**`require()`s successfully AND `kernelInit(64,0)` returns 0.** So 137↔146 is harmless here.

The actual cause was mundane: **the Linux `build/Release/anyfs_native.node` was missing** (it's a
gitignored local artifact and had never been built in that workspace), so `require()` threw
`Cannot find module` and the loader fell back to wasm. Running a build that produced the file fixed
it; the `--runtime=electron` flag was incidental, not the cure.

**Fix (still useful, but the rationale is "build the file", not "match the ABI"):** added
`ts/packages/anyfs-native/scripts/build-linux-electron.sh`. For a **pure N-API addon, plain
`pnpm build` (`node-gyp rebuild`) is sufficient** to produce a loadable `.node` — the
electron-targeted script is NOT required for loading/running. (It's kept as a harmless,
conventional way to build the artifact, mirroring drivelist. Note drivelist may genuinely need it
if it is *not* pure N-API — that's a separate question, not verified here.) The win64 package links
Electron's `win-x64/node.lib` for other reasons (mingw cross-link), independent of this.

**Verified (2026-05-31, `ELECTRON_RUN_AS_NODE=1 electron`, ABI 146):**
- A host-ABI (137) `.node` **and** an electron-targeted (146) `.node` BOTH `require()` and run
  `kernelInit(64,0)→0` inside Electron — confirming the N-API ABI independence.
- End-to-end native open of `debian.qcow2` in the real Electron app: `pt_type="gpt"`, 3 GiB,
  `listParts` → `[0,1,14,15]`, and entering partition #1 lists a real ext4 rootfs
  (`boot dev etc home lost+found media mnt opt proc root run srv …`). No wasm `anyfs-url://`
  rewrite fired → genuinely native.

**Lesson:** before blaming ABI for a native-addon load failure, check (1) does the `.node` file
actually exist at the resolved path, and (2) is it N-API (ABI-stable across NODE_MODULE_VERSION) or
a raw-V8 addon (genuinely ABI-locked). Only the latter needs `--runtime=electron`.

**Note:** the Linux native core archive (`build-anyfs-linux-amd64/libanyfs_core.a`) was also rebuilt
so the addon links the F5 + F10-era core. The win64 native artifacts were rebuilt with the F5 core.

---

## F12 — Windows (win64) native mode "module not found" → falls back to wasm; depends on the launch cwd (✅ FIXED — put the DLL dir on PATH before require, was High)

**Observed (real Windows, reported by user):** the packaged `anyfs-demo.exe` shows a "native module
not found" error and you can only proceed by toggling "disable native" in Settings (wasm). On the dev
machine it sometimes loaded — the tell.

**Root cause (experimentally proven, NOT guessed this time):** a **dependent-DLL search-path**
problem, gated on the process's current working directory. Node loads a `.node` via
`LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH)`. That flag **replaces the exe-directory
entry** of the DLL search order with the directory of the `.node` itself. Our packaging stages
`anyfs_native.node` in `resources/native/` but its transitive DLLs (`liblkl.dll`,
`libanyfs-qemublk.dll` + glib/curl/zstd/…) next to `anyfs-demo.exe` at the top level
(`copy-win64-dlls.sh`). So at load time Windows looks for the DLLs in `resources/native/` (none there)
— it only finds them when the process cwd happens to be the exe dir. Launched from the Start menu, a
shortcut, or Explorer (cwd elsewhere), the load fails with **err=126 "module not found"** and the app
silently degrades to wasm. (`drivelist.node` is unaffected — it has no non-system DLL deps.)

**Proven under wine with a minimal `LoadLibraryEx` probe** (electron itself won't run under this
wine, but the probe replicates Node's exact load call):
- cwd = a directory without the DLLs → `LOAD FAILED err=126 (0x7e): Module not found.`
- cwd = the exe dir (DLLs present) → `LOAD OK, napi_register_module_v1=…`
- cwd = empty, **but the DLL dir on PATH** → `LOAD OK` ← the fix.

`PATH` is still consulted by the standard search even under `LOAD_WITH_ALTERED_SEARCH_PATH`, so
putting the DLL directory on `PATH` makes the load cwd-independent.

**Fix:** `ts/examples/electron-demo/src/native-loader.ts` `ensureDllSearchPath()` — on win32, before
`require()`ing the addon, prepend `dirname(process.execPath)` (the exe dir, where DLLs ship) and the
`.node`'s own dir to `process.env.PATH` (idempotent). Also wrapped `require` to log the real
`err.code`/`err.message` so a future Windows load failure surfaces the underlying DLL error instead of
main.ts's generic "addon not loadable".

**Status:** root cause + fix verified by probe under wine. **NOT yet verified by running the actual
packaged `anyfs-demo.exe` on real Windows** (electron wouldn't launch under the local wine). Needs a
real-Windows confirmation run. If electron *can* be made to run under wine in CI, this is a candidate
for the Playwright matrix (a wine-electron project that asserts `window.anyfsNative` loads).

---

## Phase 7 — error / edge-case flow: NO new defects (graceful failure CONFIRMED on web + electron-wasm)

`flows/errors.spec.ts` exercises two failure paths and asserts the app surfaces an error rather
than hanging or crashing. Both fail **gracefully** on web and electron-wasm — no `test.fixme`
weakening, no F11. Recorded here for the record (and so a future regression to a *hang* is
recognised as the loss it would be):

- **Corrupt image (1 MiB of zeros, `fixtures/bad-image.ts`):** the partition scanner offers only
  the synthetic whole-disk index `[0]` (no PT, as expected). Entering it probes the bare bytes,
  finds no filesystem, and surfaces the inline DiskView **"Can't mount partition #N"** error —
  `enterPartition(0)` never resolves into a file list (no bogus rows). Notably the global
  `getState().status` stays `'ready'` (the whole-disk *attach* succeeded; the per-partition mount
  failure renders inline in DiskView, it does NOT flip the session status to `'error'`), so the
  surface that fires is the "Can't mount partition #" text, not `status==='error'` and not the
  url-error-dialog. `driver.expectError('mount-failed')` catches it via that text arm. This is the
  clean behaviour F2 introduced (the wasm no-FS hang is gone). No hang on web or electron-wasm.

- **URL without Range support (`serveFileNoRange`):** the in-worker URLFS does a HEAD (no
  `Accept-Ranges`), then a probe `Range: bytes=0-0` GET; the server answers **200** (ignoring
  Range) instead of 206, so `url-fs.ts probeUrl` throws
  `URLFS: server lacks Accept-Ranges: bytes (got status 200 for probe range)` during mount. The
  worker rejects, the renderer goes to `getState().status === 'error'` (error.message carries the
  URLFS throw), and `driver.expectError('no-range')` catches it via the `status==='error'` arm.
  No url-error-dialog on the programmatic `openUrl` path (that dialog is the FilePicker's
  submit-time validator), and — importantly — **no hang**: URLFS detects no-range up front rather
  than wedging on a non-seekable stream. Confirmed on web AND electron-wasm (electron-wasm runs the
  same in-worker URLFS, native disabled, so no main-process proxy masks it).

**Backend matrix:** web 2/2 pass · electron-wasm 2/2 pass · electron-native 2/2 skipped (F9-gated
in a `beforeEach`, consistent with the other flow specs; these cases don't mount successfully so
F9 likely wouldn't fire, but native is gated off to never risk the 2-min `app.close()` hang — the
error behaviour is fully covered by web + electron-wasm).

---

## F13 — wasm bundle decoded ONLY qcow2; vmdk/vhdx/vdi/vhd/dmg silently read as raw (✅ FIXED 2026-06-23, was High)

**Observed (web + electron-wasm, manual matrix sweep):** Opening a vmdk / vhdx / vdi / vpc(vhd) /
dmg image in the browser bundle attaches and reaches `ready`, but the disk is sized to the
**on-disk file length, not the container's virtual size**, so no partition table / filesystem is
found and entering the whole disk surfaces "Can't mount partition #0 — filesystem not recognised".
Concrete (real images over the matrix):

| file | real format / virtual size | wasm `[vda]` before |
|---|---|---|
| DebianLKL.vhdx | vhdx / 200 GiB | 4.0 MiB (= file size) |
| ONIE.vdi | vdi / 8 GiB | 4.0 MiB |
| AlDente.dmg | dmg / 57.5 MiB | 6.7 MiB |
| btrfs-whole.vmdk | vmdk / 256 MiB | 1.1 MiB |

qcow2 decoded fine (F10). The **native** addon decodes all of these (it has bdrv_vmdk/vhdx/vdi/dmg;
verified under Node: DebianLKL.vhdx → 200 GiB, ONIE.vdi → 8 GiB GPT), so this was wasm-specific.

**Root cause:** the final wasm link in `scripts/build_anyfs_wasm.sh` applied `-Wl,--whole-archive`
to **liblkl.a only**; the QEMU `libblock.a` was linked WITHOUT it. QEMU block-format drivers
self-register via `block_init()` constructors and are otherwise unreferenced, so the linker GC'd
every driver object except qcow2 (incidentally referenced). The wasm name section confirmed only
`bdrv_qcow2_init` was present. The native build was always correct — `anyfs-native/binding.gyp`
whole-archives libblock.a.

**Fix:** link `$QBLD/libblock.a` under its own `-Wl,--whole-archive … -Wl,--no-whole-archive`
group in `build_anyfs_wasm.sh` (mirroring liblkl and the native gyp). Safe because configure
`--disable-curl/--disable-libnfs/--disable-libiscsi/--disable-rbd` keep the dep-bearing block
drivers out of libblock.a, so only self-contained format/protocol drivers (qcow2, qed, vmdk, vhdx,
vdi, vpc, dmg, dmg-bz2, bochs, cloop, parallels, raw, file, nbd, null) are pulled.

**Verified (2026-06-23, rebuilt browser + node bundles):** name section now has
`bdrv_{vmdk,vhdx,vdi,vpc,dmg,qed,parallels,bochs,cloop,qcow2,raw}_init`. In the real GUI:
btrfs-whole.vmdk → 256 MiB, mounts btrfs (`sub/`, `whole.txt`); AlDente.dmg → 58 MiB, mounts HFS+
(`AlDente.app/`, `.background/`, `Applications`); DebianLKL.vhdx → 200 GiB (decoded; empty WSL disk,
so no FS — correct); ONIE.vdi → 8 GiB + GPT partition parsed. No regression: ext4/xfs/ext2/qcow2/
ISO9660 still mount. See memory `project_wasm_only_qcow2_driver`.

---

## F14 — URL load failed on Range-capable but HEAD-incapable servers (✅ FIXED 2026-06-23, was Medium)

**Observed:** Both the FilePicker pre-flight probe (`vite-demo/src/utils.ts probeUrlAhead`) and the
worker mount probe (`packages/core/src/url-fs.ts probeUrl`) issued a **HEAD first** and threw on any
non-2xx / missing Content-Length. The voidtools "Everything" HTTP server (and similar
Range-only servers / some CDN+object-store configs) return **400 to HEAD** while serving Range GETs
perfectly (`206` + `Content-Range: bytes 0-0/<total>`). Result: loading such a URL failed with
`URLFS: HEAD … → HTTP 400`, even through the Electron main-process proxy (which forwards the HEAD
verbatim and so hits the same 400). On the plain-browser path the failure was masked by CORS, but
the HEAD-first design is the underlying gap.

**Fix:** both probes now fall back to a `Range: bytes=0-0` GET when HEAD doesn't yield a usable size
or unconfirmed range support. A `206` both confirms partial reads and yields the total from
`Content-Range: …/<total>`; a `200` (server ignored Range) is reported as "no Range support"; a
network/CORS failure of *both* HEAD and GET is reported as the existing CORS/host-down message.

**Verified (2026-06-23):** electron-wasm loading the remote vhdx over the proxy
(`anyfs-url://proxy/?u=http://…/DebianLKL.vhdx`, HEAD→400 server) now reaches `status: ready` via
the Range fallback (was `status: error — URLFS: HEAD … → HTTP 400`). Same-origin and CORS-enabled
servers are unaffected (HEAD still used first when it works).

> **Still deferred — F9 (native mount hangs/crashes in the Electron main process):** confirmed still
> reproducing 2026-06-23 (attach/mount hangs ~60 s or crashes the app; the same addon mounts ext4 in
> 148 ms under plain Node). Per the user it remains a **separate task** — the utilityProcess /
> process-isolation rework described in F7/F9.

---

## F15 — auto-probe cap (MAX_FSTYPES=32) made NTFS (and any blkid-untyped fs) unmountable (✅ FIXED 2026-06-23, was High)

**Observed (matrix sweep, real disks):** A Windows NTFS disk (Smol.vmdk: System-Reserved
+ Windows-C:, both NTFS) showed its partitions with **no fstype label** in the picker and
**"Can't mount partition #N"** for every NTFS partition — on BOTH the wasm and native
backends. NTFS is advertised in the Supported-formats list. APFS/HFS+/UDF/ISO9660/ext*/xfs/
vfat all mount; NTFS was the one advertised filesystem that didn't.

**Root cause:** anyfs mounts a partition by (1) the blkid-detected fstype hint, else (2) a
blind loop that tries every block fstype from `/proc/filesystems`. blkid frequently fails to
type NTFS volumes (the NTFS BPB is FAT-ambivalent under `blkid_do_safeprobe`), so NTFS depends
on the blind loop. But `anyfs_mount.c` capped that loop at `MAX_FSTYPES=32`, and the kernel
registers ~35 block filesystems — `/proc/filesystems` lists **ntfs (33rd), apfs (34th), btrfs
(35th) last**, so they were silently dropped from the loop and never tried. (apfs/btrfs still
mounted in practice because blkid reliably types them → hint path; ntfs, being un-hinted, hit
the cap → unmountable.)

**Fix (`src/core/anyfs_mount.c`):**
1. Bump `MAX_FSTYPES` 32→128 (and the `/proc/filesystems` read buffer 2048→8192) so ntfs is
   actually reached by the blind loop.
2. **Skip apfs + btrfs in the blind loop.** Exposing them there surfaced a second defect: both
   hold the block device across a *failed* mount (apfs's container open; btrfs's multi-device
   scan), so blind-probing them on a whole disk that has a partition table — e.g. selecting
   "whole disk #0" first — left the PARENT device (vda) held and every subsequent partition
   mount failed `EBUSY`. apfs/btrfs are reliably blkid-typed, so real volumes mount via the
   hint path; the blind attempt was dead weight that only caused the regression. ntfs is kept
   in the loop (NTFS PLUS releases the device on a failed probe).

**Verified (2026-06-23, rebuilt native + browser + node bundles):** Smol.vmdk NTFS partitions
now mount and read on web + native, including nested dirs (`$RECYCLE.BIN/S-1-5-…`, `Windows`,
`Users`), and the every-partition audit passes with no EBUSY even when whole-disk #0 is entered
first. No regression: ext4/ext2/xfs/vfat (multi.img, win98.vdi FAT, system.vhd ext4), APFS
(macOS-clean.qcow2 #2 via blkid hint), btrfs (btrfs-whole.vmdk via hint), HFS+, UDF/ISO9660
(Windows LTSC ISO) all still mount. ("Whole disk #0" on a partitioned disk still correctly
reports "Can't mount" — it has no filesystem.)

---

## F16 — switching the loaded image (native module disabled / wasm): a session-lifecycle + UI state-reset audit (28 findings; HIGH + switch-class FIXED 2026-06-25)

**Trigger (user report):** with the native module disabled (wasm backend), switching files in
the GUI breaks. Reproduced against a voidtools "Everything" HTTP server (HEAD→400, Range GET→206,
`Connection: close`, slow over LAN) — the slow source widens every lifecycle race.

**Headline defect (BUG-1, HIGH):** open an image, then **close or switch before it finishes
attaching** (trivial over a slow URL) → the *next* open is permanently wedged with
`AnyfsSession: already disposed` (or a stuck `attaching`). Root cause: the React provider
(`ts/packages/react/src/provider.tsx`) cleared its parked-worker ref `prewarmed.current` **only on
the attach success path**, and shared one prewarmed session across overlapping source effects — so
an abandoned attach disposed the shared worker and left `prewarmed.current` pointing at a disposed
session, which the next open reused. Deterministically reproduced (electron-wasm + web): open →
close-mid-load → reopen, and rapid A→B→C switches.

A verified 6-dimension audit (provider lifecycle / DiskView+App state / FilePicker+URL+recents /
file-tree+download / dialogs+boundaries / worker+URLFS) surfaced 28 confirmed findings (7 more were
adversarially rejected as not-a-bug). Severity reachable through **real GUI gestures** unless marked
`bridge`. The HIGH set + the switch-class MEDIUMs are **FIXED**; dialog/URL/cosmetic items are
**DEFERRED** (documented below).

**Regression guard:** `flows/switch.spec.ts` (4 tests) — switch shows the new disk not stale
partitions; reopen-after-abandoned-mid-attach recovers (no "already disposed"); open→close→reopen;
switch-while-inside-a-partition returns to the new disk's picker. Green on **web** and
**electron-wasm**. (electron-native gated by F9.)

### FIXED this round

- **F16-01 (HIGH, gui) — abandoned/superseded attach strands a disposed worker → next open wedged.**
  `provider.tsx`. Fix: rewrote the source effect around a monotonic **generation token** + an
  **exclusive** `consumeSession()` (claims the parked prewarm by nulling the ref, else boots fresh),
  so overlapping opens never share a worker and a superseded attach closes only the session it owns.
- **F16-02 (HIGH, gui) — two concurrent attaches on one shared worker hit the worker's
  `diskHandle>=0` "already attached" guard.** Fixed by the same exclusive-session rewrite; each
  attach gets its own worker and a failed attach drops (closes) its worker rather than reusing it.
- **F16-03 (HIGH, gui) — `close()` couldn't kill a worker wedged in a synchronous URLFS XHR**
  (`wasm-session.ts` `_dispose` awaited the graceful `dispose` op first, which queued behind the
  blocked op → `close()` never resolved, worker leaked). Fix: `_dispose` now calls
  `worker.terminate()` **first and unconditionally** (it force-kills even a blocked worker), then
  rejects pending calls. The in-kernel halt is dropped — terminate destroys the whole wasm heap.
- **F16-04 (HIGH, gui) — a post-ready worker abort/host-error left the session bricked but the
  provider still `ready`.** Added `AnyfsSession.onFatal(cb)` (registry in `session-base.ts`, fired by
  `wasm-session.ts` on abort/host-error/host-rejection/worker error); the provider subscribes after
  reaching `ready` and flips to `error` + tears the session down.
- **F16-05 (HIGH, gui) — no timeout on the attach phase → a slow/half-open URL spun forever.** Added
  an attach **watchdog** in the provider (`SessionOpts.attachTimeoutMs`, default 120 s, 0 disables):
  on timeout it closes the session (force-terminate via F16-03) and surfaces a clear error.
- **F16-06 (HIGH, gui) — worker not reset after a failed attach → next attach hit "already
  attached"/EEXIST `/work`.** `worker.ts` `attach`/`attachUrl` now `resetWorkFs()` first and wrap the
  body so any failure unmounts `/work` + resets `diskHandle`; added a `detach` op so a prewarmed
  worker can be cleanly reused.
- **F16-10 (MEDIUM, gui) — DiskView showed the PREVIOUS disk's partition list/meta after a switch.**
  Fix: `<DiskView key={sourceKey(source)}>` (App.tsx + `utils.sourceKey`) remounts the view fresh on
  every switch, so `parts`/`meta`/`onDiskSize`/`manualMount`/`mountError` reset instead of flashing.
- **F16-11 (MEDIUM) — `manualMount` pointed at the previous disk's mount path after a switch.** Fixed
  by the same keyed remount.
- **F16-14 (MEDIUM, gui) — in-flight download read hung forever when the disk was switched/closed.**
  Fix: `wasm-session.ts` `_dispose` rejects every pending call before clearing the map.
- **F16-15 (MEDIUM, gui) — DownloadingFileTree never cancelled active downloads on unmount / disk
  change.** Fix: track live `StreamDownloadHandle`s in a ref + a cleanup effect keyed on
  `[disk, mountPath]` that cancels them.
- **F16-16 (MEDIUM, gui) — `relPath` survived a disk switch, so the new disk's readdir targeted a
  stale path.** Fix (`trees/AnyfsFileBrowser.tsx`): reset to root when the **session identity**
  changes (not only the mount-path string, which can collide across disks).
- **F16-17 (MEDIUM, gui) — async double-click (symlink resolve) had no generation guard.** Fix:
  capture `navGen` at the top of `handleFileAction` and bail after each `await` if it changed.
- **F16-18 (MEDIUM, gui) — a late prewarm REJECTION clobbered an idle/closed UI into a spurious
  error.** Fix: guard the boot rejection handler on `status === 'booting'`.
- **F16-19 (MEDIUM, gui) — closing while in `error` left the stale error in the status bar.** Fix:
  the close branch resets to `idle`/`booted` and clears `error`.
- **F16-26 (LOW, bridge) — `inflight`/`desired` never cleared.** Replaced with the generation token +
  an `inflightSrc` ref cleared on settle; the dedup guard now distinguishes done vs in-progress.
- **F16-27 (LOW, bridge) — unmount cleanup ignored an in-flight prewarm boot (worker leak).** Fix:
  the unmount cleanup chains `.then(s => s.close())` onto `prewarming.current`.
- **BUG-2 (MEDIUM, gui) — stale `selectedPart` across a switch showed a nonexistent "partition #N".**
  Fix: App resets `selectedPart` in render phase (the React "adjust state on prop change" pattern)
  when `source` changes, so the freshly-keyed DiskView never renders the old partition.
- **(regression caught during verification)** the initial provider rewrite bumped the generation
  token *before* the dedup guard; a spurious effect re-fire (an inline `mountOpts={{…}}` whose
  identity changed on a parent re-render) then superseded the legitimate in-flight attach, stranding
  it in `attaching`. Fixed by bumping `gen` **after** the dedup guard and memoizing `mountOpts` in
  App.tsx. (Guarded by switch.spec test 4.)

### DEFERRED (documented; not in this round's scope)

- **F16-07 (MEDIUM, gui)** — stacked dialogs each bind a window `keydown` Escape with no
  `stopPropagation`; one Escape closes multiple (`components/ConfirmDialog.tsx:16`). Fix: a modal
  stack / topmost-only handler.
- **F16-08 (MEDIUM, gui)** — the "Disable native" nested confirm has no Escape handler; Escape closes
  the parent Settings dialog and discards the pending toggle (`Settings.tsx:247`).
- **F16-09 (MEDIUM, gui) — ✅ FIXED 2026-10-06** — ConfirmDialog bound Enter on `window`, so Enter
  confirmed whichever button had focus: tabbing to Cancel and pressing Enter ran `onConfirm` (window
  listener) and then `onCancel` (the button's click). The window handler was also what made Enter
  work at all: Chonky binds Enter on `document` through hotkeys-js and calls `preventDefault`, which
  cancels a focused button's activation anywhere on the page while a file list is mounted. Fix: no
  Enter on `window`; the dialog stops Enter from propagating, so Chonky never sees it and the
  focused button (the confirm button by autoFocus) activates natively. Test:
  `flows/confirm-dialog.spec.ts` (web).
- **F16-12 (MEDIUM, gui)** — cancelling the URL dialog mid-probe still opens the disk after the slow
  probe resolves (`components/UrlPromptDialog.tsx:31`). Fix: a cancelled/AbortController guard.
- **F16-13 (MEDIUM, gui)** — a URL is probed three times in wasm mode (dialog + `onSubmitUrl` +
  URLFS) before any data is read (`components/FilePicker.tsx:98`). Fix: probe once.
- **F16-20 (MEDIUM, gui)** — URLFS treats a server that answers the probe 206 but a later GET 200 as
  a full-file download per chunk (`url-fs.ts:117`). Fix: fail hard on a 200 to a ranged GET.
- **F16-21 (LOW, gui)** — no modal focus trap on any dialog; Tab escapes behind the backdrop. Fix: a
  shared focus-trap hook.
- **F16-22 (LOW, gui)** — the TopBar breadcrumb truncates with no `title` tooltip (`TopBar.tsx:18`).
- **F16-23 (LOW, gui) — PARTIAL** — `onDiskSize`'s stale-across-switch half is fixed by the keyed
  DiskView remount; the HEAD-only probe (no Range fallback → the Everything HEAD→400 never yields a
  size) is deferred (`DiskView.tsx:52`). Fix: reuse `utils.probeUrlAhead`'s HEAD→Range fallback.
- **F16-24 (LOW, gui)** — non-http URL schemes (ftp/file/…) surface a misleading CORS error
  (`utils.ts:87`). Fix: validate the scheme up front.
- **F16-25 (LOW, gui)** — dropping a folder / multiple files silently takes only the first (a folder
  becomes a bogus File) (`App.tsx` onDropFile). Fix: detect directory/multi and prompt.
- **F16-28 (LOW, bridge)** — the worker `read` op silently truncates requests > 1 MiB
  (`worker.ts` read). Fix: loop to fill, or document the short-read contract on `readFd`.

### Rejected by adversarial verification (NOT bugs)

prewarm `onProgress` listener "leak" (reclaimed on worker terminate; status-guarded no-op); legacy
file-input value not reset (the picker remounts on every return, so the input is always fresh); wasm
URL name fallback (WasmSession already derives the filename); stale per-row stat fill across a switch
(blocked by the synchronous nav-generation guard); empty/icon-only row names (input not reachable);
global confirm not cleared on source change (harmless); KernelStatusBar long-error overflow (it's a
block div that wraps).

---

## F17 — native: reopening a disk in the same kernel listed no partitions (✅ FIXED 2026-10-05, was High)

**Observed:** first surfaced by `switch.spec.ts` "reopen after an abandoned mid-attach switch" once
the F9 gates came off electron-native: after open multi → open single → open multi, the picker
showed only `[0]` instead of `[0, 1, 2]`. Reproduced below the UI with the addon in plain Node
(single → close → multi: `parts=[]`) and with the **raw** backend too, so it is not QEMU-related.
web/electron-wasm never hit it because every wasm session boots a fresh kernel.

**Root cause:** the session layer named the kernel block device `"vd" + ('a' + disk_id)`
(`anyfs_session.c`). LKL never reuses disk ids (the 2nd disk ever added is id 1 even after the
1st was removed), while the kernel reuses virtio-blk indexes once a removed disk is released —
and names the next disk `vdb` while it is not. Either way the session walked the wrong (or a
missing) `/sys/block/<name>` and found no partitions. Mounting was unaffected because
`anyfs_mount()` uses `lkl_get_virtio_blkdev()`, which maps the id correctly.

**Fix:** `anyfs_sysfs_virtio_disk_name()` (`src/core/anyfs_sysfs.c`) resolves the name through
the disk's virtio-mmio device under the already-mounted `/sys`, mirroring
`lkl_get_virtio_blkdev()`; the session layer uses it for the walk and every `/sys/block` lookup.
Regression test: `tests/test_session_reopen.c` (unit suite) — fails on the old code
(`mbr #3: 0 partition(s)`), passes on the fix.

---

## F18 — native addon errors threw inside the AsyncWorker callback instead of rejecting (✅ FIXED 2026-10-05, was Medium)

**Observed:** while debugging F17, `readdirJson('/missing')` killed a plain-Node script even
though the call had a `.catch()`. `JsonOutWorker` / `StrOutWorker` (`binding.cc`) handled errors
with `ThrowAsJavaScriptException()` followed by `Resolve(null)`: the promise *resolved* with
`null` and an uncaught exception was raised from the N-API callback. In Electron that is an
uncaught exception in the main process, and the renderer received `null` where the
`AnyfsSession` contract promises a `Stat` / `DirEntry[]` / `string`.

**Fix:** both workers now `Reject()` with the error, matching the wasm backend. Verified:
`readdirJson`, `lstatJson` and `readlink` on a missing path reject with `rc=-2`.


---

## F19 — Windows native: quitting with a disk still open hung the process forever (✅ FIXED 2026-10-05, was High)

**Observed:** an Electron probe under wine 10 (Electron 42.3.0 win32-x64, offscreen window, the
win64 `anyfs_native.node` loaded in the main process) opened a qcow2 or a raw image, then called
`app.quit()` without `sessionClose` / `kernelHalt`. `will-quit` fired, but the process never
exited (killed by `timeout` after 300–500 s). This happened with both the pre- and the
post-QEMU-thread addon, and with the raw backend too, so it is not QEMU-related. The same probe
exited in 2–3 s when it called `kernelHalt` before quitting. The real app never halts the
kernel on quit (`window-all-closed` → `app.quit()`), so closing its window with a disk open in
native mode left a process that could not exit. This is very likely part of what F9 looked like
on real Windows.

**Root cause:** `anyfs_kernel_init` registers `anyfs_atexit_cleanup`, which unmounts, removes
disks and halts LKL. Inside a DLL (the addon links libanyfs_core statically into
`anyfs_native.node`), the CRT runs that handler at `DLL_PROCESS_DETACH` during `ExitProcess()`,
and Windows terminates every other thread, LKL's and the QEMU thread included, *before* that.
The first `lkl_sys_*` call then waits for a dead thread forever. The debugger could not attach
(error 5: the process was already exiting). On Linux `atexit` runs while threads still live,
which is why this never showed up there.

**Fix:**
- `anyfs_atexit_cleanup` returns early on Windows when `RtlDllShutdownInProgress()` (ntdll) says
  the process is exiting. The OS reclaims everything; nothing could be cleaned up without the
  kernel's threads anyway. A CLI calling `exit()` is unaffected, since handlers registered in an
  exe run before `ExitProcess` (argued from the documented semantics; not exercised under wine).
- electron-demo `main.ts` halts the native kernel on `will-quit` (bounded by 10 s, skipped
  after an engine fatal), so filesystems are unmounted cleanly before the process exits.

Verified under wine: with the guard, quitting with a qcow2 or raw disk open exits in 3 s. The
F9 switch repro passes in 4 s with the current addon: qcow2 / whole-disk btrfs vmdk / raw GPT
image, 5 rounds of open → list → enter → readdir → read files (about 7 MB from the qcow2 each
round) → close, then halt and quit. The old addon
failed it: it hung after the first file read, and in switch-only mode it hit F17 on the 3rd disk
and then this exit hang.

---

## F20 — hybrid ISO: entering the whole disk after its partition (or the reverse) failed with EBUSY (✅ FIXED 2026-10-05, was High)

**Observed (user, real Windows, native):** open the trusty server ISO, enter the FAT EFI
partition, go back to the partition list and enter the whole disk:
`Error invoking remote method 'anyfs-native:diskEnter': Error: sessionEnter failed: rc=-16`. The
reverse order failed the same way, and the UI blamed an unsupported filesystem. Reproduced on Linux
with the addon. Entering the whole disk twice also failed. The session layer is shared, so every
backend had it. Rarer, on Windows only and not reproduced on Linux: after one failure, every
other image failed too.

**Root cause:**
- The kernel cannot mount a disk and one of its partitions at the same time: both claim the block
  device exclusively, and the second mount gets EBUSY. The UI never leaves a mount when it goes back
  to the partition list, so the first mount was still there.
- Whole-disk enter (`part 0`) had no state. It was not idempotent, `anyfs_session_close` never
  unmounted it, and the disk was then removed under a live mount (a plausible cause of the rare
  everything-fails case).
- An EBUSY mount marked the partition `FAILED` for good.
- Even after a successful leave, an immediate mount could still get EBUSY. LKL's host tasks are
  kernel threads, so umount's final `fput` goes through `delayed_fput`, a jiffy later. A 50 ms
  sleep after the leave made it pass natively.
- **On wasm the device was never released at all: `jiffies` never advanced.** The LKL linker
  script's `jiffies = jiffies_64;` sits outside `SECTIONS{}`, so the incremental wasm kernel link
  never resolved it and left `jiffies` at offset 0 of the first data segment, a stale init-data
  word. `jiffies_64` did tick, and `/proc/timer_list` read `jiffies: 1` forever. Every
  timer-wheel timer and every `schedule_delayed_work()` therefore waited forever, including
  `delayed_fput`, so the unmounted disk stayed claimed and every later mount got EBUSY. All wasm
  bundles had this, back to the first one.

**Fix (`src/core/anyfs_session.c`):**
- Track the whole-disk mount (`whole_state`): enter 0 is idempotent and waits for a concurrent
  enter, leave 0 resets it, and close unmounts it.
- EBUSY leaves a partition retryable instead of `FAILED`.
- When no mount of the session really conflicts, an EBUSY mount is retried for up to 500 ms in
  10 ms steps. That covers the `delayed_fput` window.
- New `ANYFS_MOUNT_REPLACE`: unmount the session's conflicting whole-disk or partition mount
  first. `anyfs_ts_session_enter`, the glue the UI uses on every backend, sets it; ksmbd/nfsd do not,
  so their several-shares-per-disk semantics are unchanged (a conflict there still returns EBUSY).
- `DiskView` explains EBUSY (another mount is still in use) instead of the unsupported-filesystem
  hint.
- `scripts/lkl-wasm-tools/wasm_fix_absolute_brackets.py` now also rebinds plain linker-script
  aliases: `jiffies` gets `jiffies_64`'s segment and offset (it is the low word on little-endian
  wasm32). After the fix, jiffies advance at HZ on wasm (+201 in 2 s), and a whole-disk/partition
  switch takes 11–34 ms instead of failing after 580 ms of retries.

**Tests:** `tests/test_session_whole_part.c` (unit) builds a hybrid FAT12-with-MBR image and covers
EBUSY under default semantics, retry after leave, idempotent whole-disk enter, REPLACE in both
directions, and cleanup on close. It fails on the old code. `flows/hybrid-iso.spec.ts` alternates
EFI partition and whole disk twice on the real ISO. The proper LKL-side fix for the asynchronous
release (host tasks without `PF_KTHREAD`, so `fput` runs as task work at syscall exit) is left for
the LKL tree.

## F21 — Windows native: every mount from the Electron addon crashed the process (✅ FIXED 2026-10-07, was High)

**Observed (Electron 42 under wine + xvfb, the F9 probe with the current win64 addon):** the main
process died with exit code 5 at the first `sessionEnter`; wine reported an access violation in
`liblkl.dll`'s `memcpy` (`lib/string.c`) on a fresh thread, reading exactly at the top of that
thread's stack, then "Exception frame is not in stack limits".

**Root cause:** `mount(2)` copies a whole page from its `data` argument (`copy_mount_options`:
`copy_from_user(copy, data, PAGE_SIZE)`), and LKL's `copy_from_user` is a plain `memcpy` with no
fault handling. `src/core/anyfs_mount.c` passed the mount options from a 64-byte stack buffer, so
every mount read about 4 KiB past it. On Linux and wasm that memory happened to be mapped. In the
addon the mount runs on a libuv worker within a few KiB of the top of the thread's stack; on
Windows the page above is not mapped, so the read faulted.

**Fix:** the options buffer is a full page (`MOUNT_DATA_SIZE`, LKL's `PAGE_SIZE`). The only other
mounts pass `NULL` data.

**Tests:** `tests/test_open_paths.c` now enters on a fresh 256 KiB thread, like the addon; under
wine (`tests/wine/u8-cli.sh`) it exits with 5 before the fix and passes after. The Electron probes
(F9 switch loop over `multi.img` + `trusty-cloud.qcow2`, and the Unicode probe over raw, qcow2,
vmdk and snapshot opens from non-ASCII paths) pass under wine with `xvfb-run`. Running Electron
under wine needs the wine session started inside the X display: `wineserver -k` first, or a
display-less `explorer.exe` from an earlier `winepath` call makes Electron die in `hwnd_util.cc`.

## F22 — web: after a deploy the kernel boot hung behind the CDN (✅ FIXED 2026-10-09, was High)

**Observed (anyfs.kosaka.moe right after the sha-7bcf2cf rollout, fresh headless Chromium):** the
landing prewarm never finished. The last kernel line was `gfs2: GFS2 installed` (the next step,
OpenZFS init, spawns kthreads), the status stayed `attaching`, and no partition appeared. The same
image served directly, bypassing Cloudflare, booted in about 3 s.

**Root cause:** version skew between the files of the wasm bundle, which had fixed names under
`/wasm/`. Cloudflare caches by extension: it kept `/wasm/anyfs.worker.js` (a `.js`) for its default
4 hours (`cf-cache-status: HIT`, `max-age=14400`) while passing `anyfs.mjs` and `anyfs.wasm` through
(`DYNAMIC`). Browsers got the old worker driving the new shim and kernel; the old worker predates the
QEMU/API-thread protocol, and the boot deadlocked once kthreads were spawned. Reproduced locally by
serving the new image with only `wasm/anyfs.worker.js` swapped for the old one: same hang, same last
line.

**Fix:** `vite build` moves the bundle into `/wasm/<content hash>/` and the app loads its worker and
shim from there (`vite.config.ts`, `__ANYFS_WASM_DIR__`). Everything else resolves relative to that
directory (pthread workers via `new URL("anyfs.mjs", import.meta.url)`, the `.wasm` via
`locateFile`), so one build's files can no longer mix with another's. The Caddyfile marks
`/assets/` and `/wasm/<hash>/` immutable and everything else `no-cache`, so the CDN and browsers
revalidate `index.html`.

**Tests:** a cold Playwright Chromium against the image built from the fixed dist: prewarm boot,
the Ubuntu 26.10 cloud image's partitions (GPT, ext4 `cloudimg-rootfs` / `BOOT`, BIOS boot, vfat
`UEFI`), mount #1, download `/etc/os-release` (`VERSION_ID="26.10"`); every wasm request goes to
`/wasm/<hash>/`. The web flows and the electron-wasm smoke flows pass.

## F23 — Win64 shutdown can hang after a successful mount and read (FIXED under Wine, was High)

`test_raw_mount.exe` printed the expected `hello.txt` on NTFS and APFS. Unmount
and disk removal both returned zero, then `anyfs_kernel_halt()` stalled. On
Wine 10 the main thread was in `RtlDeleteTimerQueueEx` via LKL's `timer_free`.
Each new deadline created a separate timer, leaving earlier callbacks active.
The old fork and upstream LKL both reproduced the hang when a 50 ms timer was
immediately rearmed for 10 ms and callbacks were held open for 400 ms.

`patches/linux/mingw/01-nt-host-timer.patch` reuses one thread pool timer per
clock event device. Shutdown disarms it, cancels pending callbacks and waits for
running callbacks. The rearm test fired once and returned. The rebuilt DLL
passed 40 NTFS and 40 APFS reads under Wine, including process exit and image
hash checks. The Windows Server 2025 packaged app on `8057f3c` also halted
cleanly after reading its fixture. The isolated rearm probe ran under Wine.

## F24 — Win64 scheduler jump buffers can break after a copy (FIXED, was High)

On `5437bb4` the packaged Windows app exited with code 127 twice during the
native smoke test, after the kernel console warning and before the first QEMU
open. The same app read the full 3 MiB fixture under Wine. Investigation
uncovered a reproducible problem in the Win64 scheduler path.

LKL's `__switch_to()` copies `sched_jb` to the stack before waking the next
task. `struct lkl_jmp_buf` requires only 8-byte alignment, but the Win64 host
rounded the address up to a 16-byte boundary separately on save and restore.
If the copy has different alignment, the saved registers move by eight bytes
relative to the restore address. `tests/wine/jump-copy.c` reproduced an access
violation with the distributed DLL under Wine 10.

`patches/linux/mingw/02-win64-jump-buffer.patch` uses the paired compiler
builtins on x86-64 Windows. The saved state starts at a fixed offset and the
compiler preserves the nonvolatile registers in the active host stack frame.
All four source and destination alignment combinations passed with the new
DLL. Six consecutive packaged Electron runs under Wine read the expected
bytes, verified the SHA-256 and returned zero from `kernelHalt()`. On
`8057f3c` the Windows Server 2025 runner passed the native and drives smoke
checks, including the same 3 MiB read, SHA-256 and clean shutdown. The
original Windows exit had no stack trace, so its precise cause is unconfirmed.
