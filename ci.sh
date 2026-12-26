#!/bin/bash
# ubuntu runner：clang 交叉编 armv7 / iOS 6.1。
# 链接器依次试 ld64.lld（lld-14，已移除 32 位）、ld64.lld-13（仍支持 armv7）。

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
echo "RUNNING $(date -u +%H:%M:%S)" > dist/status.txt

say() { echo "=== $*" >> "$LOG"; echo "$*" >&2; }
exec_tail() { tail -c 24000 "$LOG" > dist/build.log 2>/dev/null || cp "$LOG" dist/build.log; }
fail() { say "失败：$1"; echo "FAIL: $1" > dist/status.txt; exec_tail; exit 1; }

SDK=""
for cand in iPhoneOS6.1.sdk iPhoneOS7.1.sdk iPhoneOS8.4.sdk iPhoneOS9.3.sdk iPhoneOS10.3.sdk; do
  if [ -d "sdks/$cand" ]; then SDK="$PWD/sdks/$cand"; break; fi
done
[ -n "$SDK" ] || { ls sdks >> "$LOG" 2>&1; fail no-sdk; }
say "SDK(headers) = $SDK"

CLANG="$(command -v clang || true)"
[ -n "$CLANG" ] || fail no-clang
say "clang: $($CLANG --version | head -1)"

# 准备备选链接器
if ! command -v ld64.lld-13 >/dev/null 2>&1; then
  say "安装 lld-13"
  (sudo apt-get install -y lld-13 >> "$LOG" 2>&1) || say "lld-13 安装失败"
fi
for L in /usr/bin/ld64.lld-13 /usr/bin/ld64.lld-12 /usr/bin/ld64.lld /usr/bin/ld64.lld-11; do
  [ -x "$L" ] && say "可用链接器: $L"
done

STUBS="$PWD/stubs/libSystem.B.dylib.tbd $PWD/stubs/libobjc.A.dylib.tbd $PWD/stubs/libsqlite3.dylib.tbd"
COMMON="-isysroot $SDK -fno-stack-protector -O2 -Wall -include $PWD/compat.h main_c.c"
OUT="$PWD/oldmusicimport"

attempt() {  # $1=标签 $2=链接器 $3=额外参数
  local tag="$1" ld="$2" extra="$3"
  say "[$tag] ld=$ld extra=$extra"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  if "$CLANG" -target armv7-apple-ios6.1.0 -fuse-ld="$ld" $extra $COMMON $STUBS -o "$OUT" >> "$LOG" 2>&1 \
     || "$CLANG" -target armv7-apple-ios6.1.0 -fuse-ld="$ld" $extra $COMMON -lsqlite3 -lobjc -o "$OUT" >> "$LOG" 2>&1; then
    if [ -f "$OUT" ] && python3 machoinfo.py "$OUT" >> "$LOG" 2>&1; then
      say "[$tag] 成功"
      return 0
    fi
  fi
  say "[$tag] 失败"
  return 1
}

OK=0
for L in /usr/bin/ld64.lld-13 /usr/bin/ld64.lld-12 /usr/bin/ld64.lld-11 /usr/bin/ld64.lld; do
  [ -x "$L" ] || continue
  if attempt "stubs" "$L" ""; then OK=1; break; fi
done

[ "$OK" = 1 ] || fail compile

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
