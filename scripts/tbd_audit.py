#!/usr/bin/env python3
"""符号来源审计：把最终 Mach-O 的未定义符号逐个对到 SDK .tbd 的导出上。

回答的问题：
  "这个符号到底由哪个系统库提供？依据是哪份 SDK 文件？"
  "_UIApplicationMain 是 UIKit 导出的吗？_CC_SHA256_Init 是 libSystem 导出的吗？"

用法：
  python3 tbd_audit.py --sdk <SDK 路径> --macho <可执行文件> [--out 报告路径]
  python3 tbd_audit.py --sdk <SDK 路径> --symbols-file <每行一个符号> [--out ...]

退出码：0 = 全部符号都能找到唯一来源；1 = 有符号找不到来源；2 = 参数/环境错误。
存在"多库同时导出"时不算失败，但会标 `[MULTI]` 并在摘要里计数（相邻注入/兼容情况）。
"""
import argparse
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mkstub4 import parse_tbd, export_symbols, resolve_tbd_path  # noqa: E402

LIBS = [
    ("libSystem.B",     "usr/lib/libSystem.B.tbd"),
    ("libobjc.A",       "usr/lib/libobjc.A.tbd"),
    ("UIKit",           "System/Library/Frameworks/UIKit.framework/UIKit.tbd"),
    ("Foundation",      "System/Library/Frameworks/Foundation.framework/Foundation.tbd"),
    ("CoreGraphics",    "System/Library/Frameworks/CoreGraphics.framework/CoreGraphics.tbd"),
]


def macho_undefined(path):
    with open(path, "rb") as f:
        data = f.read()
    magic, _, _, _, ncmds, _, _ = struct.unpack_from("<IiiIIII", data, 0)
    if magic != 0xFEEDFACE:
        raise SystemExit("ERR: 不是 32 位 Mach-O: %s" % path)
    off = 28
    symoff = stroff = None
    nsyms = 0
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        if cmd == 0x2:
            symoff, nsyms, stroff, _ = struct.unpack_from("<IIII", data, off + 8)
        off += size
    out = []
    for i in range(nsyms):
        strx, typ, _, _, _ = struct.unpack_from("<IBBhI", data, symoff + 12 * i)
        end = data.index(b"\x00", stroff + strx)
        name = data[stroff + strx:end].decode("utf-8", "replace")
        if (typ & 0x0E) == 0:
            out.append(name)
    return sorted(set(out))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sdk", required=True)
    ap.add_argument("--macho")
    ap.add_argument("--symbols-file")
    ap.add_argument("--out")
    ap.add_argument("--extra-symbols", default=None,
                    help="补登记符号文件（.tbd 缺项）：<symbol> <lib-key>")
    args = ap.parse_args()

    lines = []
    def emit(s=""):
        lines.append(s)

    if args.macho:
        symbols = macho_undefined(args.macho)
        emit("# 来源：%s 的未定义符号（n_type & N_TYPE == N_UNDF）" % os.path.basename(args.macho))
    elif args.symbols_file:
        with open(args.symbols_file) as f:
            symbols = sorted({l.strip() for l in f if l.strip()})
        emit("# 来源：符号清单 %s" % os.path.basename(args.symbols_file))
    else:
        raise SystemExit("ERR: 需要 --macho 或 --symbols-file")

    declared = {}
    if args.extra_symbols and os.path.exists(args.extra_symbols):
        with open(args.extra_symbols, encoding="utf-8") as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                if not line:
                    continue
                parts = line.split()
                if len(parts) >= 2:
                    declared[parts[0]] = parts[1]

    libinfo = {}
    for short, rel in LIBS:
        p = os.path.join(args.sdk, rel)
        if not os.path.exists(p):
            emit("## MISSING TBD %s (%s)" % (rel, short))
            continue
        tbd = parse_tbd(p)
        # 展开 re-exports：libSystem.B 的实现在 libcommonCrypto/libsystem_c 等子库里，
        # Foundation 的实现有一部分在 CoreFoundation 里。只比对本库 tbd 会误判成“找不到”。
        prov = {}
        syms_own = export_symbols(tbd)
        own_name = os.path.basename(rel)
        for sy in syms_own:
            prov[sy] = own_name
        for name in sorted(tbd["reexport_install_names"]):
            sp = resolve_tbd_path(args.sdk, name)
            if not sp:
                continue
            sub = parse_tbd(sp)
            for sy in export_symbols(sub):
                prov.setdefault(sy, os.path.basename(sp))
        libinfo[short] = {
            "path": rel,
            "install_name": tbd["install_name"],
            "platform": tbd["platform"],
            "min_version": tbd["min_version"],
            "current_version": tbd["current_version"],
            "exports": set(prov),
            "prov": prov,
            "reexports": tbd["reexports"],
            "reexport_classes": tbd["reexport_classes"],
            "n_exports": len(tbd["exports"]),
            "n_classes": len(tbd["classes"]),
            "n_expanded": len(prov),
        }

    emit("")
    emit("## 参与审计的 SDK 存根（%s）" % args.sdk)
    emit("%-14s %-14s %-9s %-10s %-11s %-9s %s" % ("库", "platform", "min-ver", "cur-ver", "本库导出", "含转发", "install-name"))
    for short, info in libinfo.items():
        emit("%-14s %-14s %-9s %-10s %-11d %-9d %s" % (
            short, info["platform"] or "-", info["min_version"] or "-",
            info["current_version"] or "-", info["n_exports"],
            info["n_expanded"], info["install_name"]))

    emit("")
    emit("## 总量：未定义符号 %d 个" % len(symbols))
    emit("")
    emit("## 逐个符号的来源")
    emit("%-44s %s" % ("符号", "提供者（.tbd 依据）"))
    missing = []
    multi = 0
    for sym in symbols:
        providers = [s for s, info in libinfo.items() if sym in info["exports"]]
        if not providers:
            # ObjC 类可能只出现在 reexports 里
            base = None
            for pre in ("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_"):
                if sym.startswith(pre):
                    base = sym[len(pre):]
            if base:
                providers = [s for s, info in libinfo.items()
                             if base in info["reexport_classes"]]
        if not providers and sym in declared:
            emit("%-44s [DECLARED:%s]（tbd 缺项，按公开 API 归属手工登记）" % (sym, declared[sym]))
            continue
        if not providers:
            missing.append(sym)
            emit("%-44s [NONE]" % sym)
        else:
            tag = "" if len(providers) == 1 else " [MULTI]"
            if len(providers) > 1:
                multi += 1
            detail = ",".join("%s(%s)" % (pl, libinfo[pl]["prov"].get(sym, "?")) for pl in providers)
            emit("%-44s %s%s" % (sym, detail, tag))

    emit("")
    emit("## 摘要")
    emit("未定义符号总数: %d" % len(symbols))
    emit("唯一来源: %d" % (len(symbols) - len(missing) - multi))
    emit("多库同时导出: %d" % multi)
    emit("找不到来源: %d" % len(missing))
    for m in missing:
        emit("  MISSING %s" % m)

    text = "\n".join(lines) + "\n"
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(text)
        print(text)
        print("WROTE %s" % args.out)
    else:
        print(text)
    return 0 if not missing else 1


if __name__ == "__main__":
    sys.exit(main())
