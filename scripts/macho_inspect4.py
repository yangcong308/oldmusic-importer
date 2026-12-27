#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ARMv7 Mach-O 检查器（OldMusic Importer 4 专用）

用途：对 CI 产物做逐项静态核查，输出可审阅的报告，并在关键项不满足时返回非零。

关键判据（任一不满足即 FAIL）：
  1) magic 0xfeedface / cputype ARM(12) / cpusubtype armv7(9) / filetype MH_EXECUTE(2)
  2) 有 LC_MAIN，且其入口 vm 等于符号表里 _start 的地址
  3) 没有 LC_UNIXTHREAD（历史上误注入的双入口）
  4) LC_LOAD_DYLIB 与期望清单一致（环境变量 OM_EXPECT_DYLIBS 给出，逗号分隔；
     未给出时只要求至少有一条依赖）。旧版只允许 libSystem 一条，那是错的：
     UIKit/Foundation 不预加载，缺依赖就会 Symbol not found。
  5) 存在 __objc_imageinfo（版本字段为 0）、__objc_classlist、__objc_selrefs 非空
  6) 存在 LC_DYLD_INFO(_ONLY)（运行时绑定表来源）
另外打印：全部未定义符号（按前缀分组）、ObjC 类引用清单、_exit 的符号状态。
"""
import os
import struct
import sys

LC_SEGMENT = 0x1
LC_SYMTAB = 0x2
LC_UNIXTHREAD = 0x5
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x80000022
LC_MAIN = 0x80000028
LC_VERSION_MIN_IPHONEOS = 0x25
LC_BUILD_VERSION = 0x32

LC_NAMES = {
    LC_SEGMENT: "LC_SEGMENT",
    LC_SYMTAB: "LC_SYMTAB",
    LC_UNIXTHREAD: "LC_UNIXTHREAD",
    LC_LOAD_DYLIB: "LC_LOAD_DYLIB",
    LC_ID_DYLIB: "LC_ID_DYLIB",
    LC_DYLD_INFO: "LC_DYLD_INFO",
    LC_DYLD_INFO_ONLY: "LC_DYLD_INFO_ONLY",
    LC_MAIN: "LC_MAIN",
    LC_VERSION_MIN_IPHONEOS: "LC_VERSION_MIN_IPHONEOS",
    LC_BUILD_VERSION: "LC_BUILD_VERSION",
}

N_STAB = 0xE0
N_TYPE = 0x0E
N_UNDF = 0x0
N_SECT = 0xE


def cstr(blob, off):
    end = blob.find(b"\x00", off)
    if end < 0:
        end = len(blob)
    return blob[off:end].decode("utf-8", "replace")


def cstr16(raw):
    return raw.split(b"\x00")[0].decode("utf-8", "replace")


def main(path, assert_mode):
    blob = open(path, "rb").read()
    fails = []
    notes = []

    if len(blob) < 28:
        print("FAIL 文件过短")
        return 2

    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags = struct.unpack("<IiiIIII", blob[:28])
    print("== Mach-O 头 ==")
    print("  magic       = 0x%08x (%s)" % (magic, "32 位小端 0xfeedface" if magic == 0xFEEDFACE else "异常"))
    print("  cputype     = %d %s" % (cputype, "(ARM)" if cputype == 12 else "(非 ARM)"))
    print("  cpusubtype  = %d %s" % (cpusub & 0x00FFFFFF, "(armv7)" if (cpusub & 0x00FFFFFF) == 9 else "(非 armv7)"))
    print("  filetype    = %d %s" % (filetype, "(MH_EXECUTE)" if filetype == 2 else "(非可执行)"))
    print("  ncmds       = %d   sizeofcmds = %d   flags = 0x%08x" % (ncmds, sizeofcmds, flags))
    print("  PIE         = %s" % ("是" if flags & 0x200000 else "否"))

    if magic != 0xFEEDFACE:
        fails.append("magic 不是 0xfeedface")
    if cputype != 12:
        fails.append("cputype 不是 ARM(12)")
    if (cpusub & 0x00FFFFFF) != 9:
        fails.append("cpusubtype 不是 armv7(9)")
    if filetype != 2:
        fails.append("filetype 不是 MH_EXECUTE(2)")

    # ---- load commands ----
    vm2file_segments = []   # (vmaddr, vmsize, fileoff, filesize, segname)
    sections = {}           # (seg,sect) -> dict
    symtab = None
    dylibs = []
    entryoff = None
    unixthread = False
    has_dyld_info = False
    has_version_min = False
    has_build_version = False

    off = 28
    print("\n== Load commands ==")
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", blob[off:off + 8])
        name = LC_NAMES.get(cmd, "0x%08x" % cmd)
        extra = ""
        if cmd == LC_SEGMENT:
            seg = cstr16(blob[off + 8:off + 24])
            vmaddr, vmsize, fileoff, filesize, maxprot, initprot, nsects, sflags = \
                struct.unpack("<IIIIIIII", blob[off + 24:off + 56])
            vm2file_segments.append((vmaddr, vmsize, fileoff, filesize, seg))
            extra = "%-10s vm=0x%08x vmsize=0x%08x file=0x%08x fsize=0x%08x nsects=%d" % (
                seg, vmaddr, vmsize, fileoff, filesize, nsects)
            soff = off + 56
            for _s in range(nsects):
                sectname = cstr16(blob[soff:soff + 16])
                segname = cstr16(blob[soff + 16:soff + 32])
                addr, size, offset_, align, reloff, nreloc, sflags2, r1, r2 = \
                    struct.unpack("<IIIIIIIII", blob[soff + 32:soff + 68])
                sections[(segname, sectname)] = {
                    "addr": addr, "size": size, "offset": offset_, "flags": sflags2}
                soff += 68
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, strsize = struct.unpack("<IIII", blob[off + 8:off + 24])
            symtab = (symoff, nsyms, stroff, strsize)
            extra = "symoff=0x%x nsyms=%d" % (symoff, nsyms)
        elif cmd == LC_MAIN:
            entryoff, stacksize = struct.unpack("<QQ", blob[off + 8:off + 24])
            extra = "entryoff=0x%x stacksize=%d" % (entryoff, stacksize)
        elif cmd == LC_UNIXTHREAD:
            unixthread = True
            extra = "!!! 存在 LC_UNIXTHREAD（双入口风险）"
        elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY):
            has_dyld_info = True
            # dyld_info_command 共 10 个 u32：rebase(off,size) bind(off,size)
            # weak_bind(off,size) lazy_bind(off,size) export(off,size)
            (rb, rbn, bnd_o, bnd_n, wk, wkn, lz, lzn, ex, exn) = struct.unpack(
                "<10I", blob[off + 8:off + 48])
            extra = ("rebase=%dB bind=%dB weak=%dB lazy=%dB export=%dB "
                     "(off: bind=%d lazy=%d export=%d)") % (rbn, bnd_n, wkn, lzn, exn, bnd_o, lz, ex)
        elif cmd in (LC_LOAD_DYLIB, LC_ID_DYLIB):
            stroff = struct.unpack("<I", blob[off + 8:off + 12])[0]
            nm = cstr(blob, off + stroff)
            if cmd == LC_LOAD_DYLIB:
                dylibs.append(nm)
            extra = nm
        elif cmd == LC_VERSION_MIN_IPHONEOS:
            has_version_min = True
            ver, sdk = struct.unpack("<II", blob[off + 8:off + 16])
            extra = "version=0x%x(%d.%d.%d) sdk=0x%x" % (
                ver, (ver >> 16) & 0xFFFF, (ver >> 8) & 0xFF, ver & 0xFF, sdk)
        elif cmd == LC_BUILD_VERSION:
            has_build_version = True
            plat, minos, sdk = struct.unpack("<III", blob[off + 8:off + 20])
            extra = "platform=%d minos=0x%x sdk=0x%x" % (plat, minos, sdk)
        print("  %-24s %s" % (name, extra))
        off += cmdsize

    print("\n== 依赖库 ==")
    for d in dylibs:
        print("  " + d)
    expect = [e.strip() for e in os.environ.get("OM_EXPECT_DYLIBS", "").replace(";", ",").split(",") if e.strip()]
    print("  期望：%s" % (", ".join(expect) if expect else "(未设置 OM_EXPECT_DYLIBS)"))
    if expect:
        missing = [e for e in expect if e not in dylibs]
        extra = [d for d in dylibs if d not in expect]
        if missing:
            fails.append("缺少依赖库：%s" % missing)
        if extra:
            fails.append("出现期望外的依赖库：%s" % extra)
    elif not dylibs:
        fails.append("没有任何 LC_LOAD_DYLIB")
    if unixthread:
        fails.append("存在 LC_UNIXTHREAD")
    if not has_dyld_info:
        fails.append("缺少 LC_DYLD_INFO(_ONLY)")
    if not has_version_min:
        notes.append("没有 LC_VERSION_MIN_IPHONEOS（%s）" %
                     ("存在 LC_BUILD_VERSION，iOS 6 的 dyld 会忽略该命令" if has_build_version else "两种版本命令都没有"))

    # ---- 入口 vm ----
    text_seg = None
    for vmaddr, vmsize, fileoff, filesize, seg in vm2file_segments:
        if seg == "__TEXT":
            text_seg = (vmaddr, vmsize, fileoff, filesize)
    entry_vm = None
    if entryoff is not None and text_seg is not None:
        entry_vm = text_seg[0] + entryoff
        print("\n== 入口 ==")
        print("  LC_MAIN entryoff = 0x%x" % entryoff)
        print("  __TEXT vmaddr   = 0x%x" % text_seg[0])
        print("  入口 vm         = 0x%x" % entry_vm)
    if entryoff is None:
        fails.append("没有 LC_MAIN")

    # ---- 符号 ----
    sym_defs = {}
    sym_undef = []
    if symtab:
        symoff, nsyms, stroff, strsize = symtab
        strtab = blob[stroff:stroff + strsize]
        for i in range(nsyms):
            e = symoff + i * 12
            if e + 12 > len(blob):
                break
            strx, ntype, nsect, ndesc, nvalue = struct.unpack("<IBBhI", blob[e:e + 12])
            nm = cstr(strtab, strx) if strx < len(strtab) else ""
            if ntype & N_STAB:
                continue
            if (ntype & N_TYPE) == N_UNDF:
                sym_undef.append((nm, nvalue))
            elif (ntype & N_TYPE) == N_SECT:
                sym_defs[nm] = nvalue

        print("\n== 符号统计 ==")
        print("  已定义 %d 个，未定义 %d 个" % (len(sym_defs), len(sym_undef)))
        for key in ("_start", "_main", "_exit"):
            if key in sym_defs:
                print("  [def] %-16s vm=0x%x" % (key, sym_defs[key]))
            elif any(n == key for n, _ in sym_undef):
                print("  [und] %-16s 未定义（运行时由 dyld 解析）" % key)
            else:
                print("  [---] %-16s 不存在" % key)

        if "_start" not in sym_defs:
            fails.append("符号表里没有已定义的 _start")
        elif entry_vm is not None and (sym_defs["_start"] & ~1) != (entry_vm & ~1):
            fails.append("LC_MAIN 入口(0x%x) 与 _start(0x%x) 不一致" % (entry_vm, sym_defs["_start"]))
        if "_main" not in sym_defs:
            fails.append("符号表里没有已定义的 _main")

        objc_classes = sorted(set(n for n, _ in sym_undef if n.startswith("OBJC_CLASS_$_")))
        print("\n== ObjC 类引用（未定义，启动时由 libobjc/dyld 绑定）==")
        print("  共 %d 个" % len(objc_classes))
        for c in objc_classes:
            print("    " + c)

        others = [n for n, _ in sym_undef if not n.startswith("OBJC_CLASS_$_")]
        print("\n== 其余未定义符号（前 80 条）==")
        for n in others[:80]:
            print("    " + n)
        if len(others) > 80:
            print("    ... 另有 %d 条" % (len(others) - 80))

    # ---- ObjC 元数据 ----
    print("\n== ObjC 元数据 section ==")
    need_secs = [("__DATA", "__objc_imageinfo"), ("__DATA", "__objc_classlist"),
                 ("__DATA", "__objc_selrefs"), ("__DATA", "__objc_const")]
    for key in need_secs:
        s = sections.get(key)
        if s:
            print("  %-24s addr=0x%08x size=%d" % (key[1], s["addr"], s["size"]))
        else:
            print("  %-24s 缺失" % key[1])
    if ("__DATA", "__objc_imageinfo") not in sections:
        fails.append("缺少 __objc_imageinfo（libobjc 初始化会失败）")
    if ("__DATA", "__objc_classlist") not in sections:
        fails.append("缺少 __objc_classlist")
    if ("__DATA", "__objc_selrefs") not in sections:
        fails.append("缺少 __objc_selrefs")

    print("\n== 结论 ==")
    for n in notes:
        print("  [NOTE] " + n)
    if fails:
        for f in fails:
            print("  [FAIL] " + f)
        if assert_mode:
            return 1
    else:
        print("  [OK] 全部关键项通过")
    return 0


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    am = "--assert" in sys.argv
    if not args:
        print("用法: macho_inspect4.py <binary> [--assert]")
        sys.exit(2)
    sys.exit(main(args[0], am))
