#!/bin/bash
# GitHub Actions (macOS runner)：编 armv7 / 部署目标 iOS 6.1 的 oldmusicimport，打成 deb
# 多策略：① Xcode clang + ld-prime  ② LLVM(brew) clang + ld64.lld，分别试纯 C 版和 Foundation 版

set -uo pipefail
mkdir -p dist
LOG="$PWD/build_raw.log"
: > "$LOG"
exec_tail() { tail -c 24000 "$LOG" > dist/build.log; }
say() { echo "=== $*" | tee -a "$LOG"; }
fail() { say "失败：$1"; echo "FAIL: $1" > dist/status.txt; exec_tail; exit 1; }

# ---------- 1. SDK ----------
SDK=""
for cand in iPhoneOS6.1.sdk iPhoneOS7.1.sdk iPhoneOS8.4.sdk iPhoneOS9.3.sdk iPhoneOS10.3.sdk; do
  [ -d "sdks/$cand" ] && { SDK="$PWD/sdks/$cand"; break; }
done
[ -n "$SDK" ] || { ls sdks >> "$LOG" 2>&1; fail no-sdk; }
say "SDK = $SDK"

# 老 SDK 里缺 liblaunch 存根，补一个空 tbd（install-name 与真实系统一致）
LAUNCH="$SDK/usr/lib/system/liblaunch.dylib"
if [ ! -e "$LAUNCH" ]; then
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
  say "已补 liblaunch.dylib 空存根"
fi

XC_CLANG="$(xcrun --find clang)"
LLVM_PREFIX="$(brew --prefix llvm 2>/dev/null || echo /nonexistent)"
LLVM_CLANG="$LLVM_PREFIX/bin/clang"
say "Xcode clang: $XC_CLANG ($("$XC_CLANG" --version | head -1))"
[ -x "$LLVM_CLANG" ] && say "LLVM clang: $LLVM_CLANG ($("$LLVM_CLANG" --version | head -1))" || say "LLVM clang: 不可用"

# ---------- 2. 多策略编译 ----------
try_build() {   # $1=标签 $2=clang路径 $3=源码 $4=链接参数
  local tag="$1" cc="$2" src="$3" libs="$4" flags
  for flags in "-arch armv7 -miphoneos-version-min=6.1" "-arch armv7 -mios-version-min=6.1.0" \
               "-target armv7-apple-ios6.1.0"; do
    say "[$tag] $flags"
    rm -f oldmusicimport
    # shellcheck disable=SC2086
    if "$cc" $flags -isysroot "$SDK" -fno-objc-arc -O2 -Wall \
        "$src" $libs -o oldmusicimport >> "$LOG" 2>&1; then
      if file oldmusicimport | grep -q armv7; then
        say "[$tag] 成功（$flags）"; return 0
      fi
      say "[$tag] 产物不是 armv7"
    else
      say "[$tag] 失败（$flags）"
    fi
  done
  return 1
}

OK=0
if [ -x "$LLVM_CLANG" ]; then
  try_build "lld+纯C"   "$LLVM_CLANG" main_c.c "-fuse-ld=lld -lsqlite3 -lobjc" && OK=1
  [ "$OK" = 0 ] && try_build "lld+Foundation" "$LLVM_CLANG" main.m "-fuse-ld=lld -framework Foundation -lsqlite3" && OK=1
fi
[ "$OK" = 0 ] && try_build "ld-prime+纯C" "$XC_CLANG" main_c.c "-lsqlite3 -lobjc" && OK=1
[ "$OK" = 0 ] && try_build "ld-prime+Foundation" "$XC_CLANG" main.m "-framework Foundation -lsqlite3" && OK=1

[ "$OK" = 1 ] || fail compile

# ---------- 3. 校验 ----------
say "产物信息："
file oldmusicimport >> "$LOG" 2>&1
otool -h oldmusicimport >> "$LOG" 2>&1
otool -l oldmusicimport | grep -A4 -E "LC_VERSION_MIN|LC_BUILD_VERSION" >> "$LOG" 2>&1
ls -l oldmusicimport >> "$LOG" 2>&1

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
} > dist/status.txt

exec_tail
say "完成"
