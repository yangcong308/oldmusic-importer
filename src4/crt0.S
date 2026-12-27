/* OldMusic Importer 4 —— crt0.S（Darwin / ARMv7 入口）
 *
 * 为何需要它：ld64 在没有 crt1.o 时会把 LC_MAIN 直接指向 _main，
 * 而 _main 的尾声是 pop {r4,r5,r6,r7,pc}（等价 bx lr）；dyld 交给 _main 的 lr
 * 并不是“调用 exit”的地址，main 一返回就跳飞 -> SIGSEGV(139)。
 *
 * 本文件按苹果 crt1 的做法重建入口契约：
 *   1) dyld 跳入前 sp 指向内核栈顶：[sp] = argc, [sp+4] = argv[0]，之后是 NULL、envp、NULL、apple 向量；
 *      同时 r0/r1 也被 dyld 置为 argc/argv。这里以 sp 为准读取，不依赖寄存器约定。
 *   2) main 只需要 argc/argv（envp 不使用），故不额外计算 envp。
 *   3) AAPCS：调用前要求 sp 8 字节对齐，用 bic sp, sp, #7 向下取整（不破坏其上的 argc/argv 区域）。
 *   4) _exit 属于 libSystem，链接期保留为未定义符号，由 dyld 首次调用时绑定；
 *      所以 _start 不允许返回，只能 bl _exit，再落死循环兜底。
 *   5) 用 ARM 指令而非 Thumb：LC_MAIN 的入口地址不带 bit0，符号 _start 也就不带 bit0，
 *      纸质检查可以确认“LC_MAIN 入口 == _start”，不会与 Thumb 标记位混淆。
 */

	.syntax unified
	.text
	.align 2
	.globl _start
_start:
	mov	r3, sp			@ 保存原始栈顶（仅调试参考）
	ldr	r0, [sp]		@ argc = *(int *)sp
	add	r1, sp, #4		@ argv = (char **)(sp + 4)
	bic	sp, sp, #7		@ 8 字节栈对齐（AAPCS）
	bl	_main			@ main(argc, argv)
	bl	_exit			@ main 若返回，交给 libSystem 正常退出
1:
	b	1b			@ 不可达兜底，绝不 ret/bx lr
