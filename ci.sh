#!/bin/bash
# GitHub Actions (macOS runner)：编 armv7 / 部署目标 iOS 6.1 的 oldmusicimport，打成 deb

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
echo "RUNNING $(date -u +%H:%M:%S)" > dist/status.txt

say() { echo "=== $*" >> "$LOG"; echo "$*" >&2; }
exec_tail() { tail -c 24000 "$LOG" > dist/build.log 2>/dev/null || cp "$LOG" dist/build.log; }
fail() { say "失败：$1"; echo "FAIL: $1" > dist/status.txt; exec_tail; exit 1; }

# 真读 Mach-O 头：CPU_TYPE_ARM = 12（不靠 file 输出的文字）
arch_ok() {
  python3 - "$1" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read(32)
if len(d) < 8:
    sys.exit(1)
magic = struct.unpack('<I', d[:4])[0]
if magic == 0xfeedface:            # 32-bit Mach-O (LE)
    cpu = struct.unpack('<I', d[4:8])[0]
    sys.exit(0 if cpu == 12 else 2) # 12 = ARM
sys.exit(3)
PY
}

# ---------- 1. SDK ----------
SDK=""
for cand in iPhoneOS6.1.sdk iPhoneOS7.1.sdk iPhoneOS8.4.sdk iPhoneOS9.3.sdk iPhoneOS10.3.sdk; do
  if [ -d "sdks/$cand" ]; then SDK="$PWD/sdks/$cand"; break; fi
done
if [ -z "$SDK" ]; then ls sdks >> "$LOG" 2>&1; fail no-sdk; fi
say "SDK = $SDK"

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

XC_CLANG="$(xcrun --find clang)"
LLVM_PREFIX="$(brew --prefix llvm 2>/dev/null || echo /nonexistent)"
LLVM_CLANG="$LLVM_PREFIX/bin/clang"
say "Xcode clang: $XC_CLANG"
if [ -x "$LLVM_CLANG" ]; then say "LLVM clang: $LLVM_CLANG"; else say "LLVM clang: 不可用"; fi

# ---------- 2. 编译 ----------
try_build() {   # $1=标签 $2=clang $3=源码 $4=链接参数
  local tag="$1" cc="$2" src="$3" libs="$4" flags
  for flags in "-arch armv7 -miphoneos-version-min=6.1" "-arch armv7 -mios-version-min=6.1.0" "-target armv7-apple-ios6.1.0"; do
    say "[$tag] $flags"
    rm -f oldmusicimport
    if "$cc" $flags -isysroot "$SDK" -fno-objc-arc -O2 -Wall -include "$PWD/compat.h" \
         "$src" $libs -o oldmusicimport 2>&1 | grep -v "built for iOS Simulator" >> "$LOG"; then :; fi
    if [ -f oldmusicimport ] && arch_ok oldmusicimport; then
      say "[$tag] 链接成功，产物为 32-bit ARM Mach-O"
      return 0
    fi
    say "[$tag] 未产出 armv7 Mach-O"
  done
  return 1
}

OK=0
if [ -x "$LLVM_CLANG" ]; then
  if try_build "lld+纯C" "$LLVM_CLANG" main_c.c "-fuse-ld=lld -lsqlite3 -lobjc"; then OK=1; fi
  if [ "$OK" = 0 ] && try_build "lld+Foundation" "$LLVM_CLANG" main.m "-fuse-ld=lld -framework Foundation -lsqlite3"; then OK=1; fi
fi
if [ "$OK" = 0 ] && try_build "ld-prime+纯C" "$XC_CLANG" main_c.c "-lsqlite3 -lobjc"; then OK=1; fi
if [ "$OK" = 0 ] && try_build "ld-prime+Foundation" "$XC_CLANG" main.m "-framework Foundation -lsqlite3"; then OK=1; fi

if [ "$OK" != 1 ]; then fail compile; fi

# ---------- 3. 校验 ----------
say "产物信息："
file oldmusicimport >> "$LOG" 2>&1
otool -h oldmusicimport >> "$LOG" 2>&1
otool -l oldmusicimport | grep -A3 -E "LC_VERSION_MIN|LC_BUILD_VERSION" >> "$LOG" 2>&1
ls -l oldmusicimport >> "$LOG" 2>&1
{ file oldmusicimport; otool -h oldmusicimport; } > dist/binary-info.txt 2>&1

# ---------- 4. 打包 ----------
say "打包 deb"
python3 makedeb.py oldmusicimport dist/oldmusicimport.deb >> "$LOG" 2>&1 || fail package

SIZE=$(stat -f%z dist/oldmusicimport.deb 2>/dev/null || stat -c%s dist/oldmusicimport.deb)
say "deb 大小 = $SIZE 字节"
shasum -a 256 dist/oldmusicimport.deb | awk '{print $1}' > dist/oldmusicimport.deb.sha256
base64 -i dist/oldmusicimport.deb -o dist/oldmusicimport.deb.b64 2>/dev/null || base64 dist/oldmusicimport.deb > dist/oldmusicimport.deb.b64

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
