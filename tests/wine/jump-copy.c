// SPDX-License-Identifier: GPL-2.0
/*
 * LKL saves a host task's jump buffer in thread_info and __switch_to()
 * copies it onto the stack before resuming. The two objects need only
 * satisfy the alignment of struct lkl_jmp_buf, which is 8 on Win64.
 *
 *   lkl=$PWD/lkl-mingw64/tools/lkl
 *   x86_64-w64-mingw32-gcc -O2 -I"$lkl/include" tests/wine/jump-copy.c \
 *       "$lkl/lib/liblkl.dll" -o "$lkl/lib/jump-copy.exe"
 *   timeout 10 wine "$lkl/lib/jump-copy.exe"
 */
#include <lkl/asm/host_ops.h>
#include <stdint.h>
#include <stdio.h>

extern struct lkl_host_operations lkl_host_ops;

struct pair {
	struct lkl_jmp_buf aligned;
	uint64_t padding;
	struct lkl_jmp_buf shifted;
};

static _Alignas(16) struct pair buffers;
static struct lkl_jmp_buf *saved, *copy;
static int jumps;

static void resume_copy(void)
{
	*copy = *saved;
	jumps++;
	lkl_host_ops.jmp_buf_longjmp(copy, 1);
	jumps = -1;
}

int main(void)
{
	if ((uintptr_t)&buffers.shifted % 16 != 8)
		return 2;
	for (int i = 0; i < 4; i++) {
		saved = i & 1 ? &buffers.shifted : &buffers.aligned;
		copy = i & 2 ? &buffers.shifted : &buffers.aligned;
		lkl_host_ops.jmp_buf_set(saved, resume_copy);
		if (jumps != i + 1)
			return 1;
	}
	puts("Win64 jump buffers survived all four alignment combinations");
	return 0;
}
