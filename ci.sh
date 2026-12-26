#!/bin/bash
# GitHub Actions：编 armv7 / 部署目标 iOS 6.1 的 oldmusicimport，并打成 deb
# 已验证能链接成功的组合：clang + SDK 9.3 的 .tbd + compat.h（替掉被丢弃的 strcmp）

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
say "SDK = $SDK"

# 老 SDK 缺 liblaunch 存根，补一个空的
LAUNCH="$SDK/usr/lib/system/liblaunch.dylib"
if [ ! -e "$LAUNCH" ]; then
  mkdir -p "$SDK/usr/lib/system" 2>/dev/null
  cat > "$LAUNCH" <<'TBD'
--- !tapi-tbd-v2
archs:           [ armv7 ]
uuids:           [ 'armv7: 00000000-0000-0000-0000-000000000000' ]
platform:        ios
install-name:    '/usr/lib/system/liblaunch.dylib'
current-version: 1
compatibility-version: 1
exports:
  - archs:           [ armv7 ]
    symbols:         [ ]
...
TBD
  say "已补 liblaunch 空存根"
fi

CLANG="$(command -v clang || xcrun --find clang)"
say "clang: $($CLANG --version | head -1)"

OUT="$PWD/oldmusicimport"
COMMON="-isysroot $SDK -fno-stack-protector -O2 -include $PWD/compat.h"

check() {  # $1=标签
  if [ -f "$OUT" ] && python3 machoinfo.py "$OUT" >> "$LOG" 2>&1; then
    say "[$1] 成功：32-bit ARM Mach-O / iOS"
    return 0
  fi
  say "[$1] 未产出合格二进制"
  return 1
}

OK=0
say "--- 尝试 A：纯 C + SDK 库 ---"
rm -f "$OUT"
"$CLANG" -arch armv7 -miphoneos-version-min=6.1 $COMMON main_c.c -lsqlite3 -lobjc -o "$OUT" 2>&1 | grep -v "built for iOS Simulator" >> "$LOG"
check "A" && OK=1

if [ "$OK" = 0 ]; then
  say "--- 尝试 B：纯 C + target triple ---"
  rm -f "$OUT"
  "$CLANG" -target armv7-apple-ios6.1.0 $COMMON main_c.c -lsqlite3 -lobjc -o "$OUT" 2>&1 | grep -v "built for iOS Simulator" >> "$LOG"
  check "B" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- 尝试 C：纯 C + 手写存根 ---"
  rm -f "$OUT"
  "$CLANG" -arch armv7 -miphoneos-version-min=6.1 $COMMON main_c.c \
    stubs/libSystem.B.dylib.tbd stubs/libobjc.A.dylib.tbd stubs/libsqlite3.dylib.tbd \
    -o "$OUT" >> "$LOG" 2>&1
  check "C" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- 尝试 D：Foundation 版 ---"
  rm -f "$OUT"
  "$CLANG" -arch armv7 -miphoneos-version-min=6.1 $COMMON -fno-objc-arc main.m -framework Foundation -lsqlite3 -o "$OUT" 2>&1 | grep -v "built for iOS Simulator" >> "$LOG"
  check "D" && OK=1
fi

[ "$OK" = 1 ] || fail compile

say "产物信息："
python3 machoinfo.py "$OUT" >> "$LOG" 2>&1
python3 machoinfo.py "$OUT" > dist/binary-info.txt 2>&1
ls -l "$OUT" >> "$LOG" 2>&1

say "打包 deb"
python3 makedeb.py oldmusicimport dist/oldmusicimport.deb >> "$LOG" 2>&1 || fail package

python3 - <<'PY' > dist/oldmusicimport.deb.sha256
import hashlib
print(hashlib.sha256(open('dist/oldmusicimport.deb','rb').read()).hexdigest())
PY
python3 - <<'PY'
import base64
open('dist/oldmusicimport.deb.b64','w').write(base64.b64encode(open('dist/oldmusicimport.deb','rb').read()).decode())
PY

SIZE=$(python3 -c "import os;print(os.path.getsize('dist/oldmusicimport.deb'))")
say "deb 大小 = $SIZE 字节"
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
