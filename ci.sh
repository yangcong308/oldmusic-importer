#!/bin/bash
# Ubuntu：clang 交叉编目标文件 → cctools-port ld64 链接 armv7 Mach-O → 打 deb
# trigger: cctools ld64 已建成，修运行时库路径

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
echo "RUNNING $(date -u +%H:%M:%S)" > dist/status.txt

# 我们自己编的 ld64 运行时依赖替身 libdispatch.so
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
[ -n "$SDK" ] || { ls sdks >> "$LOG" 2>&1; fail no-sdk; }
say "SDK = $SDK"

LD="$PWD/ct/install/bin/arm-apple-darwin-ld"
[ -x "$LD" ] || { ls ct/install/bin >> "$LOG" 2>&1; fail no-ld64; }
say "LD = $LD"
"$LD" -v >> "$LOG" 2>&1 || say "ld -v 失败（下面继续试）"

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
say "--- A：-platform_version ios 6.1 6.1 ---"
# shellcheck disable=SC2086
"$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
  -o "$OUT" "$OBJ" >> "$LOG" 2>&1
check "A" && OK=1

if [ "$OK" = 0 ]; then
  say "--- B：-ios_version_min 6.1 ---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -ios_version_min 6.1 -undefined dynamic_lookup $SYSROOT \
    -o "$OUT" "$OBJ" >> "$LOG" 2>&1
  check "B" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- C：+ 显式 -lsqlite3 -lobjc ---"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  "$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup $SYSROOT \
    -lsqlite3 -lobjc -o "$OUT" "$OBJ" >> "$LOG" 2>&1
  check "C" && OK=1
fi

if [ "$OK" = 0 ]; then
  say "--- D：不传 syslibroot ---"
  rm -f "$OUT"
  "$LD" -arch armv7 -platform_version ios 6.1 6.1 -undefined dynamic_lookup \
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
  echo "finished=$(date -u +%H:%M:%S)"
} > dist/status.txt

exec_tail
say "完成"
