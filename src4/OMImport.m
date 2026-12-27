#import "OMApp.h"
#import "OMCopyCore.h"

#import <CommonCrypto/CommonDigest.h>
#include <stdlib.h>
#include <limits.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>
#import <time.h>
#import <sys/stat.h>
#import <sys/mount.h>

#define OM_CHUNK 65536

static NSString *OMFileSHA256(NSString *path, unsigned long long *bytesOut, int *errOut)
{
    int fd = open([path fileSystemRepresentation], O_RDONLY);
    if (fd < 0) {
        if (errOut) {
            *errOut = errno;
        }
        return nil;
    }
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unsigned char buf[OM_CHUNK];
    ssize_t n = 0;
    unsigned long long total = 0;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        total += (unsigned long long)n;
    }
    int e = (n < 0) ? errno : 0;
    close(fd);
    if (e) {
        if (errOut) {
            *errOut = e;
        }
        return nil;
    }
    unsigned char md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(md, &ctx);
    if (bytesOut) {
        *bytesOut = total;
    }
    return OMHexString(md, CC_SHA256_DIGEST_LENGTH);
}

/* 依据重名策略决定最终路径；*skip=YES 表示按策略跳过 */
static NSString *OMResolveDest(NSString *dir, NSString *name, NSInteger mode, BOOL *skip)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = [dir stringByAppendingPathComponent:name];
    if (![fm fileExistsAtPath:path]) {
        return path;
    }
    if (mode == 1) {
        *skip = YES;
        return nil;
    }
    if (mode == 2) {
        return path;
    }
    NSString *base = [name stringByDeletingPathExtension];
    NSString *ext = [name pathExtension];
    NSInteger i;
    for (i = 1; i < 1000; i++) {
        NSString *cand = [ext length] > 0
            ? [NSString stringWithFormat:@"%@-%ld.%@", base, (long)i, ext]
            : [NSString stringWithFormat:@"%@-%ld", base, (long)i];
        NSString *p = [dir stringByAppendingPathComponent:cand];
        if (![fm fileExistsAtPath:p]) {
            return p;
        }
    }
    return nil;
}

/* ===================== 复制引擎 ===================== */

@interface OMCopyEngine : NSObject {
    NSString *_src;
    NSString *_dstDir;
    BOOL _verify;
    NSInteger _conflict;
    id _target;
    SEL _progressSel;
    SEL _doneSel;
    volatile int _cancel;
}
- (id)initWithSource:(NSString *)src
             destDir:(NSString *)dir
              verify:(BOOL)verify
            conflict:(NSInteger)conflict
              target:(id)target
            progress:(SEL)progressSel
                done:(SEL)doneSel;
- (void)start;
- (void)cancel;
@end

/* 分块回调：算 SHA-256 + 限频报进度（真正的写盘循环在 OMCopyCore.c） */
typedef struct {
    CC_SHA256_CTX      *ctx;
    OMCopyEngine       *engine;
    unsigned long long  total;
    unsigned long long  done;
    time_t              lastPost;
} OMChunkCtx;

static int OMEngineChunkCB(const unsigned char *buf, size_t n, void *ctxp)
{
    OMChunkCtx *c = (OMChunkCtx *)ctxp;
    time_t now;
    if (c == NULL || c->ctx == NULL) {
        return 1;
    }
    CC_SHA256_Update(c->ctx, buf, (CC_LONG)n);
    c->done += (unsigned long long)n;
    now = time(NULL);
    if (now != c->lastPost) {
        c->lastPost = now;
        [c->engine postProgress:[NSArray arrayWithObjects:
                                 [NSNumber numberWithUnsignedLongLong:c->done],
                                 [NSNumber numberWithUnsignedLongLong:c->total], nil]];
    }
    return 0;
}

@implementation OMCopyEngine

- (id)initWithSource:(NSString *)src
             destDir:(NSString *)dir
              verify:(BOOL)verify
            conflict:(NSInteger)conflict
              target:(id)target
            progress:(SEL)progressSel
                done:(SEL)doneSel
{
    self = [super init];
    if (self) {
        _src = [src copy];
        _dstDir = [dir copy];
        _verify = verify;
        _conflict = conflict;
        _target = target;
        _progressSel = progressSel;
        _doneSel = doneSel;
        _cancel = 0;
    }
    return self;
}

- (void)start
{
    [NSThread detachNewThreadSelector:@selector(run) toTarget:self withObject:nil];
}

- (void)cancel
{
    _cancel = 1;
    OMLog(@"copy: 收到取消请求");
}

- (void)postProgress:(NSArray *)pair
{
    if (_target && [_target respondsToSelector:_progressSel]) {
        [_target performSelectorOnMainThread:_progressSel withObject:pair waitUntilDone:NO];
    }
}

- (void)finish:(NSDictionary *)res
{
    if (_target && [_target respondsToSelector:_doneSel]) {
        [_target performSelectorOnMainThread:_doneSel withObject:res waitUntilDone:NO];
    }
}

- (void)run
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    [res setObject:(_src ? _src : @"") forKey:@"src"];
    [res setObject:@"FAIL" forKey:@"result"];
    [res setObject:@"" forKey:@"message"];
    time_t t0 = time(NULL);

    NSString *finalPath = nil;
    NSString *partPath = nil;
    unsigned long long total = 0;
    unsigned long long done = 0;
    NSString *shaHex = nil;
    int srcFd = -1;
    int dstFd = -1;
    int errCode = 0;

    do {
        /* 1. 源检查 */
        struct stat sst;
        if (stat([_src fileSystemRepresentation], &sst) != 0) {
            errCode = errno;
            [res setObject:@"SOURCE_STAT" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"源文件不可访问：%@", OMErrnoText(errCode)] forKey:@"message"];
            break;
        }
        if (!S_ISREG(sst.st_mode)) {
            [res setObject:@"NOT_A_FILE" forKey:@"code"];
            [res setObject:@"源不是普通文件（可能是目录或设备）" forKey:@"message"];
            break;
        }
        total = (unsigned long long)sst.st_size;
        if (total == 0) {
            [res setObject:@"EMPTY_FILE" forKey:@"code"];
            [res setObject:@"源文件为空（0 字节），已拒绝导入" forKey:@"message"];
            break;
        }

        /* 2. 目标目录：写入必须落在本 App 容器内，越界一律拒绝（不越权访问系统目录） */
        if (!OMPathInsideContainer(_dstDir)) {
            [res setObject:@"DEST_OUTSIDE_CONTAINER" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:
                            @"目标目录不在本 App 容器内，已拒绝写入：%@\n请在设置里改回容器内目录。", _dstDir]
                   forKey:@"message"];
            break;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        NSError *mkErr = nil;
        if (![fm createDirectoryAtPath:_dstDir withIntermediateDirectories:YES attributes:nil error:&mkErr]) {
            [res setObject:@"DEST_MKDIR" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"目标目录创建失败：%@", [mkErr localizedDescription]] forKey:@"message"];
            break;
        }
        NSString *probeDetail = nil;
        if (!OMWriteProbe(_dstDir, &probeDetail)) {
            [res setObject:@"DEST_NOT_WRITABLE" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"目标目录不可写：%@", probeDetail] forKey:@"message"];
            break;
        }

        /* 3. 空间预检 */
        struct statfs fst;
        if (statfs([_dstDir fileSystemRepresentation], &fst) != 0) {
            errCode = errno;
            [res setObject:@"STATFS" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"无法读取目标所在文件系统：%@", OMErrnoText(errCode)] forKey:@"message"];
            break;
        }
        unsigned long long freeBytes = (unsigned long long)fst.f_bavail * (unsigned long long)fst.f_bsize;
        if (freeBytes < total + 1024ULL * 1024ULL) {
            [res setObject:@"NO_SPACE" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"剩余空间不足：可用 %@，需要 %@ + 1MB 余量",
                           OMFormatBytes(freeBytes), OMFormatBytes(total)] forKey:@"message"];
            break;
        }

        /* 4. 重名策略 */
        BOOL skip = NO;
        finalPath = OMResolveDest(_dstDir, [_src lastPathComponent], _conflict, &skip);
        if (skip) {
            [res setObject:@"SKIPPED" forKey:@"result"];
            [res setObject:@"SKIPPED" forKey:@"code"];
            [res setObject:@"按“跳过重名”策略未复制（目标已存在）" forKey:@"message"];
            [res setObject:@"" forKey:@"dst"];
            break;
        }
        if (finalPath == nil) {
            [res setObject:@"NAME_CONFLICT" forKey:@"code"];
            [res setObject:@"重名自动改名超过 999 次，放弃" forKey:@"message"];
            break;
        }

        /* 5. 复制 + 增量哈希
         * 临时文件用 O_CREAT|O_EXCL 独占创建：绝不覆盖任何已存在的文件；
         * 名字被占用就换名重试（上限 32 个名字），不删除、不清空别人的文件。
         * 真正的写盘循环在 OMCopyCore.c，write 返回 0/-1、fsync 失败、close 失败都必须判死。 */
        srcFd = open([_src fileSystemRepresentation], O_RDONLY);
        if (srcFd < 0) {
            errCode = errno;
            [res setObject:@"SOURCE_OPEN" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"打开源文件失败：%@", OMErrnoText(errCode)] forKey:@"message"];
            break;
        }

        char partBuf[PATH_MAX];
        int openErr = 0;
        dstFd = OMOpenExclusivePart(OMDefaultSys(), [finalPath fileSystemRepresentation],
                                    partBuf, sizeof(partBuf), 32, &openErr);
        if (dstFd < 0) {
            close(srcFd);
            srcFd = -1;
            [res setObject:@"DEST_OPEN" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:
                            @"创建临时文件失败（独占创建，已试 32 个名字）：%@", OMErrnoText(openErr)]
                   forKey:@"message"];
            break;
        }
        partPath = [NSString stringWithUTF8String:partBuf];
        OMLog(@"copy: 临时文件=%@", partPath);

        unsigned char *copyBuf = (unsigned char *)malloc(OM_CHUNK);
        if (copyBuf == NULL) {
            close(dstFd);
            dstFd = -1;
            unlink(partBuf);
            partPath = nil;
            close(srcFd);
            srcFd = -1;
            [res setObject:@"NO_BUFFER" forKey:@"code"];
            [res setObject:@"分配复制缓冲区失败（内存不足）" forKey:@"message"];
            break;
        }

        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        OMChunkCtx cctx;
        cctx.ctx = &ctx;
        cctx.engine = self;
        cctx.total = total;
        cctx.done = 0;
        cctx.lastPost = 0;

        const char *failStage = "none";
        int copyErr = 0;
        OMCopyStatus st = OMCopyFd(OMDefaultSys(), srcFd, dstFd, copyBuf, OM_CHUNK,
                                   &done, OMEngineChunkCB, &cctx, &_cancel,
                                   &failStage, &copyErr);
        /* dstFd 已由 OMCopyFd 关闭；fsync 也在里面，失败会返回 FSYNC_ERR */
        dstFd = -1;
        free(copyBuf);
        copyBuf = NULL;
        close(srcFd);
        srcFd = -1;

        if (st != OMCOPY_OK) {
            unlink([partPath fileSystemRepresentation]);
            partPath = nil;
            if (st == OMCOPY_CANCELLED) {
                [res setObject:@"CANCELLED" forKey:@"result"];
                [res setObject:@"CANCELLED" forKey:@"code"];
                [res setObject:[NSString stringWithFormat:@"已取消，临时文件已删除（已写入 %@）", OMFormatBytes(done)] forKey:@"message"];
                break;
            }
            NSString *code = @"COPY_FAIL";
            NSString *what = @"复制失败";
            switch (st) {
                case OMCOPY_READ_ERR:   code = @"READ_FAIL";  what = @"读取源文件失败"; break;
                case OMCOPY_WRITE_ERR:  code = @"WRITE_FAIL"; what = @"写入目标失败"; break;
                case OMCOPY_WRITE_ZERO: code = @"WRITE_ZERO"; what = @"写入未推进（write 返回 0）"; break;
                case OMCOPY_FSYNC_ERR:  code = @"FSYNC_FAIL"; what = @"fsync 落盘失败"; break;
                case OMCOPY_CLOSE_ERR:  code = @"CLOSE_FAIL"; what = @"关闭目标文件失败"; break;
                default: break;
            }
            [res setObject:code forKey:@"code"];
            [res setObject:[NSString stringWithFormat:
                            @"%@（阶段 %s，errno=%d %@）；已写入 %@，临时文件已删除，原目标文件未改动",
                            what, failStage, copyErr, OMErrnoText(copyErr), OMFormatBytes(done)]
                   forKey:@"message"];
            OMLog(@"copy: 失败 code=%@ stage=%s errno=%d(%@) done=%llu",
                  code, failStage, copyErr, OMErrnoText(copyErr), done);
            break;
        }

        if (done != total) {
            unlink([partPath fileSystemRepresentation]);
            [res setObject:@"SHORT_COPY" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"写入字节数不符：期望 %llu，实际 %llu", total, done] forKey:@"message"];
            break;
        }

        unsigned char md[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(md, &ctx);
        shaHex = OMHexString(md, CC_SHA256_DIGEST_LENGTH);

        /* 6. 回读校验 */
        if (_verify) {
            int verr = 0;
            unsigned long long vbytes = 0;
            NSString *vhash = OMFileSHA256(partPath, &vbytes, &verr);
            if (vhash == nil) {
                unlink([partPath fileSystemRepresentation]);
                [res setObject:@"VERIFY_READ" forKey:@"code"];
                [res setObject:[NSString stringWithFormat:@"校验时回读失败：%@", OMErrnoText(verr)] forKey:@"message"];
                break;
            }
            if (vbytes != total || ![vhash isEqualToString:shaHex]) {
                unlink([partPath fileSystemRepresentation]);
                [res setObject:@"SHA256_MISMATCH" forKey:@"code"];
                [res setObject:[NSString stringWithFormat:@"SHA-256 不一致，已删除临时文件（源 %@… / 目标 %@…）",
                                [shaHex substringToIndex:16], [vhash substringToIndex:16]] forKey:@"message"];
                break;
            }
        }

        /* 7. 落位 */
        if (rename([partPath fileSystemRepresentation], [finalPath fileSystemRepresentation]) != 0) {
            errCode = errno;
            unlink([partPath fileSystemRepresentation]);
            [res setObject:@"RENAME_FAIL" forKey:@"code"];
            [res setObject:[NSString stringWithFormat:@"落位失败：%@", OMErrnoText(errCode)] forKey:@"message"];
            break;
        }
        partPath = nil;

        [res setObject:@"OK" forKey:@"result"];
        [res setObject:@"OK" forKey:@"code"];
        [res setObject:[NSString stringWithFormat:@"复制完成%@", _verify ? @"，SHA-256 校验一致" : @"（未开启校验）"] forKey:@"message"];
    } while (0);

    if (srcFd >= 0) {
        close(srcFd);
    }
    if (dstFd >= 0) {
        close(dstFd);
    }
    if (partPath && ![[res objectForKey:@"result"] isEqualToString:@"OK"]) {
        unlink([partPath fileSystemRepresentation]);
    }

    [res setObject:(finalPath ? finalPath : @"") forKey:@"dst"];
    [res setObject:[NSNumber numberWithUnsignedLongLong:done] forKey:@"bytes"];
    [res setObject:OMFormatBytes(done) forKey:@"bytesText"];
    [res setObject:(shaHex ? shaHex : @"") forKey:@"sha256"];
    [res setObject:[NSString stringWithFormat:@"%lds", (long)(time(NULL) - t0)] forKey:@"elapsed"];

    OMLog(@"copy: result=%@ code=%@ bytes=%llu msg=%@",
          [res objectForKey:@"result"], [res objectForKey:@"code"], done, [res objectForKey:@"message"]);

    [self finish:res];
    [pool release];
}

- (void)dealloc
{
    [_src release];
    [_dstDir release];
    [super dealloc];
}

@end

/* ===================== 导入界面 ===================== */

@implementation OMImportViewController

- (id)initWithSourcePath:(NSString *)src
{
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _source = [src copy];
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"音乐导入";
    self.view.backgroundColor = [UIColor groupTableViewBackgroundColor];

    CGFloat w = self.view.bounds.size.width;
    CGFloat y = 12.0;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 18)];
    hint.text = @"源文件";
    hint.font = [UIFont boldSystemFontOfSize:13.0];
    hint.backgroundColor = [UIColor clearColor];
    [self.view addSubview:hint];
    [hint release];
    y += 20;

    _srcLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 46)];
    _srcLabel.font = [UIFont systemFontOfSize:12.0];
    _srcLabel.numberOfLines = 3;
    _srcLabel.text = _source ? _source : @"（尚未选择，点下方“选择源文件”）";
    _srcLabel.backgroundColor = [UIColor whiteColor];
    [self.view addSubview:_srcLabel];
    y += 52;

    UILabel *hint2 = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 18)];
    hint2.text = @"目标目录";
    hint2.font = [UIFont boldSystemFontOfSize:13.0];
    hint2.backgroundColor = [UIColor clearColor];
    [self.view addSubview:hint2];
    [hint2 release];
    y += 20;

    _dstLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 34)];
    _dstLabel.font = [UIFont systemFontOfSize:12.0];
    _dstLabel.numberOfLines = 2;
    _dstLabel.text = [[OMSettings shared] destDir];
    _dstLabel.backgroundColor = [UIColor whiteColor];
    [self.view addSubview:_dstLabel];
    y += 44;

    _bar = [[UIProgressView alloc] initWithFrame:CGRectMake(12, y, w - 24, 12)];
    _bar.progress = 0.0;
    [self.view addSubview:_bar];
    y += 18;

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 84)];
    _statusLabel.font = [UIFont systemFontOfSize:12.0];
    _statusLabel.numberOfLines = 6;
    _statusLabel.text = @"就绪。导入只做文件复制与校验，不会登记到系统音乐库。";
    _statusLabel.backgroundColor = [UIColor clearColor];
    [self.view addSubview:_statusLabel];
    y += 90;

    _pickButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    _pickButton.frame = CGRectMake(12, y, (w - 36) / 2, 36);
    [_pickButton setTitle:@"选择源文件" forState:UIControlStateNormal];
    [_pickButton addTarget:self action:@selector(pickSource) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_pickButton];

    _actionButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    _actionButton.frame = CGRectMake(12 + (w - 36) / 2 + 12, y, (w - 36) / 2, 36);
    [_actionButton setTitle:@"开始导入" forState:UIControlStateNormal];
    [_actionButton addTarget:self action:@selector(startOrCancel) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_actionButton];

    OMLog(@"ui: 导入页加载, 源=%@ 目标=%@", _source ? _source : @"(无)", [[OMSettings shared] destDir]);
}

- (void)pickSource
{
    if (_running) {
        return;
    }
    OMBrowserViewController *b = [[OMBrowserViewController alloc] initWithPath:@"/var/mobile/Media"
                                                                directoryMode:NO
                                                                     delegate:self];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:b];
    [b release];
    nav.navigationBar.barStyle = UIBarStyleBlack;
    [self presentViewController:nav animated:YES completion:nil];
    [nav release];
}

- (void)browser:(OMBrowserViewController *)b didPickPath:(NSString *)path isDirectory:(BOOL)isDir
{
    if (isDir) {
        return;
    }
    [_source release];
    _source = [path copy];
    _srcLabel.text = path;
    _statusLabel.text = [NSString stringWithFormat:@"已选择：\n%@", path];
    [self dismissViewControllerAnimated:YES completion:nil];
    OMLog(@"ui: 导入页选定源文件 %@", path);
}

- (void)startOrCancel
{
    if (_running) {
        [_engine cancel];
        _statusLabel.text = @"正在取消……（会在当前数据块后停止并删除临时文件）";
        return;
    }
    if (_source == nil || [_source length] == 0) {
        UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"还没选文件"
                                                    message:@"请先点“选择源文件”。"
                                                   delegate:nil cancelButtonTitle:@"知道了" otherButtonTitles:nil];
        [a show];
        [a release];
        return;
    }

    OMSettings *s = [OMSettings shared];
    /* 覆盖是唯一会毁掉已有文件的策略，必须先让用户确认 */
    if (s.nameConflict == 2) {
        NSString *cand = [s.destDir stringByAppendingPathComponent:[_source lastPathComponent]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:cand]) {
            UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"确认覆盖"
                                                        message:[NSString stringWithFormat:
                                                                 @"目标已存在同名文件：\n%@\n继续将覆盖它（原文件不可恢复）。", cand]
                                                       delegate:self
                                              cancelButtonTitle:@"取消"
                                              otherButtonTitles:@"覆盖", nil];
            a.tag = 1001;
            [a show];
            [a release];
            OMLog(@"ui: 覆盖确认弹窗 %@", cand);
            return;
        }
    }
    [self beginCopy];
}

- (void)beginCopy
{
    OMSettings *s = [OMSettings shared];
    _dstLabel.text = s.destDir;
    _running = YES;
    _bar.progress = 0.0;
    _statusLabel.text = @"开始复制……";
    [_pickButton setEnabled:NO];
    [_actionButton setTitle:@"取消" forState:UIControlStateNormal];

    [_engine release];
    _engine = [[OMCopyEngine alloc] initWithSource:_source
                                           destDir:s.destDir
                                            verify:s.verifyAfterCopy
                                          conflict:s.nameConflict
                                            target:self
                                          progress:@selector(engineProgress:)
                                              done:@selector(engineDone:)];
    OMLog(@"ui: 开始导入 %@ -> %@ (校验=%@ 重名=%@)",
          _source, s.destDir, s.verifyAfterCopy ? @"YES" : @"NO", [OMSettings conflictTitle:s.nameConflict]);
    [_engine start];
}

- (void)alertView:(UIAlertView *)alert clickedButtonAtIndex:(NSInteger)buttonIndex
{
    if (alert.tag == 1001 && buttonIndex == 1) {
        OMLog(@"ui: 用户确认覆盖，开始复制");
        [self beginCopy];
    } else if (alert.tag == 1001) {
        OMLog(@"ui: 用户取消覆盖");
        _statusLabel.text = @"已取消（未改动目标文件）。";
    }
}

- (void)engineProgress:(NSArray *)pair
{
    unsigned long long done = [[pair objectAtIndex:0] unsignedLongLongValue];
    unsigned long long total = [[pair objectAtIndex:1] unsignedLongLongValue];
    if (total > 0) {
        _bar.progress = (float)((double)done / (double)total);
    }
    _statusLabel.text = [NSString stringWithFormat:@"复制中 %@ / %@（%.0f%%）",
                         OMFormatBytes(done), OMFormatBytes(total),
                         total ? (double)done * 100.0 / (double)total : 0.0];
}

- (void)engineDone:(NSDictionary *)res
{
    _running = NO;
    [_pickButton setEnabled:YES];
    [_actionButton setTitle:@"开始导入" forState:UIControlStateNormal];

    NSString *result = [res objectForKey:@"result"];
    NSString *msg = [res objectForKey:@"message"];
    if ([result isEqualToString:@"OK"]) {
        _bar.progress = 1.0;
        _statusLabel.text = [NSString stringWithFormat:@"%@\n目标：%@\n注意：文件已就位，但尚未登记到系统音乐库。",
                             msg, [res objectForKey:@"dst"]];
    } else if ([result isEqualToString:@"SKIPPED"]) {
        _bar.progress = 0.0;
        _statusLabel.text = msg;
    } else if ([result isEqualToString:@"CANCELLED"]) {
        _statusLabel.text = msg;
    } else {
        _bar.progress = 0.0;
        _statusLabel.text = [NSString stringWithFormat:@"失败：%@", msg];
    }

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    [df setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    NSString *when = [df stringFromDate:[NSDate date]];
    [df release];

    NSMutableDictionary *rec = [NSMutableDictionary dictionaryWithDictionary:res];
    [rec setObject:when forKey:@"time"];
    [OMRecord addRecord:rec];
    OMLog(@"ui: 导入结束 %@ / %@ / %@", result, [res objectForKey:@"code"], msg);
}

- (void)dealloc
{
    [_engine cancel];
    [_engine release];
    [_source release];
    [_srcLabel release];
    [_dstLabel release];
    [_statusLabel release];
    [_bar release];
    [super dealloc];
}

@end
