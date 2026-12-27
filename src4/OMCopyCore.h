/* OMCopyCore.h —— 纯 POSIX 的复制内核（第四轮新增）
 *
 * 为什么单独抽出来：
 *   1) "fsync 失败要中止""write 返回 0 不能死循环""临时文件必须 O_EXCL 独占创建"
 *      这三条都是**错误路径**，只在真机上偶发，靠静态阅读证明不了。
 *   2) 抽成不依赖 Foundation 的 C 模块后，可以直接在 Linux runner 上用 gcc 编译、
 *      注入失败的 write/fsync/close 桩，真实执行这些错误路径并留下日志。
 *      同一份源码同时编进 iOS 应用（clang -target armv7-apple-ios6.1.0），
 *      不存在"测试的是另一份代码"的问题。
 *
 * 约束：本文件只用 POSIX（open/read/write/fsync/close/unlink/rename），
 *       不引用 Foundation / UIKit，不用 C99 之后的语法糖。
 */
#ifndef OM_COPY_CORE_H
#define OM_COPY_CORE_H

#include <stddef.h>
#include <sys/types.h>

/* 可注入的系统调用表：默认指向 libc，测试时可替换成会失败的桩 */
typedef struct {
    int     (*open)(const char *path, int flags, int mode);
    ssize_t (*read)(int fd, void *buf, size_t n);
    ssize_t (*write)(int fd, const void *buf, size_t n);
    int     (*fsync)(int fd);
    int     (*close)(int fd);
    int     (*unlink)(const char *path);
    int     (*rename)(const char *from, const char *to);
} OMSys;

const OMSys *OMDefaultSys(void);

/* 复制结果码 */
typedef enum {
    OMCOPY_OK = 0,
    OMCOPY_CANCELLED = 1,
    OMCOPY_READ_ERR = 2,
    OMCOPY_WRITE_ERR = 3,   /* write 返回 -1 */
    OMCOPY_WRITE_ZERO = 4,  /* write 返回 0（必须当失败，否则死循环） */
    OMCOPY_FSYNC_ERR = 5,
    OMCOPY_CLOSE_ERR = 6
} OMCopyStatus;

/* 每读完一块（且已完整写出）回调一次，用来算 SHA-256 / 报进度。
 * 返回非 0 表示调用方要求中止（例如取消），内核会按 CANCELLED 收尾。 */
typedef int (*OMChunkFn)(const unsigned char *buf, size_t n, void *ctx);

/* 独占创建临时文件：<final>.part-<pid>，冲突则 <final>.part-<pid>-1, -2 ...
 * - 一律 O_CREAT|O_EXCL，**不可能覆盖已有文件**
 * - 冲突只换名字重试，绝不删除未知文件
 * - max_attempts 为总尝试次数上限（>=1）；用尽后返回 -1 且 errno = EEXIST
 * - 成功时把实际用到的路径写进 out（NUL 结尾），返回 fd
 */
int OMOpenExclusivePart(const OMSys *sys, const char *finalPath, char *out, size_t outLen,
                        int maxAttempts, int *errOut);

/* 把 srcFd 的全部内容写到 dstFd，写完 fsync 并 close（dstFd 由本函数负责关闭）。
 * srcFd 由调用方关闭。
 * - write 返回 -1 → OMCOPY_WRITE_ERR；write 返回 0 → OMCOPY_WRITE_ZERO
 * - fsync 失败 → OMCOPY_FSYNC_ERR；close 失败 → OMCOPY_CLOSE_ERR
 * - 任何失败都会先尝试 close(dstFd) 再返回，绝不把失败报成成功
 * - stageOut / errnoOut 回填"失败阶段"与 errno，便于写进日志与结果
 */
OMCopyStatus OMCopyFd(const OMSys *sys, int srcFd, int dstFd,
                      unsigned char *buf, size_t bufLen,
                      unsigned long long *doneOut,
                      OMChunkFn onChunk, void *ctx,
                      volatile int *cancel,
                      const char **stageOut, int *errnoOut);

#endif /* OM_COPY_CORE_H */
