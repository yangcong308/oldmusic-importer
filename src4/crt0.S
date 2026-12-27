/* OldMusic Importer 4 —— crt0.S
 *
 * 为什么需要它：ld64 在缺少 crt1.o 时会把 LC_MAIN 直接指向 _main，
 * 而 _main 的尾声是 pop {r4,r5,r6,r7,pc}（等价 bx lr），
 * dyld 交给 _main 的 lr 并不是"调用 exit"的地址，main 一返回就跳飞 -> SIGSEGV(139)。
 *
 * 这里补一个真正符合 Darwin/ARMv7 约定的 _start：
 *   入口时 sp 指向内核栈顶：[sp]=argc，[sp+4]=argv[0]，其后是 NULL/envp/NULL/apple。
 *   dyld 在跳入口前会把 sp 恢复到内核栈顶（并同时把 argc/argv 放进 r0/r1）；
 *   以 sp 为准读取，与苹果 crt1 的做法一致。
 *   AAPCS 要求调用点 8 字节对齐，因此读完参数后把 sp 向下对齐再 bl。
 *   _exit 属于 libSystem，链接期留为未定义符号，由 dyld 首次调用时解析；
 *   因此 _start 绝不能"返回"，只能 bl _exit，再落死循环。
 */

	.syntax unified
	.text
	.thumb
	.align 2
	.globl _start
	.thumb_func
_start:
	mov	r3, sp			@ 保存原始栈顶（调试用，保留）
	ldr	r0, [sp]		@ argc = *(int *)sp
	adds	r1, sp, #4		@ argv = sp + 4
	bic	sp, sp, #7		@ 8 字节栈对齐，满足 AAPCS
	bl	_main			@ main(argc, argv)
	bl	_exit			@ 若 main 返回，交给 libSystem 退出
1:
	b	1b			@ 不可达兜底
	.size _start, .-_start
