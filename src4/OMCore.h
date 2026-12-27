#import <Foundation/Foundation.h>

/* ---------- 日志：UIApplicationMain 之前即可用，全程不写 stdout ---------- */
void OMLogStart(int argc, char **argv);
void OMLog(NSString *fmt, ...);
NSString *OMLogDir(void);
NSString *OMLogCurrentPath(void);
/* 返回数组，元素为 NSDictionary：name/path/bytes/mtime(NSString) */
NSArray *OMLogFiles(void);
/* 读取文件尾部最多 maxBytes 字节 */
NSString *OMLogTail(NSString *path, NSUInteger maxBytes);

/* ---------- 路径 ---------- */
NSString *OMAppHome(void);
NSString *OMDataDir(void);
/* 写入是否限定在本 App 容器内（本轮只允许容器内写入，越权目录一律拒绝） */
BOOL OMPathInsideContainer(NSString *path);
NSString *OMRecordsPath(void);

/* ---------- 设置 ---------- */
@interface OMSettings : NSObject
+ (OMSettings *)shared;
@property (nonatomic, retain) NSString *destDir;
@property (nonatomic, assign) BOOL verifyAfterCopy;
/* 0=自动改名 1=跳过 2=覆盖 */
@property (nonatomic, assign) NSInteger nameConflict;
+ (NSString *)conflictTitle:(NSInteger)mode;
@end

/* ---------- 导入记录 ---------- */
@interface OMRecord : NSObject
+ (NSArray *)all;
+ (void)addRecord:(NSDictionary *)rec;
+ (void)clearAll;
@end

/* ---------- 权限探针（真实读写，唯一临时文件） ---------- */
@interface OMProbe : NSObject
+ (NSArray *)run;
@end

/* ---------- 工具 ---------- */
NSString *OMFormatBytes(unsigned long long v);
NSString *OMErrnoText(int e);
NSString *OMHexString(const unsigned char *buf, NSUInteger len);
BOOL OMWriteProbe(NSString *dir, NSString **detail);
