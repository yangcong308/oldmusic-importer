/* OMCopyCore.c —— 见 OMCopyCore.h 的设计说明 */

#include "OMCopyCore.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int om_open(const char *p, int f, int m) { return open(p, f, m); }
static ssize_t om_read(int fd, void *b, size_t n) { return read(fd, b, n); }
static ssize_t om_write(int fd, const void *b, size_t n) { return write(fd, b, n); }
static int om_fsync(int fd) { return fsync(fd); }
static int om_close(int fd) { return close(fd); }
static int om_unlink(const char *p) { return unlink(p); }
static int om_rename(const char *a, const char *b) { return rename(a, b); }

static const OMSys gDefaultSys = {
    om_open, om_read, om_write, om_fsync, om_close, om_unlink, om_rename
};

const OMSys *OMDefaultSys(void) { return &gDefaultSys; }

int OMOpenExclusivePart(const OMSys *sys, const char *finalPath, char *out, size_t outLen,
                        int maxAttempts, int *errOut)
{
    int attempt;
    if (errOut) {
        *errOut = 0;
    }
    if (sys == NULL || finalPath == NULL || out == NULL || outLen == 0) {
        if (errOut) {
            *errOut = EINVAL;
        }
        return -1;
    }
    if (maxAttempts < 1) {
        maxAttempts = 1;
    }

    for (attempt = 0; attempt < maxAttempts; attempt++) {
        int n;
        int fd;
        if (attempt == 0) {
            n = snprintf(out, outLen, "%s.part-%d", finalPath, (int)getpid());
        } else {
            n = snprintf(out, outLen, "%s.part-%d-%d", finalPath, (int)getpid(), attempt);
        }
        if (n < 0 || (size_t)n >= outLen) {
            if (errOut) {
                *errOut = ENAMETOOLONG;
            }
            return -1;
        }

        /* O_EXCL 保证"不存在才创建"，天然不会覆盖任何已有文件；
         * 冲突（EEXIST）只换下一个名字，绝不 unlink 别人的东西。 */
        fd = sys->open(out, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd >= 0) {
            return fd;
        }
        if (errno != EEXIST) {
            if (errOut) {
                *errOut = errno;
            }
            out[0] = '\0';
            return -1;
        }
        /* 名字被占用：继续下一次尝试 */
    }

    if (errOut) {
        *errOut = EEXIST;
    }
    out[0] = '\0';
    return -1;
}

OMCopyStatus OMCopyFd(const OMSys *sys, int srcFd, int dstFd,
                      unsigned char *buf, size_t bufLen,
                      unsigned long long *doneOut,
                      OMChunkFn onChunk, void *ctx,
                      volatile int *cancel,
                      const char **stageOut, int *errnoOut)
{
    unsigned long long done = 0;
    OMCopyStatus status = OMCOPY_OK;
    const char *stage = "none";
    int err = 0;

    if (stageOut) {
        *stageOut = "none";
    }
    if (errnoOut) {
        *errnoOut = 0;
    }

    for (;;) {
        ssize_t rn;
        ssize_t off;

        if (cancel && *cancel) {
            status = OMCOPY_CANCELLED;
            stage = "cancel";
            break;
        }

        rn = sys->read(srcFd, buf, bufLen);
        if (rn < 0) {
            status = OMCOPY_READ_ERR;
            stage = "read";
            err = errno;
            break;
        }
        if (rn == 0) {
            break; /* 正常结束 */
        }

        off = 0;
        while (off < rn) {
            ssize_t wn = sys->write(dstFd, buf + off, (size_t)(rn - off));
            if (wn < 0) {
                status = OMCOPY_WRITE_ERR;
                stage = "write";
                err = errno;
                break;
            }
            if (wn == 0) {
                /* write() 返回 0 表示这一轮什么都没写进去。
                 * 如果继续循环就是死循环，必须按失败处理。 */
                status = OMCOPY_WRITE_ZERO;
                stage = "write";
                err = EIO;
                break;
            }
            off += wn; /* 只有写入了正数字节才推进偏移 */
        }
        if (status != OMCOPY_OK) {
            break;
        }

        if (onChunk && onChunk(buf, (size_t)rn, ctx) != 0) {
            status = OMCOPY_CANCELLED;
            stage = "cancel";
            break;
        }
        done += (unsigned long long)rn;
    }

    if (status == OMCOPY_OK) {
        if (sys->fsync(dstFd) != 0) {
            status = OMCOPY_FSYNC_ERR;
            stage = "fsync";
            err = errno;
        }
    }

    /* 无论成功失败，dstFd 都由本函数关闭，且 close 的错误也要判 */
    if (sys->close(dstFd) != 0) {
        if (status == OMCOPY_OK) {
            status = OMCOPY_CLOSE_ERR;
            stage = "close";
            err = errno;
        }
    }
    if (doneOut) {
        *doneOut = done;
    }
    if (stageOut) {
        *stageOut = stage;
    }
    if (errnoOut) {
        *errnoOut = err;
    }
    return status;
}
