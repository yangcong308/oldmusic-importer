/* 兼容头：补回 theos sdk 精简掉的 sys/statfs.h
 *
 * Apple 真实 SDK 里 /usr/include/sys/statfs.h 本身就是一个空壳，内容只是把
 * sys/mount.h 转出来（struct statfs / statfs() 都定义在 sys/mount.h）。
 * theos 的 iPhoneOS9.3.sdk 只带了常用头，缺这个文件，所以按 Apple 原样补回，
 * 让业务源码保持 Apple 官方头文件布局（不为了迁就精简 SDK 去改业务代码）。
 * 本文件不引入任何新类型或新函数，也不参与打包产物。
 */
#ifndef _OM_COMPAT_SYS_STATFS_H
#define _OM_COMPAT_SYS_STATFS_H

#include <sys/mount.h>

#endif /* _OM_COMPAT_SYS_STATFS_H */
