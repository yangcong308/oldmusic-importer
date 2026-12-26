#!/bin/bash
# Ubuntu：clang 交叉编目标文件 → cctools-port ld64 链接 armv7 Mach-O → 打 deb
# trigger: cctools-port 路线 retry-2（平台版本 + syslibroot/-L）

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
  [ -d "sdks/$cand" ] && { SDK="$PWD/sdks/$cand"; break; }
done
[ -n "$SDK" ] || { ls sdks >> "$LOG" 2>&1; fail no-sdk; }
say "SDK = $SDK"

LD=""
for cand in ct/install/bin/arm-apple-darwin-ld ct/install/bin/ld ct/install/bin/arm-apple-darwin-ld64; do
  [ -x "$cand" ] && { LD="$PWD/$cand"; break; }
done
[ -n "$LD" ] || LD="$(find "$PWD/ct" -type f -name 'arm-apple-darwin*-ld*' -perm -u+x 2>/dev/null | head -1)"
[ -n "$LD" ] || { find "$PWD/ct/install" -maxdepth 3 >> "$LOG" 2>&1; fail no-ld64; }
say "LD = $LD"; "$LD" -v >> "$LOG" 2>&1

CLANG="$(command -v clang)"
say "clang: $($CLANG --version | head -1)"

OBJ="$PWD/main.o"; OUT="$PWD/oldmusicimport"
rm -f "$OBJ" "$OUT"

say "--- 编译目标文件（-target 隐含 arch，不再传 -arch 给 clang）---"
"$CLANG" -target armv7-apple-ios6.1.0 -isysroot "$SDK" \
  -fno-stack-protector -fno-objc-arc -O2 -Wall -include "$PWD/compat.h" \
  -c main_c.c -o "$OBJ" >> "$LOG" 2>&1
if [ ! -f "$OBJ" ]; then
  say "主程序编译失败，试 Foundation 版"
  "$CLANG" -target armv7-apple-ios6.1.0 -isysroot "$SDK" \
    -fno-stack-protector -fno-objc-arc -O2 -Wall -include "$PWD/compat.h" \
    -c main.m -o "$OBJ" >> "$LOG" 2>&1
fi
[ -f "$OBJ" ] || fail compile-obj
say "目标文件 OK: $(ls -l "$OBJ" | awk '{print $5}') 字节"

check() {
  if [ -f "$OUT" ] && python3 machoinfo.py "$OUT" >> "$LOG" 2>&1; then
    say "[$1] 链接成功：32-bit ARM Mach-O / iOS"
    return 0
  fi
  say "[$1] 链接未产出合格二进制"
  return 1
}

SYSROOT="-syslibroot $SDK -L$SDK/usr/lib -L$SDK/usr/lib/system"

OK=0
say "--- A：-platform_version ios 6.1 6.1 + dynamic_lookup + syslibroot/-L ---"
# shellcheck disable=SC2086
"$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
  -o "$OUT" "$OBJ" >> "$LOG" 2>&1
check "A" && OK=1

if [ "$OK" = 0 ]; then
  say "--- B：-ios_version_min 6.1 + dynamic_lookup + syslibroot/-L ---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -ios_version_min 6.1 -undefined dynamic_lookup $SYSROOT \
    -o "$OUT" "$OBJ" >> "$LOG" 2>&1
  check "B" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- C：+ 显式 -l 库 ---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
    -lsqlite3 -lobjc -o "$OUT" "$OBJ" >> "$LOG" 2>&1
  check "C" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- D：手写存根 ---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
    stubs/libSystem.B.dylib.tbd stubs/libobjc.A.dylib.tbd stubs/libsqlite3.dylib.tbd \
    -o "$OUT" "$OBJ" >> "$LOG" 2>&1
  check "D" && OK=1
fi

[ "$OK" = 1 ] || fail link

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
  echo "ld=$LD"
  echo "finished=$(date -u +%H:%M:%S)"
} > dist/status.txt

exec_tail
say "完成"
