#!/bin/bash
# Ubuntu：clang 交叉编目标文件 → cctools-port ld64 链接 armv7 Mach-O → 打 deb
# 关键经验：必须把手工 libSystem.dylib “当作输入文件”传进去，ld64 才认为链接了 libSystem

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
echo "RUNNING $(date -u +%H:%M:%S)" > dist/status.txt

if [ -d "$PWD/stub" ]; then
  export LD_LIBRARY_PATH="$PWD/stub:${LD_LIBRARY_PATH:-}"
fi

say() { echo "=== $*" >> "$LOG"; echo "$*" >&2; }
exec_tail() { tail -c 24000 "$LOG" > dist/build.log 2>/dev/null || cp "$LOG" dist/build.log; }
fail() { say "失败：$1"; echo "FAIL: $1" > dist/status.txt; exec_tail; exit 1; }

SDK=""
for cand in iPhoneOS6.1.sdk iPhoneOS7.1.sdk iPhoneOS8.4.sdk iPhoneOS9.3.sdk iPhoneOS10.3.sdk; do
  [ -d "sdks/$cand" ] && { SDK="$PWD/sdks/$cand"; break; }
done
[ -n "$SDK" ] || fail no-sdk
say "SDK = $SDK"

LD="$PWD/ct/install/bin/arm-apple-darwin-ld"
[ -x "$LD" ] || fail no-ld64
say "LD = $LD"

CLANG="$(command -v clang)"
say "clang: $($CLANG --version | head -1)"

OBJ="$PWD/main.o"; OUT="$PWD/oldmusicimport"
rm -f "$OBJ" "$OUT"

say "--- 编译目标文件 ---"
"$CLANG" -target armv7-apple-ios6.1.0 -isysroot "$SDK" \
  -fno-stack-protector -fno-objc-arc -O2 -Wall -include "$PWD/compat.h" \
  -c main_c.c -o "$OBJ" >> "$LOG" 2>&1
[ -f "$OBJ" ] || fail compile-obj
say "目标文件 OK: $(ls -l "$OBJ" | awk '{print $5}') 字节"

say "--- 造 libSystem Mach-O 存根 ---"
python3 stubs/mkdylib.py "$PWD/stubs/libSystem.armv7.dylib" >> "$LOG" 2>&1 || fail mkdylib
SYSLIB="$PWD/stubs/libSystem.armv7.dylib"
CRT="$SDK/usr/lib/crt1.o"
say "CRT 存在: $( [ -f "$CRT" ] && echo yes || echo no )"

check() {
  if [ -f "$OUT" ] && python3 machoinfo.py "$OUT" >> "$LOG" 2>&1; then
    say "[$1] 链接成功：32-bit ARM Mach-O + 入口点"
    return 0
  fi
  say "[$1] 链接未产出可执行二进制"
  return 1
}

SYSROOT="-syslibroot $SDK -L$SDK/usr/lib -L$SDK/usr/lib/system"

OK=0
say "--- A：crt1.o + 存根作输入 + syslibroot ---"
# shellcheck disable=SC2086
"$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
  -o "$OUT" "$CRT" "$OBJ" "$SYSLIB" >> "$LOG" 2>&1
check "A" && OK=1

if [ "$OK" = 0 ]; then
  say "--- B：存根作输入 + -e _main（无 crt）---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
    -e _main -o "$OUT" "$OBJ" "$SYSLIB" >> "$LOG" 2>&1
  check "B" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- C：crt1.o + 存根，不传 syslibroot ---"
  rm -f "$OUT"
  "$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup \
    -o "$OUT" "$CRT" "$OBJ" "$SYSLIB" >> "$LOG" 2>&1
  check "C" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- D：crt1.o + 存根 + ios_version_min ---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -ios_version_min 6.1 -undefined dynamic_lookup $SYSROOT \
    -o "$OUT" "$CRT" "$OBJ" "$SYSLIB" >> "$LOG" 2>&1
  check "D" && OK=1
fi

if [ "$OK" = 0 ] && [ -x "$PWD/ct/install/bin/arm-apple-darwin-otool" ]; then
  say "--- 诊断：crt1.o 头与符号 ---"
  "$PWD/ct/install/bin/arm-apple-darwin-otool" -h "$CRT" >> "$LOG" 2>&1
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
  echo "finished=$(date -u +%H:%M:%S)"
} > dist/status.txt

exec_tail
say "完成"
