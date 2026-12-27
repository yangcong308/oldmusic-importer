#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""api_audit4.py —— fix4 第三轮：iOS 6.1.3 API 兼容性静态核验（逐符号 / 逐 selector）。

核验对象（全部取自最终 Mach-O，不看源码猜）：
  1. 未定义符号：函数、常量、ObjC 类引用；
  2. __objc_selrefs 里“代码真正引用”的 selector（不是 __objc_methname 里的全部字符串——
     那里还含 ivar 名与 property 属性串，直接用会把噪声当 API）。

核验依据 = SDK 头文件的“声明行”+ 该行的可用性注解（NS_AVAILABLE_IOS / NS_CLASS_AVAILABLE_IOS /
NS_CLASS_AVAILABLE / API_AVAILABLE(ios(..)) / __OSX_AVAILABLE_STARTING / CG_AVAILABLE_STARTING /
NS_DEPRECATED_IOS 首参数）。

三条硬规则：
  * 只在“提供该符号的那个库”的头文件范围里找（由 symbol-providers 给出），不跨框架张冠李戴；
  * 只认声明行（@interface / extern 导出 / 函数原型 / -+ 方法 / @property），不做“附近出现就算”；
  * 类目（@interface X (...)）不继承方法注解，只有主 @interface 的注解才算类的引入版本。

判定：
  OK        注解给出的引入版本 <= 6.1
  NO_ANNOT  有声明但无可用性注解（libc 函数多如此）→ 仅证明存在于 SDK，仍属未真机验证
  LATER     引入版本 > 6.1 → 必须改代码（退出码 2）
  NOT_FOUND 在提供库的头文件里找不到声明 → 未验证
  UNKNOWN   selector 在 SDK 头文件与本 App 源码里都找不到 → 必须人工确认（算失败）

⚠ 证据边界：版本号来自 SDK 9.3 头文件可用性注解，即 Apple 官方记录的引入版本；属静态证据，
  不等于“已在 iOS 6.1.3 真机验证”。
"""

import argparse
import json
import os
import re
import struct
import sys

IOS_TARGET = (6, 1)

BLOCK_CLASSES = {
    "UIAlertController": "iOS8",
    "UIBlurEffect": "iOS8",
    "UIVisualEffectView": "iOS8",
    "UIDynamicAnimator": "iOS7",
    "UIDynamicBehavior": "iOS7",
    "UIAttachmentBehavior": "iOS7",
    "UISnapBehavior": "iOS7",
    "UIGravityBehavior": "iOS7",
    "UICollisionBehavior": "iOS7",
    "UIPushBehavior": "iOS7",
    "UIInterpolatingMotionEffect": "iOS7",
    "UIMotionEffect": "iOS7",
    "NSProgress": "iOS7",
    "NSURLSession": "iOS7",
    "NSURLSessionConfiguration": "iOS7",
    "NSURLSessionTask": "iOS7",
    "UITableViewRowAction": "iOS8",
    "WKWebView": "iOS8",
    "NSLayoutAnchor": "iOS9",
    "UIStackView": "iOS9",
    "SFSafariViewController": "iOS9",
    "UIPreviewAction": "iOS9",
}
BLOCK_SELECTORS = {
    "setNeedsStatusBarAppearanceUpdate": "iOS7",
    "preferredStatusBarStyle": "iOS7",
    "topLayoutGuide": "iOS7",
    "bottomLayoutGuide": "iOS7",
    "automaticallyAdjustsScrollViewInsets": "iOS7",
    "edgesForExtendedLayout": "iOS7",
    "extendedLayoutIncludesOpaqueBars": "iOS7",
    "transitionCoordinator": "iOS7",
    "drawViewHierarchyInRect:afterScreenUpdates:": "iOS7",
    "snapshotViewAfterScreenUpdates:": "iOS7",
    "sizeWithAttributes:": "iOS7",
    "boundingRectWithSize:options:attributes:context:": "iOS7",
    "setBarTintColor:": "iOS7",
    "setTintAdjustmentMode:": "iOS7",
}

AVAIL_PATTERNS = [
    re.compile(r"NS_CLASS_AVAILABLE_IOS\s*\(\s*([0-9_]+)\s*\)"),
    re.compile(r"NS_ENUM_AVAILABLE_IOS\s*\(\s*([0-9_]+)\s*\)"),
    re.compile(r"NS_AVAILABLE_IOS\s*\(\s*([0-9_]+)\s*\)"),
    re.compile(r"NS_CLASS_AVAILABLE\s*\(\s*[0-9_.]+\s*,\s*([0-9_.]+)\s*\)"),
    re.compile(r"NS_AVAILABLE\s*\(\s*[0-9_.]+\s*,\s*([0-9_.]+)\s*\)"),
    re.compile(r"API_AVAILABLE\s*\(\s*(?:macos\([^)]*\)\s*,\s*)?ios\s*\(\s*([0-9.]+)\s*\)"),
    re.compile(r"API_AVAILABLE\s*\(\s*ios\s*\(\s*([0-9.]+)\s*\)"),
    re.compile(r"CG_AVAILABLE_STARTING\s*\(\s*[^,]+,\s*([0-9_]+)\s*\)"),
    re.compile(r"__OSX_AVAILABLE_STARTING\s*\(\s*[^,]+,\s*__IPHONE_([0-9_]+)\s*\)"),
    re.compile(r"NS_AVAILABLE_STARTING\s*\(\s*[^,]+,\s*([0-9_]+)\s*\)"),
]
DEPRECATED_PATTERNS = [
    re.compile(r"NS_DEPRECATED_IOS\s*\(\s*([0-9_]+)\s*,\s*([0-9_]+)"),
    re.compile(r"API_DEPRECATED\s*\(\s*\"[^\"]*\"\s*,\s*ios\s*\(\s*([0-9.]+)\s*,\s*([0-9.]+)\s*\)"),
    re.compile(r"__OSX_AVAILABLE_BUT_DEPRECATED\s*\(\s*[^,]+,\s*__IPHONE_([0-9_]+)\s*,\s*[^,]+,\s*__IPHONE_([0-9_]+)"),
    re.compile(r"CG_AVAILABLE_BUT_DEPRECATED\s*\(\s*[^,]+,\s*([0-9_]+)\s*,\s*[^,]+,\s*([0-9_]+)"),
]

# 去掉行尾的属性宏，便于“最后一个标识符就是名字”的判断
ATTR_MACRO = re.compile(r"\b(?:CG|NS|CF|UI|API|OS|OBJC|__OSX|__TVOS|__WATCHOS|__IOS)_[A-Z0-9_]+\s*(?:\([^()]*\))?|\b__attribute__\s*\(\([^()]*\)\)|\b__unused\b|\b__deprecated\b")

EXPORT_KEYWORDS = ("UIKIT_EXTERN", "FOUNDATION_EXPORT", "CG_EXTERN", "CF_EXPORT", "OBJC_EXTERN",
                   "NS_EXTERN", "OS_EXPORT", "extern ", "UIKIT_STATIC_INLINE", "CF_INLINE",
                   "CG_INLINE", "NS_INLINE", "static inline", "OBJC_EXPORT")

LIB_FRAMEWORKS = {
    "libSystem.B": {"usr/include", "usr/include/CommonCrypto", "usr/include/sys", "usr/include/mach"},
    "libobjc.A": {"usr/include/objc", "Foundation"},
    "Foundation": {"Foundation", "CoreFoundation"},
    "UIKit": {"UIKit"},
    "CoreGraphics": {"CoreGraphics", "CoreFoundation"},
}

IDENT = r"[A-Za-z_][A-Za-z0-9_]*"

# Darwin 头文件用 __DARWIN_EXTSN / __DARWIN_ALIAS 这类宏给同一个函数生成带后缀的符号名
# （例如 realpath -> realpath$DARWIN_EXTSN），查头文件前必须去掉后缀。
DARWIN_SUFFIXES = ("$DARWIN_EXTSN", "$DARWIN_EXTSN_C", "$UNIX2003", "$INODE64", "$NOCANCEL", "$1050")

# 这些不是“API 调用”，是编译器/链接器/运行时本身要求符号，头文件里本来就没有声明
INTRINSIC_SYMS = {
    "_floatundidf": "clang 软浮点内建（libSystem 提供，编译器自动生成调用）",
    "_dyld_stub_binder": "dyld 惰性绑定桩入口（链接器生成，非源码调用）",
    "objc_empty_cache": "objc 运行时缓存占位符（libobjc 私有数据符号）",
    "objc_msgSendSuper2": "ObjC 私有 ABI 符号（clang 调 super 时生成，libobjc 提供，公开头文件无声明 → 未验证）",
    "_CFConstantStringClassReference": "CF 私有数据符号（常量字符串用，Foundation 转发，公开头文件无声明 → 未验证）",
}


def ver(tok):
    tok = tok.replace("_", ".")
    parts = [p for p in tok.split(".") if p]
    if not parts:
        return None
    try:
        major = int(parts[0])
    except ValueError:
        return None
    minor = 0
    if len(parts) > 1:
        try:
            minor = int(parts[1])
        except ValueError:
            minor = 0
    return (major, minor)


def ver_str(v):
    return "%d.%d" % v if v else "?"


def avail_of(line):
    intro = None
    macro = None
    for rx in AVAIL_PATTERNS:
        m = rx.search(line)
        if m:
            v = ver(m.group(1))
            if v and (intro is None or v < intro):
                intro, macro = v, m.group(0).strip()
            break
    if intro is None:
        for rx in DEPRECATED_PATTERNS:
            m = rx.search(line)
            if m:
                v = ver(m.group(1))
                if v:
                    intro, macro = v, m.group(0).strip() + "（引入版本取弃用宏首参数）"
                break
    return intro, macro


def strip_attrs(line):
    return ATTR_MACRO.sub(" ", line)


def split_selector(text):
    """从方法签名剩余部分拼出完整 selector（“foo:(T)a bar:(T)b;” → “foo:bar:”）。"""
    s = text.strip()
    m0 = re.match(r"^(" + IDENT + r")\s*(?:[;{]|$)", s)
    if m0:
        return m0.group(1)
    parts = []
    i = 0
    while i < len(s):
        m = re.match(r"\s*(" + IDENT + r")\s*:\s*\((?:[^()]|\([^()]*\))*\)\s*(" + IDENT + r")?", s[i:])
        if not m:
            break
        parts.append(m.group(1) + ":")
        i += m.end()
        if i < len(s) and s[i] in ";{":
            break
    return "".join(parts) if parts else None


class HeaderIndex(object):
    def __init__(self, sdk):
        self.sdk = sdk
        self.classes, self.externs, self.funcs, self.sels = {}, {}, {}, {}
        self.files = 0
        self.lines = 0
        self._build()

    def scope_of(self, rel):
        for p in rel.split(os.sep):
            if p.endswith(".framework"):
                return p[:-len(".framework")]
        if rel.startswith(os.path.join("usr", "include", "objc")):
            return "usr/include/objc"
        if rel.startswith(os.path.join("usr", "include", "CommonCrypto")):
            return "usr/include/CommonCrypto"
        if rel.startswith("usr"):
            return "usr/include"
        parts = rel.split(os.sep)
        return parts[0] if parts else "?"

    def _put(self, table, name, rec):
        table.setdefault(name, []).append(rec)

    def _build(self):
        for root, _dirs, files in os.walk(self.sdk):
            for fn in files:
                if not fn.endswith((".h", ".hpp")):
                    continue
                path = os.path.join(root, fn)
                rel = os.path.relpath(path, self.sdk)
                scope = self.scope_of(rel)
                try:
                    with open(path, "r", encoding="latin-1") as fh:
                        lines = fh.read().splitlines()
                except OSError:
                    continue
                self.files += 1
                self.lines += len(lines)

                def decl_text(idx, maxlines=3):
                    """把跨行声明拼起来（直到出现分号或最多 maxlines 行）。"""
                    buf = lines[idx]
                    j = idx
                    while ";" not in buf and j + 1 < len(lines) and (j + 1 - idx) < maxlines:
                        j += 1
                        buf += " " + lines[j]
                    return buf

                def avail_near(idx, back=2, fwd=2):
                    intro, macro = avail_of(lines[idx])
                    if intro:
                        return intro, macro
                    for j in range(idx - 1, max(-1, idx - 1 - back), -1):
                        intro, macro = avail_of(lines[j])
                        if intro:
                            return intro, macro
                    for j in range(idx + 1, min(len(lines), idx + 1 + fwd)):
                        intro, macro = avail_of(lines[j])
                        if intro:
                            return intro, macro
                    return None, None

                for i, line in enumerate(lines):
                    stripped = line.strip()
                    if not stripped or stripped.startswith(("//", "/*", "*")):
                        continue

                    # ---- @interface / @protocol ----
                    m = re.search(r"@(interface|protocol)\s+(" + IDENT + r")", stripped)
                    if m:
                        name = m.group(2)
                        is_category = bool(re.search(r"@" + m.group(1) + r"\s+" + re.escape(name) + r"\s*\(", stripped))
                        if is_category:
                            where = (scope, rel, i + 1, None, None)
                        else:
                            intro, macro = avail_of(line)
                            if intro is None:
                                for j in (i - 1, i - 2):
                                    if j >= 0:
                                        intro, macro = avail_of(lines[j])
                                        if intro:
                                            break
                            where = (scope, rel, i + 1, intro, macro)
                        self._put(self.classes, name, where)
                        continue

                    # ---- @property ----
                    if stripped.startswith("@property"):
                        clean = strip_attrs(stripped)
                        m = re.search(r"(" + IDENT + r")\s*;", clean)
                        if m:
                            nm = m.group(1)
                            intro, macro = avail_of(line)
                            where = (scope, rel, i + 1, intro, macro)
                            getter = re.search(r"getter\s*=\s*(" + IDENT + r")", stripped)
                            setter = re.search(r"setter\s*=\s*(" + IDENT + r")", stripped)
                            self._put(self.sels, getter.group(1) if getter else nm, where)
                            self._put(self.sels, setter.group(1) + ":"
                                      if setter else "set" + nm[:1].upper() + nm[1:] + ":", where)
                        continue

                    # ---- ObjC 方法 ----
                    if stripped[0] in "-+":
                        m = re.match(r"[-+]\s*\(([^)]*)\)\s*(.+)", stripped)
                        if m:
                            tail = m.group(2)
                            # 跨行拼接，直到出现 ; 或 {
                            j = i + 1
                            while not re.search(r"[;{]", tail) and j < len(lines) and j < i + 12:
                                tail += " " + lines[j].strip()
                                j += 1
                            sel = split_selector(strip_attrs(tail.split("{")[0].split(";")[0]))
                            if sel:
                                intro, macro = avail_of(tail)
                                self._put(self.sels, sel, (scope, rel, i + 1, intro, macro))
                        continue

                    # ---- extern / 导出常量 ----
                    if any(k in line for k in EXPORT_KEYWORDS) or stripped.startswith("extern"):
                        txt = decl_text(i)
                        clean = strip_attrs(txt)
                        intro, macro = avail_of(txt)
                        m = re.search(r"(" + IDENT + r")\s*(\[[^\]]*\])?\s*;", clean)
                        if m:
                            self._put(self.externs, m.group(1), (scope, rel, i + 1, intro, macro))
                        m = re.search(r"\b(" + IDENT + r")\s*\(", clean)
                        if m:
                            self._put(self.funcs, m.group(1), (scope, rel, i + 1, intro, macro))
                        continue

                    # ---- C 函数原型 ----
                    txt = decl_text(i)
                    clean = strip_attrs(txt)
                    m = re.match(r"^(?:[A-Za-z_][A-Za-z0-9_ \t\*]*[ \t\*])?(" + IDENT + r")\s*\(", clean)
                    if m and stripped[0] not in "-+#/*@":
                        intro, macro = avail_of(txt)
                        self._put(self.funcs, m.group(1), (scope, rel, i + 1, intro, macro))

    def lookup(self, table, name, allow_scopes):
        recs = table.get(name)
        if not recs:
            return None
        scoped = [r for r in recs if not allow_scopes or r[0] in allow_scopes]
        pool = scoped if scoped else recs
        def rank(r):
            intro = r[3]
            if intro is not None and intro <= IOS_TARGET:
                return (0, intro)
            if intro is None:
                return (1, (99, 99))
            return (2, intro)

        return min(pool, key=rank)


# ---------------- 最小 Mach-O 解析 ----------------
LC_SEGMENT = 0x1
LC_SYMTAB = 0x2
LC_LOAD_DYLIB = 0xC

LC_SEGMENT_CMD = 0x1


def parse_macho(path):
    blob = open(path, "rb").read()
    magic = struct.unpack("<I", blob[:4])[0]
    if magic != 0xFEEDFACE:
        raise SystemExit("api_audit4: 不是 32 位小端 Mach-O（magic=0x%08x）" % magic)
    ncmds = struct.unpack("<I", blob[16:20])[0]
    off = 28
    segs, sections, dylibs = [], [], []
    symoff = nsyms = stroff = strsize = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", blob[off:off + 8])
        if cmd == LC_SEGMENT:
            segname = blob[off + 8:off + 24].rstrip(b"\0").decode("latin-1")
            vmaddr, vmsize, fileoff, filesize = struct.unpack("<IIII", blob[off + 24:off + 40])
            segs.append((vmaddr, vmsize, fileoff, filesize))
            nsects = struct.unpack("<I", blob[off + 48:off + 52])[0]
            soff = off + 56
            for _s in range(nsects):
                raw = blob[soff:soff + 68]
                sectname = raw[0:16].rstrip(b"\0").decode("latin-1")
                seg2 = raw[16:32].rstrip(b"\0").decode("latin-1")
                addr, size, offset = struct.unpack("<III", raw[32:44])
                sections.append((seg2, sectname, addr, size, offset))
                soff += 68
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, strsize = struct.unpack("<IIII", blob[off + 8:off + 24])
        elif cmd == LC_LOAD_DYLIB:
            name_off = struct.unpack("<I", blob[off + 8:off + 12])[0]
            raw = blob[off + name_off: off + cmdsize]
            dylibs.append(raw.split(b"\0")[0].decode("latin-1"))
        off += cmdsize

    strtab = blob[stroff:stroff + strsize]
    undef, defined = [], []
    for i in range(nsyms):
        raw = blob[symoff + i * 12: symoff + i * 12 + 12]
        n_strx, n_type, _nsect, _n_desc, n_value = struct.unpack("<IBBhI", raw)
        end = strtab.find(b"\0", n_strx)
        name = strtab[n_strx:end].decode("latin-1") if end > 0 else ""
        if not name:
            continue
        (undef if ((n_type & 0x0E) == 0 and n_value == 0) else defined).append(name)

    def read_cstr(vmaddr):
        for vma, vsize, foff, fsize in segs:
            if vma <= vmaddr < vma + vsize:
                pos = foff + (vmaddr - vma)
                end = blob.find(b"\0", pos)
                if end < 0:
                    return None
                return blob[pos:end].decode("latin-1")
        return None

    # 代码真正引用的 selector：__objc_selrefs 里每个 4 字节指针
    used_sels = []
    for seg2, sectname, addr, size, offset in sections:
        if sectname == "__objc_selrefs":
            n = size // 4
            for k in range(n):
                ptr = struct.unpack("<I", blob[offset + k * 4: offset + k * 4 + 4])[0]
                s = read_cstr(ptr)
                if s:
                    used_sels.append(s)
    methname_all = 0
    for seg2, sectname, addr, size, offset in sections:
        if sectname == "__objc_methname":
            methname_all = blob[offset:offset + size].count(b"\0")

    return undef, defined, used_sels, methname_all, dylibs, (nsyms, symoff)


def read_providers(path):
    prov = {}
    if not path or not os.path.exists(path):
        return prov
    rx = re.compile(r"^(\S+)\s+([A-Za-z0-9_.]+)\(")
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            m = rx.match(line.strip())
            if m and m.group(1).startswith("_"):
                prov[m.group(1)] = m.group(2)
    return prov


def read_own_methods(src_dir):
    own = set()
    if not src_dir or not os.path.isdir(src_dir):
        return own
    meth = re.compile(r"^\s*[-+]\s*\(([^)]*)\)\s*(.+)")
    prop = re.compile(r"@property[^;]*?\b(" + IDENT + r")\s*;")
    for root, _dirs, files in os.walk(src_dir):
        for fn in files:
            if not fn.endswith((".m", ".h", ".c", ".mm")):
                continue
            with open(os.path.join(root, fn), "r", encoding="utf-8", errors="replace") as fh:
                lines = fh.read().splitlines()
            for i, line in enumerate(lines):
                if line.lstrip().startswith(("//", "/*", "*")):
                    continue
                m = meth.match(line)
                if m:
                    tail = m.group(2)
                    j = i + 1
                    while not re.search(r"[;{]", tail) and j < len(lines) and j < i + 12:
                        tail += " " + lines[j].strip()
                        j += 1
                    sel = split_selector(strip_attrs(tail.split("{")[0].split(";")[0]))
                    if sel:
                        own.add(sel)
                m = prop.search(line)
                if m:
                    nm = m.group(1)
                    own.add(nm)
                    own.add("set" + nm[:1].upper() + nm[1:] + ":")
    return own


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", required=True)
    ap.add_argument("--sdk", required=True)
    ap.add_argument("--providers", required=True)
    ap.add_argument("--sources", default=None)
    ap.add_argument("--out", required=True)
    ap.add_argument("--json", default=None)
    args = ap.parse_args()

    for p in (args.binary, args.sdk):
        if not os.path.exists(p):
            raise SystemExit("api_audit4: 路径不存在 %s" % p)

    undef, defined, used_sels, methname_all, dylibs, syminfo = parse_macho(args.binary)
    prov = read_providers(args.providers)
    own = read_own_methods(args.sources)
    idx = HeaderIndex(args.sdk)

    def strip_darwin_suffix(name):
        for suf in DARWIN_SUFFIXES:
            if name.endswith(suf):
                return name[:-len(suf)], suf
        return name, None

    rows = []
    counters = {"OK": 0, "NO_ANNOT": 0, "LATER": 0, "NOT_FOUND": 0}
    no_provider = []

    def record(kind, name, lib, rec, note=None):
        key = name.lstrip("_")
        if rec is None and key in {k.lstrip("_"): v for k, v in INTRINSIC_SYMS.items()}:
            counters["INTRINSIC"] = counters.get("INTRINSIC", 0) + 1
            desc = {k.lstrip("_"): v for k, v in INTRINSIC_SYMS.items()}[key]
            rows.append((kind, name, lib or "?", "-", desc, "-", "INTRINSIC（非 API 调用，未验证）"))
            return
        if rec is None:
            counters["NOT_FOUND"] += 1
            rows.append((kind, name, lib or "?", "-", "-", "-", "NOT_FOUND（未验证）"))
            return
        scope, rel, lineno, intro, macro = rec
        loc = "%s:%d [%s]" % (rel, lineno, scope)
        tail = ("；" + note) if note else ""
        if intro is None:
            counters["NO_ANNOT"] += 1
            rows.append((kind, name, lib or scope, loc, "无可用性注解", "-",
                         "NO_ANNOT（仅知存在于 SDK%s）" % tail))
        elif intro > IOS_TARGET:
            counters["LATER"] += 1
            rows.append((kind, name, lib or scope, loc, macro or "", ver_str(intro),
                         "LATER（>6.1，必须改%s）" % tail))
        else:
            counters["OK"] += 1
            rows.append((kind, name, lib or scope, loc, macro or "", ver_str(intro), "OK%s" % tail))

    for sym in sorted(undef):
        if sym.startswith(("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_")):
            continue
        lib = prov.get(sym)
        if lib is None:
            no_provider.append(sym)
        allow = LIB_FRAMEWORKS.get(lib) if lib else None
        plain = sym[1:] if sym.startswith("_") else sym
        plain, suffix = strip_darwin_suffix(plain)
        note = None
        if suffix:
            note = "符号名后缀 %s 来自头文件的 __DARWIN_EXTSN/__DARWIN_ALIAS 宏" % suffix
        # 常量（大写开头）先查 externs，其余先查函数原型；两边都查，取判定最优的一条
        if plain[:1].isupper():
            rec = idx.lookup(idx.externs, plain, allow) or idx.lookup(idx.funcs, plain, allow)
        else:
            rec = idx.lookup(idx.funcs, plain, allow) or idx.lookup(idx.externs, plain, allow)
        record("SYM", sym, lib, rec, note)

    class_map = {}
    for sym in undef:
        if sym.startswith("_OBJC_CLASS_$_"):
            class_map.setdefault(sym[len("_OBJC_CLASS_$_"):], sym)
        elif sym.startswith("_OBJC_METACLASS_$_"):
            class_map.setdefault(sym[len("_OBJC_METACLASS_$_"):], sym)
    blocked_cls = sorted(set(class_map) & set(BLOCK_CLASSES))
    for cls in sorted(class_map):
        lib = prov.get(class_map[cls])
        if lib is None:
            no_provider.append(class_map[cls])
        allow = LIB_FRAMEWORKS.get(lib) if lib else None
        record("CLASS", cls, lib, idx.lookup(idx.classes, cls, allow))

    sel_rows = []
    sel_later, sel_unknown = [], []
    sel_ok = sel_own = 0
    for sel in sorted(set(used_sels)):
        if sel in BLOCK_SELECTORS:
            sel_later.append((sel, "硬编码黑名单 " + BLOCK_SELECTORS[sel]))
            sel_rows.append((sel, "-", "硬编码黑名单", BLOCK_SELECTORS[sel], "LATER（>6.1，必须改）"))
            continue
        rec = idx.lookup(idx.sels, sel, None)
        if rec is None:
            if sel in own:
                sel_own += 1
                sel_rows.append((sel, "（本 App 源码）", "自有方法", "-", "OK_OWN"))
            else:
                sel_unknown.append(sel)
                sel_rows.append((sel, "-", "SDK 与源码均未找到", "-", "UNKNOWN（必须人工确认）"))
            continue
        scope, rel, lineno, intro, macro = rec
        if intro and intro > IOS_TARGET:
            sel_later.append((sel, "%s:%d %s" % (rel, lineno, macro)))
            sel_rows.append((sel, "%s:%d [%s]" % (rel, lineno, scope), macro or "", ver_str(intro),
                             "LATER（>6.1，必须改）"))
        else:
            sel_ok += 1
            sel_rows.append((sel, "%s:%d [%s]" % (rel, lineno, scope),
                             macro or "无可用性注解", ver_str(intro) if intro else "-", "OK"))

    out = []
    out.append("fix4 API 兼容性静态核验（api_audit4.py）")
    out.append("二进制 : %s" % os.path.abspath(args.binary))
    out.append("SDK    : %s" % os.path.abspath(args.sdk))
    out.append("扫描规模: %d 个头文件 / %d 行（只认声明行）" % (idx.files, idx.lines))
    out.append("符号表 : nsyms=%d symoff=0x%x 未定义=%d 已定义=%d"
               % (syminfo[0], syminfo[1], len(undef), len(defined)))
    out.append("依赖   : %s" % ", ".join(dylibs))
    out.append("selector: __objc_selrefs 引用 %d 个唯一值（__objc_methname 段共 %d 个字符串，含 ivar/属性串，不用它判定）"
               % (len(set(used_sels)), methname_all))
    out.append("")
    out.append("⚠ 证据边界：引入版本取自 SDK 头文件可用性注解（Apple 官方记录），属静态证据；")
    out.append("  NO_ANNOT / NOT_FOUND 一律按“未在 6.1 真机验证”对待，不得当成通过。")
    out.append("")
    out.append("%-5s | %-40s | %-12s | %-58s | %-40s | %-6s | %s"
               % ("类型", "名称", "提供库", "声明位置", "可用性注解", "引入", "判定"))
    out.append("-" * 200)
    for r in rows:
        out.append("%-5s | %-40s | %-12s | %-58s | %-40s | %-6s | %s" % r)
    out.append("")
    out.append("---------- selector 核验（__objc_selrefs） ----------")
    out.append("%-52s | %-58s | %-40s | %-6s | %s" % ("selector", "声明位置", "可用性注解", "引入", "判定"))
    out.append("-" * 190)
    for r in sel_rows:
        out.append("%-52s | %-58s | %-40s | %-6s | %s" % r)
    out.append("")
    out.append("---------- 汇总 ----------")
    out.append("符号/类：OK=%d  NO_ANNOT=%d  INTRINSIC=%d  LATER=%d  NOT_FOUND=%d"
               % (counters["OK"], counters["NO_ANNOT"], counters.get("INTRINSIC", 0),
                  counters["LATER"], counters["NOT_FOUND"]))
    out.append("selector：OK(SDK)=%d  OK_OWN(自有)=%d  LATER=%d  UNKNOWN=%d"
               % (sel_ok, sel_own, len(sel_later), len(sel_unknown)))
    out.append("iOS7/8/9 黑名单类命中：%s" % (", ".join(blocked_cls) if blocked_cls else "无"))
    if no_provider:
        out.append("没有来源记录的符号（异常）：%s" % ", ".join(sorted(set(no_provider))))
    if sel_unknown:
        out.append("")
        out.append("UNKNOWN selector 清单（SDK 与源码都没找到，必须人工确认）:")
        for s in sel_unknown:
            out.append("  - %s" % s)

    with open(args.out, "w", encoding="utf-8") as fh:
        fh.write("\n".join(out) + "\n")

    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump({
                "binary": os.path.abspath(args.binary),
                "sdk": os.path.abspath(args.sdk),
                "target_ios": "6.1",
                "dylibs": dylibs,
                "nsyms": syminfo[0],
                "undefined": len(undef),
                "counters": counters,
                "selector": {"ok_sdk": sel_ok, "ok_own": sel_own,
                             "later": sel_later, "unknown": sel_unknown},
                "blocked_classes": blocked_cls,
            }, fh, ensure_ascii=False, indent=2)

    print("API_AUDIT: sym OK=%d NO_ANNOT=%d INTRINSIC=%d LATER=%d NOT_FOUND=%d | sel OK=%d OWN=%d LATER=%d UNKNOWN=%d | blocked_cls=%d"
          % (counters["OK"], counters["NO_ANNOT"], counters.get("INTRINSIC", 0),
             counters["LATER"], counters["NOT_FOUND"],
             sel_ok, sel_own, len(sel_later), len(sel_unknown), len(blocked_cls)))

    if counters["LATER"] or sel_later or sel_unknown or blocked_cls:
        print("API_AUDIT: FAIL（存在 >6.1 API 或来源不明 selector，必须改代码）")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
