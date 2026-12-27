#import <UIKit/UIKit.h>
#import "OMCore.h"

int main(int argc, char *argv[])
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

    /* 日志必须在 UIKit 初始化之前就绪：只依赖 Foundation 与 libSystem，
       不碰 stdout / __stdoutp，也不等 UIApplicationMain。 */
    OMLogStart(argc, argv);
    OMLog(@"main: 进入 UIApplicationMain（argc=%d）", argc);

    int rc = UIApplicationMain(argc, argv, nil, @"OMAppDelegate");
    OMLog(@"main: UIApplicationMain 意外返回 %d（正常不应发生）", rc);

    [pool release];
    return rc;
}
