/* OldMusic Importer 4 —— crt0.S（Darwin / ARMv7 入口）
 *
 * 为何需要它：ld64 在没有 crt1.o 时会把 LC_MAIN 直接指向 _main，
 * 而 _main 的尾声是 pop {r4,r5,r6,r7,pc}（等价 bx lr）；dyld 交给 _main 的 lr
 * 并不是“调用 exit”的地址，main 一返回就跳飞 -> SIGSEGV(139)。
 *
 * 入口契约的依据（不是猜的）：本仓库附带对 Apple 自己的 crt1.o（SDK 9.3，
 * usr/lib/crt1.o，armv7 切片）的反汇编，其 start 段实际是：
 *
 *     ldr  r0, [sp]              @ argc = *(int *)sp
 *     add  r1, sp, #4            @ argv = sp + 4
 *     add  r4, r0, #1
 *     add  r2, r1, r4, lsl #2    @ envp = argv + (argc + 1) * 4
 *     bic  sp, sp, #7            @ 8 字节栈对齐（AAPCS）
 *     mov  r3, r2                @ 再从 envp 往后走到 apple 向量
 *     ...                        @ 循环 ldr r4,[r3],#4 直到 0
 *     blx  <lazy stub>_main      @ main(argc, argv, envp, apple)
 *     bx   <lazy stub>_exit      @ 尾部调用 _exit，绝不返回
 *
 * 由此可以确定的事实（与本文件实现逐条对应）：
 *   1) 参数来自**内核初始栈**：[sp]=argc、[sp+4]=argv[0]…，不是由 dyld 放进 r0/r1。
 *      （早期注释写的“r0/r1 也被置为 argc/argv”是错的，已更正。）
 *   2) 栈对齐发生在读取 argc/argv/envp 之后，用 bic sp,sp,#7 向下取整。
 *   3) main 之后必须走 _exit，不允许 ret；本文件用 bl _exit + 死循环兜底。
 *   4) Apple 版会把 envp/apple 也放进 r2/r3，并顺带设置 _NXArgc/_NXArgv/_environ/
 *      ___progname。本 App 的 main 只用 argc/argv，因此这里不传 r2/r3；
 *      这些全局符号也都不引用（避免多出无谓的绑定项）。
 *   5) LC_MAIN 的入口地址不带 Thumb 的 bit0，所以整段用 ARM 指令（.arm），
 *      符号 _start 不带 bit0，静态检查才能用“LC_MAIN 入口 == _start”作硬判据。
 *   6) _exit 由 /usr/lib/libSystem.B.dylib 提供（真机上 libSystem.B 转发到
 *      libsystem_c.dylib），链接期是两级绑定的未定义符号，不在这里自己实现。
 */

	.syntax unified
	.arm
	.text
	.align 2
	.globl _start
_start:
	ldr	r0, [sp]		@ argc = *(int *)sp
	add	r1, sp, #4		@ argv = (char **)(sp + 4)
	bic	sp, sp, #7		@ 8 字节栈对齐（AAPCS），在读完 argc/argv 之后
	bl	_main			@ main(argc, argv)
	bl	_exit			@ main 若返回，交给 libSystem 正常退出（r0 = 返回值）
1:
	b	1b			@ 不可达兜底，绝不 ret / bx lr
