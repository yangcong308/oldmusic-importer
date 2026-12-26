//
//  oldmusicimport — 把 MP3 登记进 iOS 原生「音乐」App
//  目标设备：iPhone 4S / iOS 6.1.3 (10B329) / armv7 / 已越狱
//
//  原理：调用私有框架 MediaLibrary.framework 的 MLMediaLibrary，
//        由系统自己把文件写进媒体库（不手改 MediaLibrary.sqlitedb）。
//        私有框架用 dlopen + objc runtime 调用，避免链接期依赖私有库。
//
//  用法：
//    oldmusicimport --probe            # 探测私有 API 是否可用（不改任何东西）
//    oldmusicimport <file.mp3> [...]   # 复制进媒体库目录并登记
//    oldmusicimport --status           # 只读打印媒体库条目数
//
//  安全：不删除、不覆盖已有文件；导入前后各打一次条目数作为证据。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const char *kDBPath    = "/var/mobile/Media/iTunes_Control/iTunes/MediaLibrary.sqlitedb";
static const char *kMusicRoot = "/var/mobile/Media/iTunes_Control/Music";
static const char *kMLPath    = "/System/Library/PrivateFrameworks/MediaLibrary.framework/MediaLibrary";

static void P(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    printf("%s\n", [s UTF8String]);
    fflush(stdout);
}

// ---------- 只读查询媒体库条目数 ----------

static long long dbCount(void) {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(kDBPath, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return -1;
    }
    sqlite3_busy_timeout(db, 3000);
    long long n = -1;
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM item", -1, &st, NULL) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) n = sqlite3_column_int64(st, 0);
    }
    if (st) sqlite3_finalize(st);
    sqlite3_close(db);
    return n;
}

// ---------- 私有框架加载与探测 ----------

static void *loadMediaLibrary(void) {
    void *h = dlopen(kMLPath, RTLD_NOW | RTLD_GLOBAL);
    if (!h) P(@"[ERR] dlopen 失败：%s", dlerror());
    return h;
}

static const char *kAddSels[] = {
    "addFilePaths:options:",
    "addFilePaths:",
    "addFilePath:options:",
    "addFilePath:",
    NULL
};

static const char *kOtherSels[] = {
    "saveLibrary", "save", "library", "setLibraryDelegate:",
    "setConnectionTimeout:", "beginTransaction", "endTransaction", NULL
};

static void probe(void) {
    void *h = loadMediaLibrary();
    P(@"[INFO] dlopen = %s", h ? "OK" : "FAIL");
    Class cls = objc_getClass("MLMediaLibrary");
    P(@"[INFO] MLMediaLibrary = %s", cls ? "found" : "NOT FOUND");
    if (!cls) return;

    id lib = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
    lib = ((id (*)(id, SEL, id))objc_msgSend)(lib, sel_registerName("initWithOptions:"), nil);
    P(@"[INFO] initWithOptions: -> %s", lib ? "OK" : "nil");

    P(@"[INFO] --- 导入相关 selector ---");
    for (int i = 0; kAddSels[i]; i++) {
        SEL s = sel_registerName(kAddSels[i]);
        BOOL ok = lib ? [lib respondsToSelector:s] : NO;
        P(@"[INFO] %-28s %s", kAddSels[i], ok ? "YES" : "no");
    }
    P(@"[INFO] --- 其他 selector ---");
    for (int i = 0; kOtherSels[i]; i++) {
        SEL s = sel_registerName(kOtherSels[i]);
        BOOL ok = lib ? [lib respondsToSelector:s] : NO;
        P(@"[INFO] %-28s %s", kOtherSels[i], ok ? "YES" : "no");
    }

    unsigned int count = 0;
    Method *ms = class_copyMethodList(cls, &count);
    P(@"[INFO] 实例方法共 %u 个，前 60 个：", count);
    for (unsigned int i = 0; i < count && i < 60; i++) {
        P(@"[INFO]   %s", sel_getName(method_getName(ms[i])));
    }
    free(ms);
}

// ---------- 复制文件进媒体库目录 ----------

static NSString *uniqueDestPath(NSString *ext) {
    NSFileManager *fm = [NSFileManager defaultManager];
    static const char cs[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (int d = 0; d < 50; d++) {
        NSString *dir = [NSString stringWithFormat:@"%s/F%02d", kMusicRoot, d];
        BOOL isDir = NO;
        if (!([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir)) {
            NSError *e = nil;
            if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&e]) {
                P(@"[WARN] 无法创建目录 %@：%@", dir, e);
                continue;
            }
        }
        for (int t = 0; t < 2000; t++) {
            char name[5];
            for (int k = 0; k < 4; k++) name[k] = cs[arc4random_uniform(26)];
            name[4] = 0;
            NSString *p = [NSString stringWithFormat:@"%@/%s.%@", dir, name, ext];
            if (![fm fileExistsAtPath:p]) return p;
        }
    }
    return nil;
}

// ---------- 调用私有导入 API ----------

static NSString *callImport(NSArray *paths) {
    Class cls = objc_getClass("MLMediaLibrary");
    if (!cls) return nil;
    id lib = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
    lib = ((id (*)(id, SEL, id))objc_msgSend)(lib, sel_registerName("initWithOptions:"), nil);
    if (!lib) return nil;

    SEL s1 = sel_registerName("addFilePaths:options:");
    if ([lib respondsToSelector:s1]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(lib, s1, paths, nil);
        return @"addFilePaths:options:";
    }
    SEL s2 = sel_registerName("addFilePaths:");
    if ([lib respondsToSelector:s2]) {
        ((void (*)(id, SEL, id))objc_msgSend)(lib, s2, paths);
        return @"addFilePaths:";
    }
    SEL s3 = sel_registerName("addFilePath:options:");
    if ([lib respondsToSelector:s3]) {
        for (NSString *one in paths) ((void (*)(id, SEL, id, id))objc_msgSend)(lib, s3, one, nil);
        return @"addFilePath:options:";
    }
    SEL s4 = sel_registerName("addFilePath:");
    if ([lib respondsToSelector:s4]) {
        for (NSString *one in paths) ((void (*)(id, SEL, id))objc_msgSend)(lib, s4, one);
        return @"addFilePath:";
    }
    return nil;
}

// ---------- 主流程 ----------

static int doImport(NSArray *inputs) {
    NSFileManager *fm = [NSFileManager defaultManager];

    if (geteuid() != 0) {
        P(@"[ERR] 需要 root 运行");
        return 2;
    }
    for (NSString *p in inputs) {
        if (![fm fileExistsAtPath:p]) {
            P(@"[ERR] 文件不存在：%@", p);
            return 3;
        }
    }
    if (![fm fileExistsAtPath:[NSString stringWithUTF8String:kDBPath]]) {
        P(@"[ERR] 找不到媒体库：%s", kDBPath);
        return 4;
    }

    long long before = dbCount();
    P(@"[INFO] 导入前媒体库条目数 = %lld", before);

    NSMutableArray *destPaths = [NSMutableArray array];
    for (NSString *src in inputs) {
        NSString *ext = [[src pathExtension] lowercaseString];
        if ([ext length] == 0) ext = @"mp3";
        NSString *dest = uniqueDestPath(ext);
        if (!dest) { P(@"[ERR] 无法分配目标路径：%@", src); return 5; }
        NSError *e = nil;
        if (![fm copyItemAtPath:src toPath:dest error:&e]) {
            P(@"[ERR] 复制失败 %@ -> %@：%@", src, dest, e);
            return 6;
        }
        P(@"[OK] 已复制 %@ -> %@", [src lastPathComponent], dest);
        [destPaths addObject:dest];
    }

    if (!loadMediaLibrary()) return 7;
    NSString *used = callImport(destPaths);
    if (!used) {
        P(@"[ERR] 私有导入 API 不可用，请先跑 oldmusicimport --probe 并把输出发回");
        return 8;
    }
    P(@"[INFO] 已调用 -%s，等待系统写入媒体库…", [used UTF8String]);

    long long after = before;
    for (int i = 0; i < 30; i++) {
        sleep(1);
        after = dbCount();
        if (after > before) break;
    }
    P(@"[INFO] 导入后媒体库条目数 = %lld（变化 %+lld）", after, after - before);

    if (after > before) {
        P(@"[RESULT] SUCCESS 已登记 %lu 个文件，新增 %lld 条", (unsigned long)[destPaths count], after - before);
        return 0;
    }
    P(@"[RESULT] PENDING 文件已复制但媒体库条目数未变，请把上面日志发回");
    return 9;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        NSMutableArray *inputs = [NSMutableArray array];
        BOOL wantProbe = NO, wantStatus = NO;

        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--probe"))       wantProbe = YES;
            else if (!strcmp(argv[i], "--status")) wantStatus = YES;
            else if (!strcmp(argv[i], "--help")) {
                P(@"用法：oldmusicimport [--probe|--status|<mp3 路径> ...]");
                return 0;
            }
            else [inputs addObject:[NSString stringWithUTF8String:argv[i]]];
        }

        if (wantProbe)  { probe(); return 0; }
        if (wantStatus) {
            P(@"[INFO] 媒体库条目数 = %lld", dbCount());
            return 0;
        }
        if ([inputs count] == 0) {
            P(@"用法：oldmusicimport [--probe|--status|<mp3 路径> ...]");
            return 1;
        }
        return doImport(inputs);
    }
}
