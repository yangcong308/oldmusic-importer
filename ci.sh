#!/bin/bash
# 在 GitHub Actions 的 macOS runner 上编译 armv7 / iOS 6.1 二进制并打成 deb
# 产物：dist/oldmusicimport.deb (+ .b64 / sha256 / status.txt)

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
exec_tail() { tail -c 20000 "$LOG" > dist/build.log; }

say() { echo "=== $*" | tee -a "$LOG"; }

# ---------- 1. 选 SDK ----------
# theos/sdks 已不再提供 6.1；9.3 仍带 armv7 切片，可以编出部署目标 6.1 的二进制
SDK=""
for cand in iPhoneOS6.1.sdk iPhoneOS7.1.sdk iPhoneOS8.4.sdk iPhoneOS9.3.sdk iPhoneOS10.3.sdk; do
  if [ -d "sdks/$cand" ]; then SDK="$PWD/sdks/$cand"; break; fi
done
if [ -z "$SDK" ]; then
  say "找不到可用 SDK，sdks/ 实际内容如下："
  ls sdks >> "$LOG" 2>&1
  echo "FAIL: no-sdk" > dist/status.txt; exec_tail; exit 1
fi
say "SDK = $SDK"

CLANG="$(xcrun --find clang)"
say "clang = $CLANG"
"$CLANG" --version >> "$LOG" 2>&1

# ---------- 2. 编译（多种 flag 组合，逐个试） ----------
BASE="-isysroot $SDK -fno-objc-arc -O2 -Wall main.m -framework Foundation -lsqlite3 -o oldmusicimport"

ATTEMPT=0
OK=0
while IFS= read -r FLAGS; do
  [ -z "$FLAGS" ] && continue
  ATTEMPT=$((ATTEMPT+1))
  say "尝试 #$ATTEMPT: $FLAGS"
  # shellcheck disable=SC2086
  if $CLANG $FLAGS $BASE >> "$LOG" 2>&1; then
    OK=1; say "编译成功（尝试 #$ATTEMPT）"; break
  else
    say "尝试 #$ATTEMPT 失败"
  fi
done <<'FLAGSETS'
-arch armv7 -miphoneos-version-min=6.1
-arch armv7 -mios-version-min=6.1.0
-target armv7-apple-ios6.1.0
-arch armv7 -miphoneos-version-min=7.0
FLAGSETS

if [ "$OK" != "1" ]; then
  say "全部编译尝试失败"
  echo "FAIL: compile" > dist/status.txt
  exec_tail
  exit 1
fi

# ---------- 3. 校验产物 ----------
say "产物信息："
file oldmusicimport >> "$LOG" 2>&1
otool -h oldmusicimport >> "$LOG" 2>&1
otool -l oldmusicimport | grep -A4 -E "LC_VERSION_MIN|LC_BUILD_VERSION" >> "$LOG" 2>&1
ls -l oldmusicimport >> "$LOG" 2>&1

if ! file oldmusicimport | grep -q "armv7"; then
  say "产物不是 armv7，放弃"
  echo "FAIL: not-armv7" > dist/status.txt
  exec_tail
  exit 1
fi

# ---------- 4. 打 deb ----------
say "打包 deb"
if ! python3 makedeb.py oldmusicimport dist/oldmusicimport.deb >> "$LOG" 2>&1; then
  say "打包失败"
  echo "FAIL: package" > dist/status.txt
  exec_tail
  exit 1
fi

SIZE=$(stat -f%z dist/oldmusicimport.deb 2>/dev/null || stat -c%s dist/oldmusicimport.deb)
say "deb 大小 = $SIZE 字节"
shasum -a 256 dist/oldmusicimport.deb | awk '{print $1}' > dist/oldmusicimport.deb.sha256
base64 -i dist/oldmusicimport.deb -o dist/oldmusicimport.deb.b64 2>/dev/null || base64 dist/oldmusicimport.deb > dist/oldmusicimport.deb.b64

{
  echo "OK"
  echo "commit=$GITHUB_SHA"
  echo "deb_bytes=$SIZE"
  echo "sha256=$(cat dist/oldmusicimport.deb.sha256)"
  echo "clang=$("$CLANG" --version | head -1)"
  echo "sdk=$(basename "$SDK")"
} > dist/status.txt

exec_tail
say "完成"
