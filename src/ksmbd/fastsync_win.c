/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * lkl_fastsync.c — Windows-only fast replacement for LKL host sem/mutex ops.
 *
 * The stock LKL nt-host.c uses CreateSemaphore + WaitForSingleObject for both
 * sem and mutex. Under wine each WaitForSingleObject / ReleaseSemaphore on a
 * kernel HANDLE round-trips through wineserver IPC (~tens of µs). LKL hits
 * these calls thousands of times per request (ksmbd schedule + per-mutex),
 * which dominates the wine-side throughput cost.
 *
 * This file installs faster implementations into the *global* `lkl_host_ops`
 * struct (a non-const, exported global) before lkl_init() runs:
 *
 *   - semaphores: on Win8+ / Wine, int32 counter + dynamically resolved
 *     WaitOnAddress/WakeByAddressSingle (user-mode fast path; wine's
 *     WaitOnAddress is a thin shim over a futex). On Windows 7 SP1, where
 *     api-ms-win-core-synch-l1-2-0.dll is absent, falls back to SRWLOCK +
 *     CONDITION_VARIABLE (all in kernel32.dll, zero kernel handles).
 *   - mutex: CRITICAL_SECTION (user-mode uncontended; wineserver only on
 *     contention). CRITICAL_SECTION is recursive — fine for both modes since
 *     LKL never relies on the kernel detecting a non-recursive double-lock.
 *
 * We do NOT touch ~/linux/tools/lkl/lib/nt-host.c — the override is a runtime
 * pointer swap. Other ops (threads, TLS, timers) keep the stock impl.
 *
 * Forward declarations in <uapi/asm/host_ops.h> declare `struct lkl_sem` and
 * `struct lkl_mutex` as opaque; the layouts in nt-host.c are private to it,
 * so we are free to define our own here — the kernel only ever round-trips
 * the pointers we hand back through sem_* and mutex_* ops.
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <stdint.h>
#include <stdlib.h>
#include <windows.h>
#include <winsock2.h>

#include <lkl_host.h>

/* Resolve WaitOnAddress / WakeByAddressSingle dynamically so the binary has no
 * static import on Win8+ API set api-ms-win-core-synch-l1-2-0.dll and runs on
 * Windows 7 SP1. */
typedef BOOL(WINAPI* pfn_WaitOnAddress)(volatile VOID*, PVOID, SIZE_T, DWORD);
typedef VOID(WINAPI* pfn_WakeByAddressSingle)(PVOID);

static pfn_WaitOnAddress fn_WaitOnAddress;
static pfn_WakeByAddressSingle fn_WakeByAddressSingle;

struct lkl_sem {
	/* Signed so we can detect negative values (waiters waiting). */
	volatile LONG count;
};

struct lkl_sem_win7 {
	SRWLOCK lock;
	CONDITION_VARIABLE cv;
	LONG count;
};

struct lkl_mutex {
	CRITICAL_SECTION cs;
};

/* ─── semaphore (Win8+ / Wine: WaitOnAddress) ──────────────────────── */

static struct lkl_sem* fs_sem_alloc(int count)
{
	struct lkl_sem* s = malloc(sizeof(*s));
	if (!s)
		return NULL;
	s->count = count;
	return s;
}

static void fs_sem_free(struct lkl_sem* s)
{
	free(s);
}

static void fs_sem_up(struct lkl_sem* s)
{
	/* Bump the count, then wake one waiter. We always wake (cheap on the
	 * uncontended path: wine WakeByAddressSingle short-circuits if nobody
	 * is waiting on the address). */
	InterlockedIncrement(&s->count);
	fn_WakeByAddressSingle((PVOID)&s->count);
}

static void fs_sem_down(struct lkl_sem* s)
{
	for (;;) {
		LONG cur = s->count;
		if (cur > 0) {
			if (InterlockedCompareExchange(&s->count, cur - 1,
						       cur) == cur)
				return;
			/* CAS lost — retry. */
			continue;
		}
		/* cur <= 0 — wait until somebody bumps it. The compared value
		 * is `cur`; we wake whenever the address changes away from
		 * `cur`. */
		fn_WaitOnAddress((PVOID)&s->count, &cur, sizeof(cur), INFINITE);
	}
}

/* ─── semaphore (Win7 SP1 fallback: SRWLOCK + CONDITION_VARIABLE) ──── */

static struct lkl_sem* fs_win7_sem_alloc(int count)
{
	struct lkl_sem_win7* s = malloc(sizeof(*s));
	if (!s)
		return NULL;
	InitializeSRWLock(&s->lock);
	InitializeConditionVariable(&s->cv);
	s->count = count;
	return (struct lkl_sem*)s;
}

static void fs_win7_sem_free(struct lkl_sem* p)
{
	free(p);
}

static void fs_win7_sem_up(struct lkl_sem* p)
{
	struct lkl_sem_win7* s = (struct lkl_sem_win7*)p;
	AcquireSRWLockExclusive(&s->lock);
	s->count++;
	/* Wake while holding the lock so a waiter cannot wake, complete, and
	 * free `s` before WakeConditionVariable touches `s->cv`. */
	WakeConditionVariable(&s->cv);
	ReleaseSRWLockExclusive(&s->lock);
}

static void fs_win7_sem_down(struct lkl_sem* p)
{
	struct lkl_sem_win7* s = (struct lkl_sem_win7*)p;
	AcquireSRWLockExclusive(&s->lock);
	while (s->count <= 0)
		SleepConditionVariableSRW(&s->cv, &s->lock, INFINITE, 0);
	s->count--;
	ReleaseSRWLockExclusive(&s->lock);
}

/* ─── mutex ────────────────────────────────────────────────────────── */

static struct lkl_mutex* fs_mutex_alloc(int recursive)
{
	(void)recursive; /* CRITICAL_SECTION is always recursive — safe either
			    way. */
	struct lkl_mutex* m = malloc(sizeof(*m));
	if (!m)
		return NULL;
	InitializeCriticalSection(&m->cs);
	return m;
}

static void fs_mutex_free(struct lkl_mutex* m)
{
	DeleteCriticalSection(&m->cs);
	free(m);
}

static void fs_mutex_lock(struct lkl_mutex* m)
{
	EnterCriticalSection(&m->cs);
}

static void fs_mutex_unlock(struct lkl_mutex* m)
{
	LeaveCriticalSection(&m->cs);
}

/* ─── installer ────────────────────────────────────────────────────── */

void lkl_fastsync_install(void)
{
	HMODULE synch = LoadLibraryW(L"api-ms-win-core-synch-l1-2-0.dll");
	if (synch) {
		fn_WaitOnAddress = (pfn_WaitOnAddress)(void*)GetProcAddress(
		    synch, "WaitOnAddress");
		fn_WakeByAddressSingle =
		    (pfn_WakeByAddressSingle)(void*)GetProcAddress(
			synch, "WakeByAddressSingle");
	}

	if (fn_WaitOnAddress && fn_WakeByAddressSingle) {
		lkl_host_ops.sem_alloc = fs_sem_alloc;
		lkl_host_ops.sem_free = fs_sem_free;
		lkl_host_ops.sem_up = fs_sem_up;
		lkl_host_ops.sem_down = fs_sem_down;
	} else {
		lkl_host_ops.sem_alloc = fs_win7_sem_alloc;
		lkl_host_ops.sem_free = fs_win7_sem_free;
		lkl_host_ops.sem_up = fs_win7_sem_up;
		lkl_host_ops.sem_down = fs_win7_sem_down;
	}

	lkl_host_ops.mutex_alloc = fs_mutex_alloc;
	lkl_host_ops.mutex_free = fs_mutex_free;
	lkl_host_ops.mutex_lock = fs_mutex_lock;
	lkl_host_ops.mutex_unlock = fs_mutex_unlock;
}

#else /* !_WIN32 */

/* POSIX builds keep the stock nt-host? no — they use posix-host. Either way
 * this file is a no-op outside Windows. */
void lkl_fastsync_install(void)
{
}

#endif
