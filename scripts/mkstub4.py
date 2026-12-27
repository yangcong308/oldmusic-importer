#!/usr/bin/env python3
"""从 SDK 的 .tbd（text-based stub）生成可给 ld64 读取的 32 位 ARM 存根 dylib。

为什么要这个：Linux 上没有 libtapi，cctools-port 的 ld64 读不了 SDK 里的 .tbd。
为了让链接期得到"正常的按库两级绑定"（而不是用 -undefined dynamic_lookup 把
所有符号都丢给运行时的平坦查找），这里按 .tbd 的导出表生成同名存根 dylib：

  * 存根的 install-name 与真机上的库路径完全一致，所以 ld64 写进产物的
    LC_LOAD_DYLIB 就是 iOS 真机路径，运行时加载的是真库；
  * 存根导出 .tbd 里登记的符号（含 re-exports 展开），ld64 因此能把每个
    undefined 符号绑定到"具体的库序号"，而不是 DYNAMIC_LOOKUP。

存根只参与链接，不会被安装、不会上真机。

用法：
  python3 mkstub4.py --sdk <SDK> --tbd <A.tbd> [<B.tbd> ...] --out <Y.dylib> \
      [--install-name <name>] [--expand-reexports] [--list-only]
"""
import argparse
import os
import re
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

N_SECT = 0x0E
N_EXT = 0x1


# ---------------------------------------------------------------- tbd 解析
def _read_bracket_list(lines, idx):
    """从第 idx 行开始读取一个 [ ... ] 列表（可能跨行），返回 (items, 最后一行下标)。"""
    buf = lines[idx]
    while "]" not in buf and idx + 1 < len(lines):
        idx += 1
        buf += " " + lines[idx]
    if "[" not in buf or "]" not in buf:
        return [], idx
    inner = buf[buf.index("[") + 1: buf.rindex("]")]
    items = []
    for part in inner.split(","):
        p = part.strip().strip("'\"")
        if p:
            items.append(p)
    return items, idx


def parse_tbd(path):
    """解析一份 .tbd，返回 dict：install_name/platform/version/exports/reexports/
    classes/reexport_classes，以及 reexport_install_names（re-exports 的库路径）。"""
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()

    out = {
        "path": path,
        "install_name": None,
        "platform": None,
        "min_version": None,
        "current_version": None,
        "exports": set(),
        "reexports": set(),
        "classes": set(),
        "reexport_classes": set(),
        "reexport_install_names": set(),
    }
    section = None       # 'exports' | 'reexports' | None
    cur_archs = None     # None = 未限定，视为适用

    for i, line in enumerate(lines):
        s = line.strip()
        indented = line.startswith((" ", "\t"))
        # 顶层键（列 0）先处理，避免把缩进的 symbols:/objc-classes: 当成顶层键
        if not indented:
            if s in ("exports:", "reexports:"):
                section = "exports" if s == "exports:" else "reexports"
                cur_archs = None
                continue
            if s.startswith("install-name:"):
                out["install_name"] = s.split(":", 1)[1].strip().strip("'\"")
                continue
            if s.startswith("platform:"):
                out["platform"] = s.split(":", 1)[1].strip()
                continue
            if s.startswith("min-version:"):
                out["min_version"] = s.split(":", 1)[1].strip()
                continue
            if s.startswith("current-version:"):
                out["current_version"] = s.split(":", 1)[1].strip()
                continue
            if s == "---" or s.startswith("---"):
                continue
            if re.match(r"^[A-Za-z][A-Za-z0-9_-]*:", s):
                section = None
                cur_archs = None
                continue

        if s.startswith("- archs:"):
            cur_archs, _ = _read_bracket_list(lines, i)
            cur_archs = set(cur_archs)
            continue
        if re.match(r"^- \S", s) and "archs:" not in s:
            if "targets:" not in s:
                cur_archs = None
            continue

        in_scope = cur_archs is None or "armv7" in cur_archs
        if section and re.match(r"^(symbols|weak-symbols|thread-local-symbols):", s):
            items, _ = _read_bracket_list(lines, i)
            if in_scope:
                out[section].update(items)
            continue
        if section and re.match(r"^objc-(classes|eh-types):", s):
            items, _ = _read_bracket_list(lines, i)
            if in_scope:
                key = "classes" if section == "exports" else "reexport_classes"
                out[key].update(i2 for i2 in items if "." not in i2)
            continue
        if section == "exports" and re.match(r"^re-exports:", s):
            items, _ = _read_bracket_list(lines, i)
            if in_scope:
                out["reexport_install_names"].update(items)
            continue
    return out


def _class_symbol(raw):
    """tbd 里 ObjC 类名带一个前导下划线（_UIResponder），转成 Mach-O 符号。"""
    name = raw[1:] if raw.startswith("_") else raw
    return "_OBJC_CLASS_$_" + name, "_OBJC_METACLASS_$_" + name


def export_symbols(tbd):
    """把一份 tbd 的导出变成 Mach-O 符号名集合。"""
    syms = set()
    for s in tbd["exports"]:
        if s.startswith("$ld$"):
            continue
        syms.add(s)
    for c in tbd["classes"]:
        a, b = _class_symbol(c)
        syms.add(a)
        syms.add(b)
    return syms


def resolve_tbd_path(sdk, install_name):
    """把 install-name 映射到 SDK 内的 .tbd 文件路径；找不到返回 None。"""
    rel = install_name.lstrip("/")
    if rel.endswith(".dylib"):
        rel = rel[: -len(".dylib")]
    cand = os.path.join(sdk, rel + ".tbd")
    return cand if os.path.exists(cand) else None


def expand(sdk, tbd, seen=None, depth=0):
    """递归展开 re-exports，返回 (symbols, visited_paths)。"""
    if seen is None:
        seen = set()
    syms = set(export_symbols(tbd))
    visited = [tbd["path"]]
    if depth > 3:
        return syms, visited
    for name in sorted(tbd["reexport_install_names"]):
        p = resolve_tbd_path(sdk, name)
        if not p or p in seen:
            continue
        seen.add(p)
        sub = parse_tbd(p)
        sub_syms, sub_vis = expand(sdk, sub, seen, depth + 1)
        syms |= sub_syms
        visited.extend(sub_vis)
    return syms, visited


# ---------------------------------------------------------------- dylib 生成
def _pad4(b):
    return b + b"\x00" * ((4 - len(b) % 4) % 4)


def build_dylib(install_name, symbols):
    """构造只含 __TEXT/__LINKEDIT、导出给定符号的 32 位 ARM dylib。"""
    strtab = bytearray(b"\x00")
    offsets = []
    for s in symbols:
        offsets.append(len(strtab))
        strtab += s.encode("utf-8") + b"\x00"

    text_filesize = 0x1000
    sect_addr = 0x400
    symoff = text_filesize
    nl = b"".join(
        struct.pack("<IBBhI", off, N_SECT | N_EXT, 1, 0, sect_addr) for off in offsets
    )
    stroff = symoff + len(nl)
    strsize = len(strtab)
    link_size = len(nl) + strsize

    name = _pad4(install_name.encode() + b"\x00")
    id_dylib = struct.pack(
        "<IIIIII", LC_ID_DYLIB, 24 + len(name), 24, 0, 0x00010000, 0x00010000
    ) + name

    sect = struct.pack(
        "<16s16sIIIIIIIII",
        b"__text".ljust(16, b"\x00"),
        b"__TEXT".ljust(16, b"\x00"),
        sect_addr, 0x10, 0x400, 0, 0, 0, 0x80000400, 0, 0,
    )
    text_seg = struct.pack(
        "<II16sIIIIiiII",
        LC_SEGMENT, 56 + 68,
        b"__TEXT".ljust(16, b"\x00"),
        0, text_filesize, 0, text_filesize, 7, 5, 1, 0,
    ) + sect
    link_seg = struct.pack(
        "<II16sIIIIiiII",
        LC_SEGMENT, 56,
        b"__LINKEDIT".ljust(16, b"\x00"),
        text_filesize, 0x1000, symoff, link_size, 7, 1, 0, 0,
    )
    symtab = struct.pack("<IIIIII", LC_SYMTAB, 24, symoff, len(symbols), stroff, strsize)
    dysym = struct.pack("<II", LC_DYSYMTAB, 80) + struct.pack(
        "<18I", 0, 0, 0, len(symbols), len(symbols), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
    ver = struct.pack("<IIII", LC_VERSION_MIN_IPHONEOS, 16, IOS_6_1, SDK_9_3)

    cmds = [id_dylib, text_seg, link_seg, symtab, dysym, ver]
    sizeofcmds = sum(len(c) for c in cmds)
    header = struct.pack(
        "<IIIIIII",
        MH_MAGIC, CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7, MH_DYLIB,
        len(cmds), sizeofcmds, MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL,
    )
    blob = header + b"".join(cmds)
    body = blob.ljust(text_filesize, b"\x00") + nl + bytes(strtab)
    return bytes(body)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tbd", nargs="+", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--sdk", default=None, help="用于展开 re-exports 的 SDK 根目录")
    ap.add_argument("--expand-reexports", action="store_true")
    ap.add_argument("--install-name", default=None)
    ap.add_argument("--lib-key", default=None,
                    help="本库短名（libSystem.B/libobjc.A/UIKit/Foundation/CoreGraphics），用于 --extra-symbols 过滤")
    ap.add_argument("--extra-symbols", default=None,
                    help="补登记符号文件，每行 '<symbol> <lib-key>'（.tbd 缺项时用）")
    ap.add_argument("--list-only", action="store_true")
    args = ap.parse_args()

    tbd = parse_tbd(args.tbd[0])
    install = args.install_name or tbd["install_name"]
    if not install:
        sys.stderr.write("ERR: tbd 没有 install-name，且未用 --install-name 指定\n")
        return 2

    syms = set()
    visited = []
    for p in args.tbd:
        t = parse_tbd(p)
        if args.expand_reexports and args.sdk:
            s, v = expand(args.sdk, t)
            visited.extend(v)
        else:
            s, v = export_symbols(t), [p]
            visited.extend(v)
        syms |= s

    n_extra = 0
    if args.extra_symbols and args.lib_key and os.path.exists(args.extra_symbols):
        with open(args.extra_symbols, encoding="utf-8") as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                if not line:
                    continue
                parts = line.split()
                if len(parts) >= 2 and parts[1] == args.lib_key:
                    syms.add(parts[0])
                    n_extra += 1
    syms = sorted(syms)

    if args.list_only:
        print("install_name=%s" % install)
        print("platform=%s min_version=%s current_version=%s" % (
            tbd["platform"], tbd["min_version"], tbd["current_version"]))
        print("symbols=%d" % len(syms))
        print("tbd_files=%d" % len(visited))
        for p in visited:
            print("  " + p)
        return 0

    data = build_dylib(install, syms)
    with open(args.out, "wb") as f:
        f.write(data)
    print("STUB_OK %s install_name=%s symbols=%d extra=%d bytes=%d tbd_files=%d" % (
        os.path.basename(args.out), install, len(syms), n_extra, len(data), len(visited)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
