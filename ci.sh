#!/bin/bash
# GitHub Actions (ubuntu runner)：用 clang + ld64.lld 交叉编 armv7 / iOS 6.1 的 oldmusicimport
# 链接只依赖 stubs/ 里手写的 3 个符号存根，不碰苹果 SDK 的 .tbd

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
echo "RUNNING $(date -u +%H:%M:%S)" > dist/status.txt

say() { echo "=== $*" >> "$LOG"; echo "$*" >&2; }
exec_tail() { tail -c 24000 "$LOG" > dist/build.log 2>/dev/null || cp "$LOG" dist/build.log; }
fail() { say "失败：$1"; echo "FAIL: $1" > dist/status.txt; exec_tail; exit 1; }

# ---------- 1. 找 SDK（只用它的头文件） ----------
SDK=""
for cand in iPhoneOS6.1.sdk iPhoneOS7.1.sdk iPhoneOS8.4.sdk iPhoneOS9.3.sdk iPhoneOS10.3.sdk; do
  if [ -d "sdks/$cand" ]; then SDK="$PWD/sdks/$cand"; break; fi
done
[ -n "$SDK" ] || { ls sdks >> "$LOG" 2>&1; fail no-sdk; }
say "SDK(headers) = $SDK"

# ---------- 2. 工具链 ----------
CLANG="$(command -v clang || true)"
[ -n "$CLANG" ] || fail no-clang
say "clang: $CLANG"
"$CLANG" --version >> "$LOG" 2>&1

LD64="$(command -v ld64.lld || true)"
if [ -z "$LD64" ]; then
  say "缺 ld64.lld，尝试安装"
  (sudo apt-get install -y lld >> "$LOG" 2>&1) || say "apt 安装 lld 失败"
  LD64="$(command -v ld64.lld || true)"
fi
if [ -n "$LD64" ]; then say "ld64.lld: $LD64"; else say "ld64.lld: 不可用"; fi

# ---------- 3. 编译 ----------
STUBS="$PWD/stubs/libSystem.B.dylib.tbd $PWD/stubs/libobjc.A.dylib.tbd $PWD/stubs/libsqlite3.dylib.tbd"
COMMON="-isysroot $SDK -fno-stack-protector -O2 -Wall -include $PWD/compat.h main_c.c"
OUT="$PWD/oldmusicimport"

try() {   # $1=标签  $2..=参数
  local tag="$1"; shift
  say "[$tag] $*"
  rm -f "$OUT"
  if "$@" >> "$LOG" 2>&1 && [ -f "$OUT" ]; then
    if python3 machoinfo.py "$OUT" >> "$LOG" 2>&1; then
      say "[$tag] 成功：32-bit ARM Mach-O / iOS"
      return 0
    fi
    say "[$tag] 产物不合格"
  else
    say "[$tag] 失败"
  fi
  return 1
}

OK=0
if [ -n "$LD64" ]; then
  # shellcheck disable=SC2086
  try "lld+stubs+target" "$CLANG" -target armv7-apple-ios6.1.0 -fuse-ld=lld $COMMON $STUBS -o "$OUT" && OK=1
  if [ "$OK" = 0 ]; then
    try "lld+stubs+minflag" "$CLANG" -arch armv7 -miphoneos-version-min=6.1 -fuse-ld=lld $COMMON $STUBS -o "$OUT" && OK=1
  fi
  if [ "$OK" = 0 ]; then
    try "lld+stubs+nostart" "$CLANG" -target armv7-apple-ios6.1.0 -fuse-ld=lld -nostartfiles -Wl,-e,_main $COMMON $STUBS -o "$OUT" && OK=1
  fi
  if [ "$OK" = 0 ]; then
    try "lld+SDKlibs" "$CLANG" -target armv7-apple-ios6.1.0 -fuse-ld=lld $COMMON -lsqlite3 -lobjc -o "$OUT" && OK=1
  fi
fi

[ "$OK" = 1 ] || fail compile

# ---------- 4. 证据 + 打包 ----------
say "产物信息："
python3 machoinfo.py "$OUT" >> "$LOG" 2>&1
python3 machoinfo.py "$OUT" > dist/binary-info.txt 2>&1
ls -l "$OUT" >> "$LOG" 2>&1

say "打包 deb"
python3 makedeb.py oldmusicimport dist/oldmusicimport.deb >> "$LOG" 2>&1 || fail package

SIZE=$(stat -c%s dist/oldmusicimport.deb)
say "deb 大小 = $SIZE 字节"
sha256sum dist/oldmusicimport.deb | awk '{print $1}' > dist/oldmusicimport.deb.sha256
base64 -w0 dist/oldmusicimport.deb > dist/oldmusicimport.deb.b64

{
  echo "OK"
  echo "commit=$GITHUB_SHA"
  echo "deb_bytes=$SIZE"
  echo "sha256=$(cat dist/oldmusicimport.deb.sha256)"
  echo "sdk=$(basename "$SDK")"
  echo "finished=$(date -u +%H:%M:%S)"
} > dist/status.txt

exec_tail
say "完成"
