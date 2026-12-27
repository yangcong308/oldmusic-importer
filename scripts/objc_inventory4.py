#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""objc_inventory4.py —— 从最终 armv7 Mach-O 里直接读出 ObjC 类清单（不依赖 otool/llvm）。

为什么自己解析：报告的“类清单”必须来自最终产物本身，而不是源码猜的或工具摘要。
读的是 __DATA,__objc_classlist（32 位下每项 4 字节指针，指向 objc_class），
再沿 class_ro_t 取类名、方法数、ivar 数、协议数，并对超类做同样的解析（外部超类记为“绑定”）。

输出固定格式，便于人和脚本比对：
  # __objc_classlist: size=56 bytes / 4 bytes = 14 entries
  [ 0] addr=0x... name=OMAppDelegate super=NSObject methods=5 ivars=1 protocols=0
  ...
  # 汇总：14 条 / 14 个唯一类名 / 重复：无
"""

import argparse
import struct
import sys

LC_SEGMENT = 0x1


class MachO(object):
    def __init__(self, path):
        self.blob = open(path, "rb").read()
        magic = struct.unpack("<I", self.blob[:4])[0]
        if magic != 0xFEEDFACE:
            raise SystemExit("objc_inventory4: 不是 32 位小端 Mach-O（magic=0x%08x）" % magic)
        self.segs = []
        self.sections = {}
        ncmds = struct.unpack("<I", self.blob[16:20])[0]
        off = 28
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack("<II", self.blob[off:off + 8])
            if cmd == LC_SEGMENT:
                vmaddr, vmsize, fileoff, filesize = struct.unpack("<IIII", self.blob[off + 24:off + 40])
                self.segs.append((vmaddr, vmsize, fileoff, filesize))
                nsects = struct.unpack("<I", self.blob[off + 48:off + 52])[0]
                soff = off + 56
                for _s in range(nsects):
                    raw = self.blob[soff:soff + 68]
                    sectname = raw[0:16].rstrip(b"\0").decode("latin-1")
                    segname = raw[16:32].rstrip(b"\0").decode("latin-1")
                    addr, size, offset = struct.unpack("<III", raw[32:44])
                    self.sections[(segname, sectname)] = (addr, size, offset)
                    soff += 68
            off += cmdsize

    def off_of(self, vmaddr):
        for vmaddr0, vmsize, fileoff, _filesize in self.segs:
            if vmaddr0 <= vmaddr < vmaddr0 + vmsize:
                return fileoff + (vmaddr - vmaddr0)
        return None

    def u32(self, vmaddr):
        o = self.off_of(vmaddr)
        if o is None or o + 4 > len(self.blob):
            return None
        return struct.unpack("<I", self.blob[o:o + 4])[0]

    def cstr(self, vmaddr):
        if not vmaddr:
            return None
        o = self.off_of(vmaddr)
        if o is None:
            return None
        end = self.blob.find(b"\0", o)
        if end < 0:
            return None
        return self.blob[o:end].decode("latin-1")

    def section(self, seg, sect):
        return self.sections.get((seg, sect))


def class_info(m, cls_addr, depth=0):
    """返回 (name, super_name, method_count, ivar_count, proto_count, super_va)。"""
    data = m.u32(cls_addr + 16)          # objc_class.data -> class_ro_t
    super_va = m.u32(cls_addr + 4)       # objc_class.superclass（外部超类在文件里是 0，靠绑定填）
    if data is None:
        return (None, None, 0, 0, 0, super_va)
    # 32 位 class_ro_t 没有 reserved 字段：flags, instanceStart, instanceSize, ivarLayout,
    # name(+16), baseMethods(+20), baseProtocols(+24), ivars(+28), weakIvarLayout(+32), baseProperties(+36)
    ro = data
    name = m.cstr(m.u32(ro + 16) or 0)
    method_list = m.u32(ro + 20) or 0
    proto_list = m.u32(ro + 24) or 0
    ivar_list = m.u32(ro + 28) or 0

    def method_count(addr):
        # method_list_t: uint32 entsizeAndFlags; uint32 count
        if not addr:
            return 0
        return m.u32(addr + 4) or 0

    def ivar_count(addr):
        # ivar_list_t: uint32 entsize; uint32 count
        if not addr:
            return 0
        return m.u32(addr + 4) or 0

    def proto_count(addr):
        # protocol_list_t: uint32 count; 指针数组
        if not addr:
            return 0
        return m.u32(addr + 0) or 0

    super_name = None
    if super_va:
        if depth < 4:
            sn, _s2, _m2, _i2, _p2, _x = class_info(m, super_va, depth + 1)
            super_name = sn
        else:
            super_name = "?"
    return (name, super_name, method_count(method_list), ivar_count(ivar_list),
            proto_count(proto_list), super_va)


def methods_of(m, cls_addr, limit=40):
    """实例方法（类自身）+ 类方法（元类，用 + 前缀标出）。"""
    out = []
    for is_meta, base_addr in ((False, cls_addr), (True, m.u32(cls_addr) or 0)):
        if is_meta and not base_addr:
            continue
        for name in _methods_at(m, base_addr, limit):
            out.append(("+ " if is_meta else "- ") + name)
    return out


def _methods_at(m, cls_addr, limit=40):
    data = m.u32(cls_addr + 16)
    if data is None:
        return []
    ro = data
    ml = m.u32(ro + 20) or 0
    if not ml:
        return []
    entsize_flags = m.u32(ml) or 0
    entsize = entsize_flags & 0x0000FFFF
    count = m.u32(ml + 4) or 0
    if entsize == 0:
        entsize = 12
    out = []
    base = ml + 8
    for i in range(min(count, limit)):
        entry = base + i * entsize
        sel = m.u32(entry) or 0
        name = m.cstr(sel)
        if name:
            out.append(name)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--macho", required=True)
    ap.add_argument("--out", default=None)
    ap.add_argument("--methods", action="store_true", help="同时列出每个类的方法名")
    args = ap.parse_args()

    m = MachO(args.macho)
    sec = m.section("__DATA", "__objc_classlist") or m.section("__DATA_CONST", "__objc_classlist")
    lines = []
    if sec is None:
        print("OBJC_INVENTORY: FAIL 找不到 __objc_classlist 段")
        return 2
    addr, size, offset = sec
    n = size // 4
    lines.append("# %s" % args.macho)
    lines.append("# __objc_classlist: addr=0x%x size=%d bytes / 4 bytes = %d entries" % (addr, size, n))
    names = []
    for i in range(n):
        va = struct.unpack("<I", m.blob[offset + i * 4: offset + i * 4 + 4])[0]
        name, sup, nm, ni, np_, sup_va = class_info(m, va)
        names.append(name)
        lines.append("[%2d] addr=0x%06x name=%-24s super=%-22s methods=%d ivars=%d protocols=%d"
                     % (i, va, name or "(?)",
                        sup if sup else ("外部绑定(文件内为0)" if not sup_va else "外部绑定(%#x)" % sup_va),
                        nm, ni, np_))
        if args.methods:
            for s in methods_of(m, va):
                lines.append("        %s" % s)
    uniq = sorted(set(names))
    dup = [x for x in set(names) if names.count(x) > 1]
    lines.append("")
    lines.append("# 汇总：%d 条 / %d 个唯一类名 / 重复：%s"
                 % (n, len(uniq), ("、".join(dup) if dup else "无")))
    lines.append("# 唯一类名清单：" + "、".join(uniq))

    text = "\n".join(lines)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    print(text)
    return 0 if not dup else 3


if __name__ == "__main__":
    sys.exit(main())
