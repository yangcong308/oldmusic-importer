#!/usr/bin/env python3
"""极简 .deb 打包器（不依赖 dpkg-deb，macOS runner 也能跑）。

用法: python3 makedeb.py <可执行文件名> <输出.deb>
目录结构: 本目录下的同名的可执行文件会被装到 /usr/bin/<名字>
"""
import io
import os
import sys
import tarfile
import time

VERSION = "1.0"
PKG = "com.oldmusic.importer"


def tar_gz(fill):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as t:
        fill(t)
    return buf.getvalue()


def add_bytes(t, name, data, mode=0o644):
    ti = tarfile.TarInfo(name)
    ti.size = len(data)
    ti.mode = mode
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    ti.mtime = int(time.time())
    t.addfile(ti, io.BytesIO(data))


def add_file(t, name, path, mode=0o644):
    with open(path, "rb") as f:
        add_bytes(t, name, f.read(), mode)


def ar(path, members):
    with open(path, "wb") as f:
        f.write(b"!<arch>\n")
        for name, data in members:
            hdr = "%-16s%-12s%-6s%-6s%-8s%-10s`\n" % (
                name, int(time.time()), 0, 0, "100644", len(data))
            f.write(hdr.encode())
            f.write(data)
            if len(data) % 2:
                f.write(b"\n")


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    exe, out = sys.argv[1], sys.argv[2]

    control = (
        "Package: %s\n"
        "Name: OldMusic Importer\n"
        "Version: %s\n"
        "Architecture: iphoneos-arm\n"
        "Description: MP3 to native Music app (iOS 6 armv7) via private MediaLibrary\n"
        "Maintainer: yangcong308\n"
        "Author: yangcong308\n"
        "Section: Utilities\n"
        "Depends: firmware (>= 6.0)\n"
        "Priority: optional\n" % (PKG, VERSION)
    ).encode()

    data = tar_gz(lambda t: (
        add_bytes(t, "./", b"", 0o755),
        add_bytes(t, "./usr/", b"", 0o755),
        add_bytes(t, "./usr/bin/", b"", 0o755),
        add_file(t, "./usr/bin/" + exe, exe, 0o755),
    ))

    ctrl = tar_gz(lambda t: (
        add_bytes(t, "./", b"", 0o755),
        add_bytes(t, "./control", control, 0o644),
    ))

    ar(out, [("debian-binary", b"2.0\n"), ("control.tar.gz", ctrl), ("data.tar.gz", data)])
    print("wrote %s (%d bytes)" % (out, os.path.getsize(out)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
