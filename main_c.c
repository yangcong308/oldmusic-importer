//
//  oldmusicimport — 把 MP3 登记进 iOS 原生「音乐」App
//  iPhone 4S / iOS 6.1.3 / armv7
//
//  不用 Foundation 头文件、不用 NSFileManager：文件操作走 POSIX，
//  字符串/数组用 objc_msgSend 直接创建；Foundation 与 MediaLibrary 均用 dlopen 显式加载。
//  链接期只需 stubs/ 里 3 个手写符号存根，不依赖苹果 SDK 的 .tbd。
//

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <dlfcn.h>
#include <sqlite3.h>
#include <objc/runtime.h>
#include <objc/message.h>

static const char *kDBPath     = "/var/mobile/Media/iTunes_Control/iTunes/MediaLibrary.sqlitedb";
static const char *kMusicRoot  = "/var/mobile/Media/iTunes_Control/Music";
static const char *kMLPath     = "/System/Library/PrivateFrameworks/MediaLibrary.framework/MediaLibrary";
static const char *kFoundation = "/System/Library/Frameworks/Foundation.framework/Foundation";

static void P(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    vprintf(fmt, ap);
    printf("\n");
    fflush(stdout);
    va_end(ap);
}

static id msg0(id o, const char *s) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static id msg1(id o, const char *s, id a) { return ((id (*)(id, SEL, id))objc_msgSend)(o, sel_registerName(s), a); }
static id msg2(id o, const char *s, id a, id b) { return ((id (*)(id, SEL, id, id))objc_msgSend)(o, sel_registerName(s), a, b); }

static void *loadFW(const char *path) {
    void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (!h) P("[ERR] dlopen 失败 %s: %s", path, dlerror());
    return h;
}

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

static int mkdirs(const char *path) {
    char tmp[1100];
    snprintf(tmp, sizeof(tmp), "%s", path);
    size_t len = strlen(tmp);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            if (mkdir(tmp, 0755) != 0 && access(tmp, F_OK) != 0) return -1;
            tmp[i] = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && access(tmp, F_OK) != 0) return -1;
    return 0;
}

static int fileExists(const char *p) { return access(p, F_OK) == 0; }

static int copyFile(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return -1;
    int out = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0644);   /* O_EXCL: 绝不覆盖 */
    if (out < 0) { close(in); return -2; }
    char buf[65536];
    ssize_t n;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { close(in); close(out); return -3; }
            off += w;
        }
    }
    close(in);
    close(out);
    return n < 0 ? -4 : 0;
}

static int uniqueDestPath(const char *src, char *out, size_t outlen) {
    const char *dot = strrchr(src, '.');
    const char *ext = dot ? dot + 1 : "mp3";
    static const char cs[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (int d = 0; d < 50; d++) {
        char dir[1050];
        snprintf(dir, sizeof(dir), "%s/F%02d", kMusicRoot, d);
        if (mkdirs(dir) != 0) continue;
        for (int t = 0; t < 2000; t++) {
            char name[5];
            for (int k = 0; k < 4; k++) name[k] = cs[arc4random_uniform(26)];
            name[4] = 0;
            snprintf(out, outlen, "%s/%s.%s", dir, name, ext);
            if (!fileExists(out)) return 0;
        }
    }
    return -1;
}

static const char *kAddSels[] = {
    "addFilePaths:options:", "addFilePaths:",
    "addFilePath:options:", "addFilePath:", NULL
};

static id makeLibrary(void) {
    id cls = (id)objc_getClass("MLMediaLibrary");
    if (!cls) return NULL;
    id lib = msg0(msg0(cls, "alloc"), "initWithOptions:");
    if (!lib) lib = msg0(msg0(cls, "alloc"), "init");
    return lib;
}

static id makeString(const char *s) {
    id NSString = (id)objc_getClass("NSString");
    if (!NSString) { P("[ERR] NSString 类不可用（Foundation 没加载？）"); return NULL; }
    return msg1(NSString, "stringWithUTF8String:", (id)s);
}

static const char *callImport(id lib, id paths) {
    if (!lib) return NULL;
    for (int i = 0; kAddSels[i]; i++) {
        SEL s = sel_registerName(kAddSels[i]);
        if (!((BOOL (*)(id, SEL, SEL))objc_msgSend)(lib, sel_registerName("respondsToSelector:"), s)) continue;
        if (!strcmp(kAddSels[i], "addFilePaths:options:")) {
            msg2(lib, "addFilePaths:options:", paths, nil);
            return kAddSels[i];
        } else if (!strcmp(kAddSels[i], "addFilePaths:")) {
            msg1(lib, "addFilePaths:", paths);
            return kAddSels[i];
        } else if (!strcmp(kAddSels[i], "addFilePath:options:")) {
            unsigned long n = (unsigned long)msg0(paths, "count");
            for (unsigned long j = 0; j < n; j++) {
                id one = ((id (*)(id, SEL, unsigned long))objc_msgSend)(paths, sel_registerName("objectAtIndex:"), j);
                msg2(lib, "addFilePath:options:", one, nil);
            }
            return kAddSels[i];
        } else {
            unsigned long n = (unsigned long)msg0(paths, "count");
            for (unsigned long j = 0; j < n; j++) {
                id one = ((id (*)(id, SEL, unsigned long))objc_msgSend)(paths, sel_registerName("objectAtIndex:"), j);
                msg1(lib, "addFilePath:", one);
            }
            return kAddSels[i];
        }
    }
    return NULL;
}

static void probe(void) {
    loadFW(kFoundation);
    void *h = loadFW(kMLPath);
    P("[INFO] MediaLibrary dlopen = %s", h ? "OK" : "FAIL");
    id cls = (id)objc_getClass("MLMediaLibrary");
    P("[INFO] MLMediaLibrary = %s", cls ? "found" : "NOT FOUND");
    P("[INFO] NSString 可用 = %s", objc_getClass("NSString") ? "YES" : "no");
    if (!cls) return;
    id lib = makeLibrary();
    P("[INFO] init -> %s", lib ? "OK" : "nil");

    for (int i = 0; kAddSels[i]; i++) {
        SEL s = sel_registerName(kAddSels[i]);
        BOOL ok = lib ? ((BOOL (*)(id, SEL, SEL))objc_msgSend)(lib, sel_registerName("respondsToSelector:"), s) : NO;
        P("[INFO] %-26s %s", kAddSels[i], ok ? "YES" : "no");
    }
    const char *others[] = {"saveLibrary", "save", "setLibraryDelegate:", "beginTransaction", "endTransaction", NULL};
    for (int i = 0; others[i]; i++) {
        SEL s = sel_registerName(others[i]);
        BOOL ok = lib ? ((BOOL (*)(id, SEL, SEL))objc_msgSend)(lib, sel_registerName("respondsToSelector:"), s) : NO;
        P("[INFO] %-26s %s", others[i], ok ? "YES" : "no");
    }
    unsigned int count = 0;
    Method *ms = class_copyMethodList((Class)cls, &count);
    P("[INFO] 实例方法 %u 个，前 60：", count);
    for (unsigned int i = 0; i < count && i < 60; i++) P("[INFO]   %s", sel_getName(method_getName(ms[i])));
    free(ms);
}

static int doImport(int argc, char **argv) {
    if (geteuid() != 0) { P("[ERR] 需要 root 运行"); return 2; }
    for (int i = 0; i < argc; i++) {
        if (!fileExists(argv[i])) { P("[ERR] 文件不存在: %s", argv[i]); return 3; }
    }
    if (!fileExists(kDBPath)) { P("[ERR] 找不到媒体库: %s", kDBPath); return 4; }

    loadFW(kFoundation);

    id pool = NULL;
    id poolCls = (id)objc_getClass("NSAutoreleasePool");
    if (poolCls) pool = msg0(msg0(poolCls, "alloc"), "init");
    id arrCls = (id)objc_getClass("NSMutableArray");
    if (!arrCls) { P("[ERR] NSMutableArray 不可用"); return 10; }
    id arr = msg0(msg0(arrCls, "alloc"), "init");

    long long before = dbCount();
    P("[INFO] 导入前媒体库条目数 = %lld", before);

    int okCount = 0;
    for (int i = 0; i < argc; i++) {
        char dest[1400];
        if (uniqueDestPath(argv[i], dest, sizeof(dest)) != 0) {
            P("[ERR] 无法分配目标路径: %s", argv[i]); return 5;
        }
        int rc = copyFile(argv[i], dest);
        if (rc != 0) { P("[ERR] 复制失败 %s -> %s (rc=%d)", argv[i], dest, rc); return 6; }
        P("[OK] 已复制 %s -> %s", argv[i], dest);
        id s = makeString(dest);
        if (s) { msg1(arr, "addObject:", s); okCount++; }
    }
    P("[INFO] 待登记文件数 = %d", okCount);

    if (!loadFW(kMLPath)) return 7;
    id lib = makeLibrary();
    const char *used = callImport(lib, arr);
    if (!used) { P("[ERR] 私有导入 API 不可用，请先跑 oldmusicimport --probe"); return 8; }
    P("[INFO] 已调用 -%s，等待系统写入媒体库…", used);

    long long after = before;
    for (int i = 0; i < 30; i++) {
        sleep(1);
        after = dbCount();
        if (after > before) break;
    }
    P("[INFO] 导入后媒体库条目数 = %lld（变化 %+lld）", after, after - before);

    if (pool) msg0(pool, "drain");

    if (after > before) {
        P("[RESULT] SUCCESS 已登记 %d 个文件，新增 %lld 条", okCount, after - before);
        return 0;
    }
    P("[RESULT] PENDING 文件已复制但条目数未变，请把上面日志发回");
    return 9;
}

int main(int argc, char *argv[]) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc < 2) { P("用法: oldmusicimport [--probe|--status|<mp3 路径> ...]"); return 1; }
    if (!strcmp(argv[1], "--probe"))  { probe(); return 0; }
    if (!strcmp(argv[1], "--status")) { P("[INFO] 媒体库条目数 = %lld", dbCount()); return 0; }
    if (!strcmp(argv[1], "--help"))   { P("用法: oldmusicimport [--probe|--status|<mp3 路径> ...]"); return 0; }
    return doImport(argc - 1, argv + 1);
}
