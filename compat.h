// 兼容层：老 SDK 的 libsystem_c.tbd 被新链接器当成“模拟器版本”丢弃，
// 导致 strcmp 等符号找不到。这里用自写实现替掉，不依赖那个存根。
#ifndef OLDMUSIC_COMPAT_H
#define OLDMUSIC_COMPAT_H

static inline int om_strcmp(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return (int)(unsigned char)*a - (int)(unsigned char)*b;
}

#ifdef strcmp
#undef strcmp
#endif
#define strcmp om_strcmp

#endif
