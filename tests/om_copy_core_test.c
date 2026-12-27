/* om_copy_core_test.c —— 复制内核错误路径的宿主机（Linux）真实执行测试
 *
 * 诚实口径：
 *   - 跑的是**真正参与 iOS 构建的同一份 src4/OMCopyCore.c**，用 gcc 编成 Linux 原生程序；
 *     测的是内核的控制流与错误处理，不涉及 Foundation/UIKit，也不等于真机文件系统语义。
 *   - 失败注入靠替换 OMSys 的函数指针（write 返回 0 / -1，fsync / close / read 返回 -1），
 *     不改被测代码的任何分支。
 *   - 临时文件冲突用真实文件系统制造（先占住 .part-<pid>），不是模拟。
 */
#include "OMCopyCore.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int g_fail = 0;
static int g_total = 0;

#define CHECK(cond, fmt, ...)                                            \
    do {                                                                 \
        g_total++;                                                       \
        if (!(cond)) {                                                   \
            g_fail++;                                                    \
            printf("  [FAIL] " fmt "\n", ##__VA_ARGS__);                  \
        } else {                                                         \
            printf("  [ok]   " fmt "\n", ##__VA_ARGS__);                  \
        }                                                                \
    } while (0)

/* ---------------- 可注入的系统调用表 ---------------- */

static ssize_t (*g_write_hook)(int, const void *, size_t);
static int (*g_fsync_hook)(int);
static int (*g_close_hook)(int);
static ssize_t (*g_read_hook)(int, void *, size_t);
static int g_zero_once = 0;

static ssize_t inj_write(int fd, const void *b, size_t n)
{
    if (g_write_hook) return g_write_hook(fd, b, n);
    return write(fd, b, n);
}
static int inj_fsync(int fd)
{
    if (g_fsync_hook) return g_fsync_hook(fd);
    return fsync(fd);
}
static int inj_close(int fd)
{
    if (g_close_hook) return g_close_hook(fd);
    return close(fd);
}
static ssize_t inj_read(int fd, void *b, size_t n)
{
    if (g_read_hook) return g_read_hook(fd, b, n);
    return read(fd, b, n);
}

static int inj_open(const char *p, int f, int m) { return open(p, f, m); }

static const OMSys gTestSys = { inj_open, inj_read, inj_write, inj_fsync, inj_close, unlink, rename };

static void reset_hooks(void)
{
    g_write_hook = NULL;
    g_fsync_hook = NULL;
    g_close_hook = NULL;
    g_read_hook = NULL;
    g_zero_once = 0;
}

static ssize_t hook_write_zero(int fd, const void *b, size_t n)
{
    (void)fd; (void)b;
    if (!g_zero_once) { g_zero_once = 1; return 0; }
    return (ssize_t)n;
}
static ssize_t hook_write_eio(int fd, const void *b, size_t n)
{ (void)fd; (void)b; (void)n; errno = EIO; return -1; }
static ssize_t hook_read_eio(int fd, void *b, size_t n)
{ (void)fd; (void)b; (void)n; errno = EIO; return -1; }
static int hook_fsync_eio(int fd) { (void)fd; errno = EIO; return -1; }
static int hook_close_eio(int fd) { (void)fd; errno = EIO; return -1; }
static int hook_cancel_flag = 0;
static int hook_chunk_cancel(const unsigned char *b, size_t n, void *ctx)
{ (void)b; (void)n; (void)ctx; return hook_cancel_flag; }

/* ---------------- 工具 ---------------- */

static char g_dir[512];

static void path_join(char *out, size_t n, const char *name)
{ snprintf(out, n, "%s/%s", g_dir, name); }

static int write_file(const char *p, const void *data, size_t n)
{
    int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    ssize_t w;
    if (fd < 0) return -1;
    w = write(fd, data, n);
    close(fd);
    return (w == (ssize_t)n) ? 0 : -1;
}

static long file_size(const char *p)
{
    struct stat st;
    return (stat(p, &st) == 0) ? (long)st.st_size : -1;
}

static int file_equals(const char *p, const void *data, size_t n)
{
    char buf[65536];
    int fd;
    ssize_t r, off = 0;
    if (file_size(p) != (long)n) return 0;
    fd = open(p, O_RDONLY);
    if (fd < 0) return 0;
    while (off < (ssize_t)n) {
        r = read(fd, buf, sizeof(buf));
        if (r <= 0) { close(fd); return 0; }
        if (memcmp(buf, (const char *)data + off, (size_t)r) != 0) { close(fd); return 0; }
        off += r;
    }
    close(fd);
    return 1;
}

/* 模拟调用方：打开源 -> 独占建临时 -> 内核复制 -> （成功才由调用方 rename） */
static OMCopyStatus do_copy(const char *srcPath, const char *finalPath,
                            char *partOut, size_t partLen, unsigned long long *done,
                            const char **stage, int *err, OMChunkFn cb)
{
    unsigned char buf[4096];
    int srcFd, dstFd, oerr = 0;
    OMCopyStatus st;

    srcFd = open(srcPath, O_RDONLY);
    if (srcFd < 0) return OMCOPY_READ_ERR;
    dstFd = OMOpenExclusivePart(&gTestSys, finalPath, partOut, partLen, 8, &oerr);
    if (dstFd < 0) { close(srcFd); return OMCOPY_WRITE_ERR; }
    st = OMCopyFd(&gTestSys, srcFd, dstFd, buf, sizeof(buf), done, cb, NULL, NULL, stage, err);
    close(srcFd);
    return st;
}

/* ---------------- 用例 ---------------- */

static void t1_success(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;
    char *big;
    int i;
    const char *small = "hello-oldmusic-4";

    printf("\n[T1] 正常路径：内容一致 + fsync + rename\n");
    reset_hooks();
    path_join(src, sizeof(src), "t1.src");
    path_join(final, sizeof(final), "t1.dst");
    unlink(final);
    write_file(src, small, strlen(small));
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_OK, "小文件状态=OK（实际 %d）", (int)st);
    CHECK(done == strlen(small), "写入字节数=%llu（期望 %zu）", done, strlen(small));
    CHECK(rename(part, final) == 0, "rename 落位成功");
    CHECK(file_equals(final, small, strlen(small)), "目标内容与源一致");

    path_join(src, sizeof(src), "t1b.src");
    path_join(final, sizeof(final), "t1b.dst");
    unlink(final);
    big = malloc(200 * 1024);
    for (i = 0; i < 200 * 1024; i++) big[i] = (char)('A' + (i % 26));
    write_file(src, big, 200 * 1024);
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_OK, "200KB 状态=OK");
    CHECK(done == 200ULL * 1024ULL, "200KB 全部写出（实际 %llu）", done);
    rename(part, final);
    CHECK(file_equals(final, big, 200 * 1024), "200KB 内容一致");
    free(big);
}

static void t2_write_zero(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;

    printf("\n[T2] write 返回 0：判失败、不死循环、不推进偏移\n");
    reset_hooks();
    path_join(src, sizeof(src), "t2.src");
    path_join(final, sizeof(final), "t2.dst");
    unlink(final);
    write_file(src, "0123456789", 10);
    g_write_hook = hook_write_zero;
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_WRITE_ZERO, "状态=WRITE_ZERO（实际 %d）", (int)st);
    CHECK(stage && strcmp(stage, "write") == 0, "失败阶段=write（实际 %s）", stage ? stage : "(null)");
    CHECK(err == EIO, "errno=EIO（实际 %d）", err);
    CHECK(done == 0, "done=0（0 字节未被当成成功）");
    unlink(part);
}

static void t3_write_err(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;

    printf("\n[T3] write 返回 -1/EIO\n");
    reset_hooks();
    path_join(src, sizeof(src), "t3.src");
    path_join(final, sizeof(final), "t3.dst");
    unlink(final);
    write_file(src, "abcdefghij", 10);
    g_write_hook = hook_write_eio;
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_WRITE_ERR, "状态=WRITE_ERR（实际 %d）", (int)st);
    CHECK(stage && strcmp(stage, "write") == 0, "失败阶段=write");
    CHECK(err == EIO, "errno=EIO（实际 %d）", err);
    CHECK(done == 0, "done=0");
    unlink(part);
}

static void t4_fsync_err_keeps_target(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;

    printf("\n[T4] fsync 失败：中止 + 原目标文件不被破坏\n");
    reset_hooks();
    path_join(src, sizeof(src), "t4.src");
    path_join(final, sizeof(final), "t4.dst");
    unlink(final);
    write_file(src, "NEWDATA-newdata", 15);
    write_file(final, "OLDDATA", 7);
    g_fsync_hook = hook_fsync_eio;
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_FSYNC_ERR, "状态=FSYNC_ERR（实际 %d）", (int)st);
    CHECK(stage && strcmp(stage, "fsync") == 0, "失败阶段=fsync（实际 %s）", stage ? stage : "(null)");
    CHECK(err == EIO, "errno=EIO（实际 %d）", err);
    CHECK(file_equals(final, "OLDDATA", 7), "原目标文件内容仍是 OLDDATA");
    CHECK(access(part, F_OK) == 0, "失败后临时文件仍存在（由调用方清理）");
    unlink(part);
    CHECK(access(part, F_OK) != 0, "调用方清理后临时文件消失");
}

static void t5_close_err(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;

    printf("\n[T5] close 失败（EIO）：不能报成功\n");
    reset_hooks();
    path_join(src, sizeof(src), "t5.src");
    path_join(final, sizeof(final), "t5.dst");
    unlink(final);
    write_file(src, "xyz", 3);
    g_close_hook = hook_close_eio;
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_CLOSE_ERR, "状态=CLOSE_ERR（实际 %d）", (int)st);
    CHECK(stage && strcmp(stage, "close") == 0, "失败阶段=close");
    CHECK(err == EIO, "errno=EIO");
    unlink(part);
}

static void t6_read_err(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;

    printf("\n[T6] read 返回 -1/EIO\n");
    reset_hooks();
    path_join(src, sizeof(src), "t6.src");
    path_join(final, sizeof(final), "t6.dst");
    unlink(final);
    write_file(src, "readerr", 7);
    g_read_hook = hook_read_eio;
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_READ_ERR, "状态=READ_ERR（实际 %d）", (int)st);
    CHECK(stage && strcmp(stage, "read") == 0, "失败阶段=read");
    CHECK(err == EIO, "errno=EIO");
    unlink(part);
}

static void t7_cancel(void)
{
    char src[600], final[600], part[600];
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;
    char *big = malloc(300 * 1024);
    int i;

    printf("\n[T7] 取消：返回 CANCELLED，临时文件由调用方清理\n");
    reset_hooks();
    for (i = 0; i < 300 * 1024; i++) big[i] = 'x';
    path_join(src, sizeof(src), "t7.src");
    path_join(final, sizeof(final), "t7.dst");
    unlink(final);
    write_file(src, big, 300 * 1024);
    hook_cancel_flag = 1;
    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, hook_chunk_cancel);
    CHECK(st == OMCOPY_CANCELLED, "状态=CANCELLED（实际 %d）", (int)st);
    unlink(part);
    free(big);
}

static void t8_excl_conflict(void)
{
    char src[600], final[600], part[600], occupied[1100];
    int fd;
    OMCopyStatus st; const char *stage = NULL; int err = 0;
    unsigned long long done = 0;

    printf("\n[T8] 临时文件名冲突：换名字重试，且不删除已占用的文件\n");
    reset_hooks();
    path_join(src, sizeof(src), "t8.src");
    path_join(final, sizeof(final), "t8.dst");
    unlink(final);
    write_file(src, "payload-8", 9);

    snprintf(occupied, sizeof(occupied), "%s.part-%d", final, (int)getpid());
    fd = open(occupied, O_WRONLY | O_CREAT | O_EXCL, 0644);
    CHECK(fd >= 0, "先占住 %s", occupied);
    if (fd >= 0) {
        if (write(fd, "PRESERVE", 8) != 8) printf("  [warn] 占位写入不完整\n");
        close(fd);
    }

    st = do_copy(src, final, part, sizeof(part), &done, &stage, &err, NULL);
    CHECK(st == OMCOPY_OK, "复制仍然成功（状态 %d）", (int)st);
    CHECK(strcmp(part, occupied) != 0, "实际临时名换了：%s", part);
    CHECK(file_equals(occupied, "PRESERVE", 8), "被占用的文件内容未被改动/删除");
    CHECK(file_size(part) == 9, "新临时文件大小=9（实际 %ld）", file_size(part));
    unlink(part);
    unlink(occupied);
}

static void t9_excl_exhaust(void)
{
    char final[600], part[600], name[1100];
    int i, created = 0;
    int oerr = 0;
    int fd;

    printf("\n[T9] 重试上限耗尽：返回 EEXIST，且不清空别人的文件\n");
    path_join(final, sizeof(final), "t9.dst");
    unlink(final);
    for (i = 0; i < 4; i++) {
        if (i == 0) snprintf(name, sizeof(name), "%s.part-%d", final, (int)getpid());
        else snprintf(name, sizeof(name), "%s.part-%d-%d", final, (int)getpid(), i);
        fd = open(name, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd >= 0) { if (write(fd, "X", 1) != 1) printf("  [warn] 占位写入不完整\n"); close(fd); created++; }
    }
    fd = OMOpenExclusivePart(&gTestSys, final, part, sizeof(part), 4, &oerr);
    CHECK(fd < 0, "返回 -1（重试上限 4 用尽）");
    CHECK(oerr == EEXIST, "errno=EEXIST（实际 %d）", oerr);
    CHECK(part[0] == '\0', "out 被清空");
    for (i = 0; i < created; i++) {
        if (i == 0) snprintf(name, sizeof(name), "%s.part-%d", final, (int)getpid());
        else snprintf(name, sizeof(name), "%s.part-%d-%d", final, (int)getpid(), i);
        CHECK(file_size(name) == 1, "占位文件 %s 仍是 1 字节", name);
        unlink(name);
    }
}

int main(void)
{
    snprintf(g_dir, sizeof(g_dir), "/tmp/omcopy-core-test-%d", (int)getpid());
    mkdir(g_dir, 0755);

    printf("=== OMCopyCore 错误路径测试（宿主机真实执行）===\n");
    printf("工作目录: %s\n", g_dir);

    t1_success();
    t2_write_zero();
    t3_write_err();
    t4_fsync_err_keeps_target();
    t5_close_err();
    t6_read_err();
    t7_cancel();
    t8_excl_conflict();
    t9_excl_exhaust();

    printf("\n=== 汇总：%d 项断言，失败 %d ===\n", g_total, g_fail);
    if (g_fail == 0) {
        printf("RESULT: PASS\n");
    } else {
        printf("RESULT: FAIL\n");
    }
    return (g_fail == 0) ? 0 : 1;
}
