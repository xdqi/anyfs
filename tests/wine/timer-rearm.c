// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Exercise Win64 host timers without booting a kernel. Run under Wine with
 * the generated headers and DLL from the same build, from the repo root.
 *
 *   lkl=$PWD/lkl-mingw64/tools/lkl
 *   x86_64-w64-mingw32-gcc -I"$lkl/include" tests/wine/timer-rearm.c \
 *       "$lkl/lib/liblkl.dll" -o "$lkl/lib/timer-rearm.exe"
 *   timeout 10 wine "$lkl/lib/timer-rearm.exe"
 */
#include <lkl/asm/host_ops.h>
#include <stdio.h>
#include <windows.h>

extern struct lkl_host_operations lkl_host_ops;
static HANDLE started;
static LONG fired, finished;

static void callback(void)
{
	InterlockedIncrement(&fired);
	SetEvent(started);
	/* Keep callbacks active while timer_free drains them. */
	Sleep(400);
	InterlockedIncrement(&finished);
}

int main(void)
{
	struct lkl_host_operations* ops = &lkl_host_ops;
	started = CreateEventW(NULL, TRUE, FALSE, NULL);
	if (!started)
		return 1;
	void* timer = ops->timer_alloc(callback);
	if (!timer || ops->timer_set_oneshot(timer, 50000000) ||
	    ops->timer_set_oneshot(timer, 10000000))
		return 2;
	if (WaitForSingleObject(started, 2000) != WAIT_OBJECT_0)
		return 3;
	/* Wait past both deadlines. Only the second should fire. */
	Sleep(100);
	ops->timer_free(timer);
	CloseHandle(started);
	printf("timer callbacks started %ld, finished %ld\n", fired, finished);
	return fired != 1 || finished != 1;
}
