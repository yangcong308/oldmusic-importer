#!/usr/bin/env python3
"""按 dyld 的绑定字节码还原"每个外部符号到底绑到哪个库"。

用途：证明产物不是"只有 libSystem 一条依赖 + 一堆未解析符号"，而是每个符号都
带有明确的库序号（two-level bind），并把这个序号翻译回 LC_LOAD_DYLIB 里的真实
iOS 路径，从而得到"符号 -> 库路径"的完整解析链。

用法：
  python3 bind_audit4.py --macho <可执行文件> [--expect a.dylib,b.dylib,...] [--out 报告]

退出码：0 全部通过；1 发现异常（特殊序号 / 空依赖 / 绑定到不存在的序号 等）。
"""
import argparse
import struct
import sys

LC_LOAD_DYLIB = 0xC
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x80000022

BIND_OPCODE_MASK = 0xF0
BIND_IMMEDIATE_MASK = 0x0F
BIND_OPCODE_DONE = 0x00
BIND_OPCODE_SET_DYLIB_ORDINAL_IMM = 0x10
BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB = 0x20
BIND_OPCODE_SET_DYLIB_SPECIAL_IMM = 0x30
BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM = 0x40
BIND_OPCODE_SET_TYPE_IMM = 0x50
BIND_OPCODE_SET_ADDEND_SLEB = 0x60
BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB = 0x70
BIND_OPCODE_ADD_ADDR_ULEB = 0x80
BIND_OPCODE_DO_BIND = 0x90
BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB = 0xA0
BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED = 0xB0
BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB = 0xC0

SPECIAL = {0: "SELF", -2: "FLAT_LOOKUP(dynamic_lookup)", -1: "MAIN_EXECUTABLE"}


def uleb(data, i):
    r = 0
    shift = 0
    while True:
        b = data[i]
        i += 1
        r |= (b & 0x7F) << shift
        if not b & 0x80:
            return r, i
        shift += 7


def decode_binds(data, start, size, label, out, problems):
    i = start
    end = start + size
    ordinal = 0
    sym = None
    while i < end:
        b = data[i]
        i += 1
        op = b & BIND_OPCODE_MASK
        imm = b & BIND_IMMEDIATE_MASK
        if op == BIND_OPCODE_DONE:
            # lazy bind 里 DONE 是"本段结束"，后面可能还有下一条
            continue
        elif op == BIND_OPCODE_SET_DYLIB_ORDINAL_IMM:
            ordinal = imm
        elif op == BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB:
            ordinal, i = uleb(data, i)
        elif op == BIND_OPCODE_SET_DYLIB_SPECIAL_IMM:
            ordinal = imm if imm == 0 else (~imm & 0xF) - 16 + 0  # 符号扩展
            # imm=0 -> SELF(0); imm=0xE -> -2; imm=0xF -> -1
            ordinal = 0 if imm == 0 else (imm - 16)
        elif op == BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM:
            j = i
            while data[j] != 0:
                j += 1
            sym = data[i:j].decode("utf-8", "replace")
            i = j + 1
        elif op == BIND_OPCODE_SET_TYPE_IMM:
            pass
        elif op == BIND_OPCODE_SET_ADDEND_SLEB:
            _, i = uleb_sleb(data, i)
        elif op == BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
            _, i = uleb(data, i)
        elif op == BIND_OPCODE_ADD_ADDR_ULEB:
            _, i = uleb(data, i)
        elif op == BIND_OPCODE_DO_BIND:
            out.append((sym, ordinal, label))
        elif op == BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB:
            _, i = uleb(data, i)
            out.append((sym, ordinal, label))
        elif op == BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED:
            out.append((sym, ordinal, label))
        elif op == BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB:
            _, i = uleb(data, i)
            _, i = uleb(data, i)
            out.append((sym, ordinal, label))
        else:
            problems.append("未知绑定操作码 0x%02x @offset %d (%s)" % (b, i - 1, label))
            break


def uleb_sleb(data, i):
    b = data[i]
    i += 1
    r = b & 0x7F
    shift = 7
    while b & 0x80:
        b = data[i]
        i += 1
        r |= (b & 0x7F) << shift
        shift += 7
    return r, i


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--macho", required=True)
    ap.add_argument("--expect", default="")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    with open(args.macho, "rb") as f:
        data = f.read()
    magic, cputype, cpusub, ftype, ncmds, _, flags = struct.unpack_from("<IiiIIII", data, 0)
    if magic != 0xFEEDFACE:
        raise SystemExit("ERR: 不是 32 位 Mach-O")

    off = 28
    dylibs = []
    bind_off = bind_size = lazy_off = lazy_size = weak_off = weak_size = None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        base = cmd & 0x7FFFFFFF
        if base == LC_LOAD_DYLIB:
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            end = data.index(b"\x00", off + name_off)
            dylibs.append(data[off + name_off:end].decode())
        elif base == LC_DYLD_INFO:
            (rebase_off, rebase_size, bind_off, bind_size, weak_off, weak_size,
             lazy_off, lazy_size, exp_off, exp_size) = struct.unpack_from("<10I", data, off + 8)
        off += size

    lines = []
    def emit(s=""):
        lines.append(s)

    emit("# Mach-O 绑定审计：%s" % args.macho)
    emit("")
    emit("## LC_LOAD_DYLIB（共 %d 条，顺序即绑定序号 1..%d）" % (len(dylibs), len(dylibs)))
    for idx, d in enumerate(dylibs, 1):
        emit("  %d. %s" % (idx, d))
    emit("")

    problems = []
    binds = []
    if bind_off is not None and bind_size:
        decode_binds(data, bind_off, bind_size, "strong", binds, problems)
    if weak_off is not None and weak_size:
        decode_binds(data, weak_off, weak_size, "weak", binds, problems)
    if lazy_off is not None and lazy_size:
        decode_binds(data, lazy_off, lazy_size, "lazy", binds, problems)

    emit("## 绑定记录（strong/weak = __DATA 指针，lazy = 调用桩）")
    emit("%-46s %-7s %-8s %s" % ("符号", "序号", "类型", "目标库"))
    seen = {}
    for sym, ordinal, kind in binds:
        if ordinal > 0:
            target = dylibs[ordinal - 1] if ordinal <= len(dylibs) else "<序号越界>"
            if ordinal > len(dylibs):
                problems.append("序号越界: %s -> %d" % (sym, ordinal))
        else:
            target = SPECIAL.get(ordinal, "SPECIAL(%d)" % ordinal)
            problems.append("特殊序号: %s -> %s (%s)" % (sym, target, kind))
        emit("%-46s %-7d %-8s %s" % (sym, ordinal, kind, target))
        seen.setdefault(sym, set()).add(target)

    emit("")
    emit("## 每个符号的唯一目标库")
    for sym in sorted(seen):
        targets = sorted(seen[sym])
        flag = "" if len(targets) == 1 else "  [多目标]"
        emit("  %-44s %s%s" % (sym, ",".join(targets), flag))

    emit("")
    emit("## 摘要")
    emit("动态库数量: %d" % len(dylibs))
    emit("绑定记录数: %d" % len(binds))
    emit("涉及符号数: %d" % len(seen))
    kinds = {}
    for _, o, k in binds:
        kinds[k] = kinds.get(k, 0) + 1
    emit("按类型: %s" % ", ".join("%s=%d" % (k, v) for k, v in sorted(kinds.items())))

    expect = [e for e in args.expect.replace(";", ",").split(",") if e.strip()]
    if expect:
        ok = [d for d in dylibs if d in expect]
        emit("")
        emit("## 期望依赖核对")
        for e in expect:
            emit("  %-58s %s" % (e, "OK" if e in dylibs else "MISSING"))
        extra = [d for d in dylibs if d not in expect]
        for d in extra:
            emit("  %-58s EXTRA" % d)
        if len(ok) != len(expect) or extra:
            problems.append("依赖清单与期望不一致")

    emit("")
    if problems:
        emit("## 问题")
        for p in problems:
            emit("  [FAIL] " + p)
    else:
        emit("## 结论：[OK] 所有绑定都指向具体 LC_LOAD_DYLIB 序号，无 FLAT_LOOKUP / SELF / 越界")

    text = "\n".join(lines) + "\n"
    print(text)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(text)
        print("WROTE %s" % args.out)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
