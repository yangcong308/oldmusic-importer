#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OldMusic Importer 4 打包器（fix4）

与 fix3 的 makedeb_app.py 的关系：
  - 沿用已验证的归档构造（目录一律 DIRTYPE，绝不写 './'）与固定时间戳；
  - 但 fix4 是**独立并存**版本：/Applications/OldMusicImporter4.app、
    com.oldmusic.importer4、可执行名 oldmusicimport4，且不再安装 /usr/bin 入口；
  - postinst 只做可观测的图标刷新：有 uicache 就调（不带 -a），随后检查
    com.apple.mobile.installation.plist 是否已登记，输出到 /var/root 日志，
    **不 killall SpringBoard**。

用法：makedeb4.py <可执行文件> <产物deb路径> [--force]
"""
import gzip
import hashlib
import io
import os
import plistlib
import struct
import sys
import tarfile

PKG = "com.oldmusic.importer4"
PKG_NAME = "OldMusic Importer 4"
VERSION = "1.0-fix4"
ARCH = "iphoneos-arm"
EXE = "oldmusicimport4"
APP_DIR = "OldMusicImporter4.app"
APP_PREFIX = "./Applications/" + APP_DIR
MTIME = 1798243200

SRC_PLIST = os.path.join("pkg4", "Info.plist")
SRC_ICONS = os.path.join("pkg4", "icons")

ICON_FILES = [
    ("Icon.png", 57),
    ("Icon@2x.png", 114),
    ("Icon-Small.png", 29),
    ("Icon-Small@2x.png", 58),
    ("Icon-72.png", 72),
    ("Icon-72@2x.png", 144),
]

POSTINST = """#!/bin/sh
# OldMusic Importer 4 postinst (iOS 6.1.3)
# 只做可观测的图标刷新，不强杀 SpringBoard：
#   1) 有 /usr/bin/uicache 就调用（增量，不加 -a）
#   2) 检查 installation.plist 是否已登记本 app
#   3) 结果写入 /var/root/oldmusic4-postinst.log，交给用户决定是否重启设备
LOG=/var/root/oldmusic4-postinst.log
{
    echo "==== $(date) OldMusic Importer 4 postinst ===="
    if [ -x /usr/bin/uicache ]; then
        echo "uicache: 存在，尝试增量刷新"
        /usr/bin/uicache
        echo "uicache rc=$?"
    else
        echo "uicache: 不存在，跳过"
    fi
    PL=/var/mobile/Library/Caches/com.apple.mobile.installation.plist
    if [ -f "$PL" ]; then
        if grep -q com.oldmusic.importer4 "$PL" 2>/dev/null; then
            echo "installation.plist: 已包含 com.oldmusic.importer4"
        else
            echo "installation.plist: 暂未包含 com.oldmusic.importer4（如图标未出现，重启设备后由 SpringBoard 重建缓存）"
        fi
    else
        echo "installation.plist: 不存在或不可读"
    fi
    echo "未执行 killall SpringBoard（按交付要求）"
} >> "$LOG" 2>&1
exit 0
""".encode("utf-8")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def tar_gz(fill):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as t:
        fill(t)
    out = io.BytesIO()
    with gzip.GzipFile(fileobj=out, mode="wb", compresslevel=9, mtime=0) as gz:
        gz.write(raw.getvalue())
    return out.getvalue()


def add_bytes(t, name, data, mode=0o644):
    ti = tarfile.TarInfo(name)
    ti.size = len(data)
    ti.mode = mode
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    ti.mtime = MTIME
    t.addfile(ti, io.BytesIO(data))


def add_dir(t, name, mode=0o755):
    ti = tarfile.TarInfo(name)
    ti.type = tarfile.DIRTYPE
    ti.mode = mode
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    ti.mtime = MTIME
    t.addfile(ti)


def add_file(t, name, path, mode=0o644):
    with open(path, "rb") as f:
        add_bytes(t, name, f.read(), mode)


def ar_write(path, members):
    with open(path, "wb") as f:
        f.write(b"!<arch>\n")
        for name, data in members:
            hdr = "%-16s%-12s%-6s%-6s%-8s%-10s`\n" % (name, MTIME, 0, 0, "100644", len(data))
            f.write(hdr.encode())
            f.write(data)
            if len(data) % 2:
                f.write(b"\n")


def ar_read(blob):
    if not blob.startswith(b"!<arch>\n"):
        raise ValueError("不是 ar 归档")
    pos, members = 8, []
    while pos + 60 <= len(blob):
        hdr = blob[pos:pos + 60]
        if hdr[58:60] != b"`\n":
            raise ValueError("ar 头结束符异常")
        name = hdr[0:16].decode().strip()
        size = int(hdr[48:58].decode().strip())
        members.append((name, blob[pos + 60:pos + 60 + size]))
        pos += 60 + size + (size & 1)
    return members


def check_macho(path, errs):
    head = open(path, "rb").read(32)
    if len(head) < 28:
        errs.append("文件过短")
        return
    magic = struct.unpack("<I", head[0:4])[0]
    if magic != 0xFEEDFACE:
        errs.append("magic=0x%08x 不是 0xfeedface" % magic)
        return
    cputype = struct.unpack("<i", head[4:8])[0]
    cpusub = struct.unpack("<i", head[8:12])[0]
    ftype = struct.unpack("<I", head[12:16])[0]
    if cputype != 12:
        errs.append("cputype=%d 不是 ARM" % cputype)
    if (cpusub & 0x00FFFFFF) != 9:
        errs.append("cpusubtype=%d 不是 armv7" % cpusub)
    if ftype != 2:
        errs.append("filetype=%d 不是 MH_EXECUTE" % ftype)


def verify(deb_path, exe_sha, exe_size):
    checks, errs = [], []

    def ok(cond, label, detail=""):
        checks.append((bool(cond), label, detail))
        if not cond:
            errs.append("%s %s" % (label, detail))
        return cond

    blob = open(deb_path, "rb").read()
    members = ar_read(blob)
    names = [n for n, _ in members]
    ok(names == ["debian-binary", "control.tar.gz", "data.tar.gz"], "ar 成员顺序", str(names))
    ok(dict(members).get("debian-binary") == b"2.0\n", "debian-binary 内容")

    ctl = tarfile.open(fileobj=io.BytesIO(dict(members)["control.tar.gz"]))
    ctl_names = [m.name for m in ctl.getmembers()]
    ok("./control" in ctl_names, "control.tar 含 ./control", str(ctl_names))
    ok("./postinst" in ctl_names, "control.tar 含 ./postinst", str(ctl_names))
    ctl_txt = ctl.extractfile("./control").read().decode()
    ok("Package: %s" % PKG in ctl_txt, "control 包名")
    ok("Version: %s" % VERSION in ctl_txt, "control 版本")
    ok("Architecture: %s" % ARCH in ctl_txt, "control 架构")
    ok("iphoneos-arm" in ctl_txt, "control 架构值")
    post = [m for m in ctl.getmembers() if m.name == "./postinst"][0]
    ok((post.mode & 0o111) != 0, "postinst 可执行位", oct(post.mode))
    post_txt = ctl.extractfile("./postinst").read().decode()
    ok("killall SpringBoard" not in post_txt.replace("未执行 killall SpringBoard", ""),
       "postinst 不含 killall SpringBoard 动作")
    ok("com.oldmusic.importer4" in post_txt, "postinst 检查本 app 的 bundle id")

    data = tarfile.open(fileobj=io.BytesIO(dict(members)["data.tar.gz"]))
    allm = data.getmembers()
    raw = [m.name for m in allm]
    dm = {m.name.rstrip("/"): m for m in allm}
    ok("./" not in raw and "." not in raw, "data.tar 无 './' 根条目", str([n for n in raw if n.strip("./") == ""]))
    ok(dm.get("./Applications") is not None and dm["./Applications"].isdir(), "./Applications 为目录")
    ok(dm.get(APP_PREFIX) is not None and dm[APP_PREFIX].isdir(), "%s 为目录" % APP_DIR)
    ok(APP_PREFIX + "/" + EXE in dm, "app 内含 %s" % EXE)
    ok("./usr/bin/" + EXE not in dm, "不安装 /usr/bin 入口（与 fix3 隔离）")
    ok("./usr" not in dm, "不创建 ./usr（与 fix3 隔离）")
    ok(len([n for n in raw if n.startswith("./Applications/OldMusicImporter.app")]) == 0,
       "不含 fix3 的 app 路径")

    if APP_PREFIX + "/" + EXE in dm:
        got = hashlib.sha256(data.extractfile(APP_PREFIX + "/" + EXE).read()).hexdigest()
        ok(got == exe_sha, "app 内可执行 SHA256 与构建产物一致", got[:16])
        ok(dm[APP_PREFIX + "/" + EXE].size == exe_size, "app 内可执行字节数", str(dm[APP_PREFIX + "/" + EXE].size))
        ok((dm[APP_PREFIX + "/" + EXE].mode & 0o777) == 0o755, "app 内可执行权限 0755",
           oct(dm[APP_PREFIX + "/" + EXE].mode))

    pl_path = APP_PREFIX + "/Info.plist"
    ok(pl_path in dm, "app 内 Info.plist")
    if pl_path in dm:
        pl = plistlib.loads(data.extractfile(pl_path).read())
        ok(pl.get("CFBundleExecutable") == EXE, "Info.plist CFBundleExecutable", str(pl.get("CFBundleExecutable")))
        ok(pl.get("CFBundleIdentifier") == PKG, "Info.plist CFBundleIdentifier", str(pl.get("CFBundleIdentifier")))
        ok(pl.get("CFBundlePackageType") == "APPL", "Info.plist PackageType")
        ok(bool(pl.get("LSRequiresIPhoneOS")), "Info.plist LSRequiresIPhoneOS")
        ok(pl.get("MinimumOSVersion") == "6.0", "Info.plist MinimumOSVersion=6.0")
        icf = pl.get("CFBundleIconFiles") or []
        ok(len(icf) == 6, "Info.plist 图标条目 6 个", str(icf))
        ok(pl.get("UIPrerenderedIcon") is True, "Info.plist UIPrerenderedIcon=true（不叠加 iOS6 高光）")

    for name, size in ICON_FILES:
        p = APP_PREFIX + "/" + name
        if p not in dm:
            ok(False, "app 内含图标 %s" % name)
            continue
        raw_png = data.extractfile(p).read()
        ok(raw_png[:8] == b"\x89PNG\r\n\x1a\n", "图标 %s 是 PNG" % name)
        try:
            from PIL import Image
            im = Image.open(io.BytesIO(raw_png))
            ok(im.size == (size, size), "图标 %s 尺寸 %dx%d" % (name, size, size), str(im.size))
            ok(im.mode == "RGB", "图标 %s 无 alpha（RGB）" % name, im.mode)
        except Exception as e:
            ok(False, "图标 %s 可读" % name, str(e))

    return checks, errs, blob


def main():
    argv = sys.argv[1:]
    force = "--force" in argv
    pos = [a for a in argv if not a.startswith("--")]
    if len(pos) < 2:
        print("用法: makedeb4.py <可执行文件> <产物deb> [--force]")
        return 2
    src_exe, out_deb = pos[0], pos[1]
    errs = []

    print("=== OldMusic Importer 4 打包 ===")
    print("版本   : %s" % VERSION)
    print("包名   : %s" % PKG)
    print("产物   : %s" % out_deb)

    if not os.path.isfile(src_exe):
        errs.append("可执行文件不存在: %s" % src_exe)
    else:
        print("可执行 : %s  %d bytes" % (src_exe, os.path.getsize(src_exe)))
        print("SHA256 : %s" % sha256_file(src_exe))
        check_macho(src_exe, errs)

    if not os.path.isfile(SRC_PLIST):
        errs.append("Info.plist 不存在: %s" % SRC_PLIST)
    for name, _ in ICON_FILES:
        if not os.path.isfile(os.path.join(SRC_ICONS, name)):
            errs.append("图标缺失: %s" % name)

    if os.path.exists(out_deb) and not force:
        errs.append("目标已存在，拒绝覆盖（加 --force 明确覆盖）: %s" % out_deb)

    if errs:
        print("\n[输入检查失败]")
        for e in errs:
            print("  - " + e)
        return 3

    exe_sha = sha256_file(src_exe)
    exe_size = os.path.getsize(src_exe)

    control_txt = (
        "Package: %s\n"
        "Name: %s\n"
        "Version: %s\n"
        "Architecture: %s\n"
        "Description: iOS 6 armv7 图形界面版音乐导入工具（复制+校验+记录；不写系统音乐库）\n"
        "Maintainer: yangcong308\n"
        "Author: yangcong308\n"
        "Section: Utilities\n"
        "Depends: firmware (>= 6.0)\n"
        "Priority: optional\n"
    ) % (PKG, PKG_NAME, VERSION, ARCH)

    def fill_control(t):
        add_bytes(t, "./control", control_txt.encode(), 0o644)
        add_bytes(t, "./postinst", POSTINST, 0o755)

    def fill_data(t):
        add_dir(t, "./Applications", 0o755)
        add_dir(t, APP_PREFIX + "/", 0o755)
        add_file(t, APP_PREFIX + "/" + EXE, src_exe, 0o755)
        add_file(t, APP_PREFIX + "/Info.plist", SRC_PLIST, 0o644)
        for name, _ in ICON_FILES:
            add_file(t, APP_PREFIX + "/" + name, os.path.join(SRC_ICONS, name), 0o644)

    out_dir = os.path.dirname(out_deb)
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    ar_write(out_deb, [
        ("debian-binary", b"2.0\n"),
        ("control.tar.gz", tar_gz(fill_control)),
        ("data.tar.gz", tar_gz(fill_data)),
    ])

    checks, verrs, blob = verify(out_deb, exe_sha, exe_size)

    print("\n=== data.tar 条目 ===")
    data_blob = dict(ar_read(blob))["data.tar.gz"]
    for m in tarfile.open(fileobj=io.BytesIO(data_blob)).getmembers():
        print("  %-4s %-4s %8d  %s" % ("DIR" if m.isdir() else "REG", oct(m.mode)[-3:], m.size, m.name))

    print("\n=== 自检 ===")
    passed = 0
    for cond, label, detail in checks:
        if cond:
            passed += 1
            print("  [OK]   %s" % label)
        else:
            print("  [FAIL] %s  %s" % (label, detail))
    print("\n%d/%d 项通过" % (passed, len(checks)))
    print("\nDEB 大小 : %d bytes" % len(blob))
    print("DEB SHA256: %s" % hashlib.sha256(blob).hexdigest())

    if verrs:
        print("\nRESULT: FAIL")
        return 4
    print("\nRESULT: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
