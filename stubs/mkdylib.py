#!/usr/bin/env python3
"""生成一个最小的 32 位 ARM(iOS) Mach-O 动态库存根。

用途：cctools-port 的 ld64 在链接动态可执行文件时强制要求“链接了
libSystem.dylib”。而 Linux 上没有 libtapi，读不了 SDK 里的 libSystem.tbd，
所以这里手工造一个合法但无符号的 dylib 顶上去，配合
`-undefined dynamic_lookup` 让所有符号在运行时由 dyld 解析。

用法: python3 mkdylib.py <输出路径>
"""
import struct
import sys

MH_MAGIC = 0xFEEDFACE
CPU_TYPE_ARM = 12
CPU_SUBTYPE_ARM_V7 = 9
MH_DYLIB = 6
MH_NOUNDEFS = 0x1
MH_DYLDLINK = 0x4
MH_TWOLEVEL = 0x80

LC_SEGMENT = 0x1
LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_ID_DYLIB = 0xD
LC_VERSION_MIN_IPHONEOS = 0x25

IOS_6_1 = 0x00060100
SDK_9_3 = 0x00090300


def pad4(b):
    return b + b"\x00" * ((4 - len(b) % 4) % 4)


def build(install_name="/usr/lib/libSystem.B.dylib"):
    name = pad4(install_name.encode() + b"\x00")

    id_dylib = struct.pack(
        "<IIIIII", LC_ID_DYLIB, 24 + len(name), 24, 0, 0x00010000, 0x00010000
    ) + name

    def segment(segname, vmaddr, vmsize, fileoff, filesize, maxprot, initprot):
        return struct.pack(
            "<II16sIIIIiiII",
            LC_SEGMENT, 56,
            segname.encode().ljust(16, b"\x00"),
            vmaddr, vmsize, fileoff, filesize, maxprot, initprot, 0, 0,
        )

    text_size = 0x1000
    linkedit_off = text_size
    linkedit_size = 0x100

    text = segment("__TEXT", 0, text_size, 0, text_size, 7, 5)
    linkedit = segment("__LINKEDIT", linkedit_off, text_size,
                       linkedit_off, linkedit_size, 7, 1)

    symtab = struct.pack("<IIIIII", LC_SYMTAB, 24, linkedit_off, 0, linkedit_off, 0)
    dysymtab = struct.pack("<II", LC_DYSYMTAB, 80) + b"\x00" * 72
    version_min = struct.pack("<IIII", LC_VERSION_MIN_IPHONEOS, 16, IOS_6_1, SDK_9_3)

    cmds = [id_dylib, text, linkedit, symtab, dysymtab, version_min]
    sizeofcmds = sum(len(c) for c in cmds)
    header = struct.pack(
        "<IIIIIII", MH_MAGIC, CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7, MH_DYLIB,
        len(cmds), sizeofcmds, MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL,
    )

    blob = header + b"".join(cmds)
    return blob.ljust(linkedit_off + linkedit_size, b"\x00")


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "libSystem.armv7.dylib"
    data = build()
    with open(out, "wb") as f:
        f.write(data)
    print("wrote %s (%d bytes)" % (out, len(data)))


if __name__ == "__main__":
    main()
