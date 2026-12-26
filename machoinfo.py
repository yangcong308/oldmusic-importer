#!/usr/bin/env python3
"""读取 Mach-O 头与平台 load command，打印可核验信息。

用法: python3 machoinfo.py <file>
退出码: 0 = 32 位 ARM Mach-O + iOS 平台 + 带入口点；1 = 其它
"""
import struct
import sys

CPU = {7: "i386", 12: "arm", 18: "ppc", 0x01000007: "x86_64", 0x0100000C: "arm64"}
PLAT = {1: "macOS", 2: "iOS", 3: "tvOS", 4: "watchOS", 6: "macCatalyst", 7: "iOSSimulator"}


def main(path):
    d = open(path, "rb").read()
    magic = struct.unpack("<I", d[:4])[0]
    ok32 = magic == 0xfeedface
    cpu, sub, ftype, ncmds, sizeofcmds = struct.unpack("<IIIII", d[4:24])
    print("magic          : %08x (%s)" % (magic, "32-bit Mach-O" if ok32 else "非 32 位 Mach-O"))
    print("cputype        : %d (%s)" % (cpu, CPU.get(cpu, "?")))
    print("cpusubtype     : %d" % sub)
    print("filetype       : %d" % ftype)
    print("ncmds          : %d" % ncmds)

    off = 28
    platform = None
    entry = None
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", d[off:off + 8])
        if cmd == 0x25:
            ver, sdk = struct.unpack("<II", d[off + 8:off + 16])
            print("LC_VERSION_MIN_IPHONEOS: %d.%d.%d (sdk %d.%d)" % (
                ver >> 16, (ver >> 8) & 0xFF, ver & 0xFF, sdk >> 16, (sdk >> 8) & 0xFF))
            platform = "iOS"
        elif cmd == 0x32 and size >= 24:
            p, minos, sdkv, ntools = struct.unpack("<IIII", d[off + 8:off + 24])
            print("LC_BUILD_VERSION: platform=%s minos=%d.%d.%d sdk=%d.%d" % (
                PLAT.get(p, p), minos >> 16, (minos >> 8) & 0xFF, minos & 0xFF,
                sdkv >> 16, (sdkv >> 8) & 0xFF))
            platform = PLAT.get(p, str(p))
        elif cmd in (0xC, 0x8000001C):
            if size > 24:
                nameoff = struct.unpack("<I", d[off + 8:off + 12])[0]
                raw = d[off + nameoff:off + size].split(b"\x00")[0].decode("utf-8", "replace")
                print("dylib          : %s" % raw)
        elif cmd == 0x28:
            entryoff = struct.unpack("<Q", d[off + 8:off + 16])[0]
            entry = "LC_MAIN entryoff=%#x" % entryoff
        elif cmd == 0x5:
            entry = "LC_UNIXTHREAD"
        off += size

    print("entry          : %s" % (entry or "缺失（不可执行）"))

    good = ok32 and cpu == 12 and platform == "iOS" and entry is not None
    print("VERDICT        : %s" % ("OK 32-bit ARM iOS 可执行二进制" if good else "不符合要求"))
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
