#import "OMCore.h"

#import <stdarg.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <sys/mount.h>
#import <sys/utsname.h>
#import <time.h>
#import <stdlib.h>
#import <limits.h>

static FILE *gLogFile = NULL;
static NSString *gLogPath = nil;
static NSString *gLogDirUsed = nil;
static NSLock *gLogLock = nil;
static NSDateFormatter *gLogDateFmt = nil;

/* ===================== 路径 ===================== */

NSString *OMAppHome(void)
{
    return NSHomeDirectory();
}

/* 把路径解析到"最深的已存在祖先"的真实路径，再接回剩余部分。
 * 这样即使目标目录还不存在，也能判断它最终落在哪棵树下（防 ../ 与符号链接绕过）。 */
static NSString *OMResolveRealAncestor(NSString *path)
{
    NSString *p = [path stringByStandardizingPath];
    NSString *rest = @"";
    int guard = 0;
    while ([p length] > 1 && guard++ < 64) {
        char buf[PATH_MAX];
        if (realpath([p fileSystemRepresentation], buf) != NULL) {
            NSString *real = [NSString stringWithUTF8String:buf];
            return [rest length] > 0 ? [real stringByAppendingPathComponent:rest] : real;
        }
        rest = [rest length] > 0
            ? [[p lastPathComponent] stringByAppendingPathComponent:rest]
            : [p lastPathComponent];
        p = [p stringByDeletingLastPathComponent];
    }
    return [path stringByStandardizingPath];
}

BOOL OMPathInsideContainer(NSString *path)
{
    if ([path length] == 0) {
        return NO;
    }
    NSString *root = OMResolveRealAncestor(OMAppHome());
    NSString *real = OMResolveRealAncestor(path);
    if ([real isEqualToString:root]) {
        return YES;
    }
    return [real hasPrefix:[root stringByAppendingString:@"/"]];
}

NSString *OMDataDir(void)
{
    return [OMAppHome() stringByAppendingPathComponent:@"Library/OldMusicImporter4"];
}

NSString *OMRecordsPath(void)
{
    return [OMDataDir() stringByAppendingPathComponent:@"records.plist"];
}

NSString *OMLogDir(void)
{
    return [OMDataDir() stringByAppendingPathComponent:@"Logs"];
}

/* ===================== 日志 ===================== */

static NSString *OMTimestamp(void)
{
    if (gLogDateFmt == nil) {
        gLogDateFmt = [[NSDateFormatter alloc] init];
        [gLogDateFmt setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    }
    return [gLogDateFmt stringFromDate:[NSDate date]];
}

void OMLogStart(int argc, char **argv)
{
    if (gLogLock == nil) {
        gLogLock = [[NSLock alloc] init];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = OMLogDir();
    NSError *err = nil;
    BOOL ok = [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err];
    NSString *note = nil;

    if (!ok) {
        NSString *fallback = [NSTemporaryDirectory() stringByAppendingPathComponent:@"OldMusicImporter4/Logs"];
        NSError *err2 = nil;
        BOOL ok2 = [fm createDirectoryAtPath:fallback withIntermediateDirectories:YES attributes:nil error:&err2];
        note = [NSString stringWithFormat:@"LOG_DIR_FALLBACK 原目录=%@ 错误=%@ 降级到=%@ 结果=%@",
                dir, [err localizedDescription], fallback,
                ok2 ? @"成功" : [err2 localizedDescription]];
        dir = fallback;
    }
    gLogDirUsed = [dir retain];

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    [df setDateFormat:@"yyyyMMdd-HHmmss"];
    NSString *stamp = [df stringFromDate:[NSDate date]];
    [df release];

    NSString *name = [NSString stringWithFormat:@"startup-%@-%d.log", stamp, (int)getpid()];
    gLogPath = [[dir stringByAppendingPathComponent:name] retain];
    gLogFile = fopen([gLogPath fileSystemRepresentation], "a");
    if (gLogFile == NULL) {
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        gLogFile = fopen([tmp fileSystemRepresentation], "a");
        if (gLogFile != NULL) {
            [gLogPath release];
            gLogPath = [tmp retain];
            note = [NSString stringWithFormat:@"LOG_FILE_FALLBACK 写入 %@", tmp];
        }
    }

    OMLog(@"=== OldMusic Importer 4 启动 ===");
    if (note) {
        OMLog(@"%@", note);
    }
    OMLog(@"log_path=%@", gLogPath ? gLogPath : @"(无法创建日志文件)");
    OMLog(@"pid=%d argc=%d", (int)getpid(), argc);

    NSBundle *b = [NSBundle mainBundle];
    OMLog(@"bundle_id=%@", [b bundleIdentifier]);
    OMLog(@"app_path=%@", [b bundlePath]);
    OMLog(@"os=%@", [[NSProcessInfo processInfo] operatingSystemVersionString]);

    struct utsname u;
    memset(&u, 0, sizeof(u));
    if (uname(&u) == 0) {
        OMLog(@"machine=%s nodename=%s release=%s", u.machine, u.nodename, u.release);
    } else {
        OMLog(@"machine=unknown (uname errno=%d %@)", errno, OMErrnoText(errno));
    }
    OMLog(@"home=%@", OMAppHome());
}

void OMLog(NSString *fmt, ...)
{
    if (fmt == nil) {
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    if (gLogLock) {
        [gLogLock lock];
    }
    if (gLogFile) {
        fprintf(gLogFile, "%s %s\n", [OMTimestamp() UTF8String], [msg UTF8String]);
        fflush(gLogFile);
    }
    if (gLogLock) {
        [gLogLock unlock];
    }
    [msg release];
}

NSString *OMLogCurrentPath(void)
{
    return gLogPath;
}

NSArray *OMLogFiles(void)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = gLogDirUsed ? gLogDirUsed : OMLogDir();
    NSArray *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray *out = [NSMutableArray array];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    [df setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    for (NSString *n in names) {
        if (![n hasSuffix:@".log"]) {
            continue;
        }
        NSString *p = [dir stringByAppendingPathComponent:n];
        NSDictionary *attr = [fm attributesOfItemAtPath:p error:NULL];
        if (attr == nil) {
            continue;
        }
        NSNumber *size = [attr objectForKey:NSFileSize];
        NSDate *mt = [attr objectForKey:NSFileModificationDate];
        [out addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                        n, @"name", p, @"path",
                        [NSNumber numberWithLongLong:[size longLongValue]], @"bytes",
                        mt ? [df stringFromDate:mt] : @"-", @"mtime", nil]];
    }
    [df release];
    return out;
}

NSString *OMLogTail(NSString *path, NSUInteger maxBytes)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (d == nil) {
        return nil;
    }
    if ([d length] <= maxBytes) {
        return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    }
    NSData *sub = [d subdataWithRange:NSMakeRange([d length] - maxBytes, maxBytes)];
    NSString *head = [NSString stringWithFormat:@"...(仅显示最后 %lu 字节，文件共 %lu 字节)\n",
                      (unsigned long)maxBytes, (unsigned long)[d length]];
    NSString *body = [[[NSString alloc] initWithData:sub encoding:NSUTF8StringEncoding] autorelease];
    if (body == nil) {
        body = @"(尾部不是合法 UTF-8，无法显示)";
    }
    return [head stringByAppendingString:body];
}

/* ===================== 设置 ===================== */

@implementation OMSettings

+ (OMSettings *)shared
{
    static OMSettings *s = nil;
    if (s == nil) {
        s = [[OMSettings alloc] init];
    }
    return s;
}

- (id)init
{
    self = [super init];
    if (self) {
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSString *d = [u stringForKey:@"destDir"];
        _destDir = [(d ? d : [OMDataDir() stringByAppendingPathComponent:@"Imports"]) retain];
        _verifyAfterCopy = [u objectForKey:@"verifyAfterCopy"] ? [u boolForKey:@"verifyAfterCopy"] : YES;
        _nameConflict = [u objectForKey:@"nameConflict"] ? [u integerForKey:@"nameConflict"] : 0;
    }
    return self;
}

- (void)setDestDir:(NSString *)v
{
    if (v == nil) {
        return;
    }
    [v retain];
    [_destDir release];
    _destDir = v;
    [[NSUserDefaults standardUserDefaults] setObject:v forKey:@"destDir"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    OMLog(@"settings: destDir -> %@", v);
}

- (void)setVerifyAfterCopy:(BOOL)v
{
    _verifyAfterCopy = v;
    [[NSUserDefaults standardUserDefaults] setBool:v forKey:@"verifyAfterCopy"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    OMLog(@"settings: verifyAfterCopy -> %@", v ? @"YES" : @"NO");
}

- (void)setNameConflict:(NSInteger)v
{
    _nameConflict = v;
    [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"nameConflict"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    OMLog(@"settings: nameConflict -> %ld (%@)", (long)v, [OMSettings conflictTitle:v]);
}

+ (NSString *)conflictTitle:(NSInteger)mode
{
    if (mode == 1) {
        return @"跳过重名";
    }
    if (mode == 2) {
        return @"覆盖重名";
    }
    return @"自动改名";
}

- (void)dealloc
{
    [_destDir release];
    [super dealloc];
}

@end

/* ===================== 导入记录 ===================== */

@implementation OMRecord

+ (NSArray *)all
{
    NSArray *a = [NSArray arrayWithContentsOfFile:OMRecordsPath()];
    return a ? a : [NSArray array];
}

+ (void)addRecord:(NSDictionary *)rec
{
    if (rec == nil) {
        return;
    }
    NSMutableArray *a = [NSMutableArray arrayWithArray:[OMRecord all]];
    [a insertObject:rec atIndex:0];
    while ([a count] > 500) {
        [a removeLastObject];
    }
    NSError *err = nil;
    NSString *dir = OMDataDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    BOOL ok = [a writeToFile:OMRecordsPath() atomically:YES];
    if (!ok) {
        /* 兜底：容器路径不可写时退到临时目录，明确记录 */
        NSString *alt = [NSTemporaryDirectory() stringByAppendingPathComponent:@"OldMusicImporter4-records.plist"];
        ok = [a writeToFile:alt atomically:YES];
        err = nil;
        OMLog(@"records: 主路径写入失败，退到 %@ 结果=%@", alt, ok ? @"成功" : @"失败");
    }
}

+ (void)clearAll
{
    [[NSFileManager defaultManager] removeItemAtPath:OMRecordsPath() error:NULL];
}

@end

/* ===================== 工具 ===================== */

NSString *OMFormatBytes(unsigned long long v)
{
    if (v < 1024ULL) {
        return [NSString stringWithFormat:@"%llu B", v];
    }
    if (v < 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.1f KB", (double)v / 1024.0];
    }
    if (v < 1024ULL * 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.1f MB", (double)v / (1024.0 * 1024.0)];
    }
    return [NSString stringWithFormat:@"%.2f GB", (double)v / (1024.0 * 1024.0 * 1024.0)];
}

NSString *OMErrnoText(int e)
{
    return [NSString stringWithFormat:@"errno %d: %s", e, strerror(e)];
}

NSString *OMHexString(const unsigned char *buf, NSUInteger len)
{
    NSMutableString *s = [NSMutableString stringWithCapacity:len * 2];
    NSUInteger i;
    for (i = 0; i < len; i++) {
        [s appendFormat:@"%02x", buf[i]];
    }
    return s;
}

BOOL OMWriteProbe(NSString *dir, NSString **detail)
{
    NSString *name = [NSString stringWithFormat:@".om4-probe-%d-%ld.tmp",
                      (int)getpid(), (long)time(NULL)];
    NSString *path = [dir stringByAppendingPathComponent:name];
    int fd = open([path fileSystemRepresentation], O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) {
        if (detail) {
            *detail = [NSString stringWithFormat:@"创建失败 %@", OMErrnoText(errno)];
        }
        return NO;
    }
    const char *payload = "om4probe";
    ssize_t n = write(fd, payload, strlen(payload));
    int werr = (n == (ssize_t)strlen(payload)) ? 0 : errno;
    fsync(fd);
    close(fd);
    struct stat st;
    BOOL sized = (stat([path fileSystemRepresentation], &st) == 0);
    int unlinkErr = 0;
    if (unlink([path fileSystemRepresentation]) != 0) {
        unlinkErr = errno;
    }
    if (detail) {
        NSMutableString *d = [NSMutableString string];
        if (werr) {
            [d appendFormat:@"写入失败 %@", OMErrnoText(werr)];
        } else {
            [d appendFormat:@"写入 %ld 字节成功", (long)n];
        }
        [d appendFormat:@"；落盘大小=%@", sized ? [NSString stringWithFormat:@"%lld", (long long)st.st_size] : @"stat 失败"];
        [d appendFormat:@"；清理=%@", unlinkErr ? OMErrnoText(unlinkErr) : @"已删除"];
        *detail = d;
    }
    return (werr == 0 && unlinkErr == 0);
}

/* ===================== 权限探针 ===================== */

@interface OMProbe (Private)
+ (NSDictionary *)probeOne:(NSString *)path;
@end

@implementation OMProbe

+ (NSDictionary *)probeOne:(NSString *)path
{
    struct stat st;
    BOOL exists = (stat([path fileSystemRepresentation], &st) == 0);
    BOOL isDir = exists && S_ISDIR(st.st_mode);
    BOOL r = (access([path fileSystemRepresentation], R_OK) == 0);
    BOOL w = (access([path fileSystemRepresentation], W_OK) == 0);

    int openErr = 0;
    int fd = open([path fileSystemRepresentation], O_RDONLY);
    if (fd < 0) {
        openErr = errno;
    } else {
        close(fd);
    }

    NSString *writeDetail = @"未测试（不是目录）";
    BOOL writeOK = NO;
    if (isDir) {
        if (OMPathInsideContainer(path)) {
            /* 容器内：做真实读写测试（唯一临时文件名，测完立刻删除并记录清理结果） */
            NSString *d = nil;
            writeOK = OMWriteProbe(path, &d);
            writeDetail = d ? d : @"-";
        } else {
            /* 容器外：只做只读检查，不尝试写入，避免越界写 */
            writeDetail = @"只读检查（容器外不写入）";
            writeOK = NO;
        }
    }

    OMLog(@"probe: %@ exists=%@ dir=%@ R=%@ W=%@ open=%@ write=%@ [%@]",
          path, exists ? @"Y" : @"N", isDir ? @"Y" : @"N",
          r ? @"Y" : @"N", w ? @"Y" : @"N",
          openErr ? OMErrnoText(openErr) : @"OK",
          writeOK ? @"OK" : @"NO", writeDetail);

    return [NSDictionary dictionaryWithObjectsAndKeys:
            path, @"path",
            exists ? @"存在" : @"不存在", @"exists",
            isDir ? @"目录" : @"文件", @"kind",
            r ? @"可读" : @"不可读", @"r",
            w ? @"可写" : @"不可写", @"w",
            openErr ? OMErrnoText(openErr) : @"打开成功", @"open",
            writeOK ? @"读写测试通过" : writeDetail, @"write", nil];
}

+ (NSArray *)run
{
    NSMutableArray *arr = [NSMutableArray array];
    [arr addObject:[OMProbe probeOne:OMDataDir()]];
    [arr addObject:[OMProbe probeOne:@"/var/mobile/Media"]];
    [arr addObject:[OMProbe probeOne:@"/var/mobile/Media/Music"]];
    [arr addObject:[OMProbe probeOne:@"/var/mobile/Media/iTunes_Control/iTunes/MediaLibrary.sqlitedb"]];
    [arr addObject:[OMProbe probeOne:@"/var/mobile/Library"]];
    [arr addObject:[OMProbe probeOne:@"/Applications"]];
    [arr addObject:[OMProbe probeOne:@"/tmp"]];
    return arr;
}

@end
