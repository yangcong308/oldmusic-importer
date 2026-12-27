#!/bin/bash
# OldMusic Importer 4（fix4）CI 构建：clang 交叉编 armv7 ObjC -> cctools ld64 链接 -> 检查 -> 打 deb
# 只做构建与静态检查，不接触任何真机。
#
# 为什么用 cctools 的 ld64 而不是 lld：
# clang 给 armv7 Mach-O 生成的是 ARM_RELOC_HALF_SECTDIFF + ARM_RELOC_PAIR（Thumb-2 movw/movt
# 引用本对象内符号时的标准写法），而 lld（LLVM 13/14）对 32 位 ARM 的 HALF/PAIR 只拒绝，
# 报 “HALF relocation must be extern”。这是 lld 的能力边界，不是参数问题。
# ld64（cctools-port 构建，保留 armv7 Mach-O）完整支持这些重定位。

set -uo pipefail
ROOT="$PWD"
mkdir -p dist build
LOG="$ROOT/build_raw.log"
: > "$LOG"
echo "RUNNING $(date -u +%H:%M:%S)" > dist/status.txt

say() { echo "=== $*" >> "$LOG"; echo "$*" >&2; }
sect() { echo "" >> "$LOG"; echo "########## $* ##########" >> "$LOG"; echo "----- $*" >&2; }
fail() {
  say "失败：$1"
  echo "FAIL: $1" > dist/status.txt
  tail -c 60000 "$LOG" > dist/build.log 2>/dev/null || cp "$LOG" dist/build.log
  exit 1
}

# ---------- 1. SDK（只用头文件；crt1.o 不用，我们自己写了 crt0.S） ----------
sect "1. SDK"
SDK=""
for cand in sdks/*.sdk; do
  [ -d "$cand" ] || continue
  SDK="$ROOT/$cand"
  break
done
[ -n "$SDK" ] || { ls sdks >> "$LOG" 2>&1; fail no-sdk; }
say "SDK = $SDK"
[ -f "$SDK/System/Library/Frameworks/UIKit.framework/Headers/UIKit.h" ] || fail sdk-no-uikit
[ -f "$SDK/usr/include/CommonCrypto/CommonDigest.h" ] || say "警告：未找到 CommonCrypto 头"

# ---------- 2. 工具链 ----------
sect "2. 工具链"
CLANG="$(command -v clang || true)"
[ -n "$CLANG" ] || fail no-clang
"$CLANG" --version >> "$LOG" 2>&1
say "clang = $CLANG"
# cctools ld64 运行时需要自己找 libBlocksRuntime/libdispatch 替身
if [ -d "$ROOT/stub" ]; then
  export LD_LIBRARY_PATH="$ROOT/stub:${LD_LIBRARY_PATH:-}"
fi
LD="$ROOT/ct/install/bin/arm-apple-darwin-ld"
if [ -x "$LD" ]; then
  say "ld64 = cctools-port ($LD)"
  "$LD" -v >> "$LOG" 2>&1 || true
else
  LD="$(command -v ld64.lld || true)"
  for c in /usr/lib/llvm-*/bin/ld64.lld; do
    [ -n "$LD" ] && break
    [ -x "$c" ] && LD="$c"
  done
  [ -n "$LD" ] || fail no-ld64
  say "警告：没找到 cctools ld64，回退到 $LD（lld 对 ARM HALF/SECTDIFF 重定位不支持，预计失败）"
fi
python3 -c "import PIL, sys; print('PIL', PIL.__version__)" >> "$LOG" 2>&1 || fail no-pillow

# ---------- 3. 编译 ----------
sect "3. 编译目标文件"
CFLAGS="-target armv7-apple-ios6.1.0 -isysroot $SDK -fno-objc-arc -fno-stack-protector -O2 \
-Wall -Wno-deprecated-declarations -Wno-unused-variable -Wno-objc-method-access -I$ROOT/src4"
OBJS=""
for src in src4/crt0.S src4/main.m src4/OMCore.m src4/OMRoot.m src4/OMBrowse.m src4/OMImport.m src4/OMCopyCore.c; do
  obj="build/$(basename "${src%.*}").o"
  say "cc $src -> $obj"
  # shellcheck disable=SC2086
  if ! "$CLANG" $CFLAGS -c "$src" -o "$obj" >> "$LOG" 2>&1; then
    say "编译失败：$src"
    grep -E "error:" "$LOG" | tail -40 >> "$LOG"
    fail "compile:$src"
  fi
  [ -s "$obj" ] || fail "empty-obj:$obj"
  OBJS="$OBJS $obj"
done
say "目标文件：$OBJS"

# ---------- 3b. 复制内核错误路径单测（宿主机 gcc 真实执行）----------
# 目的：fsync 失败、write 返回 0、write/read 失败、close 失败、临时文件冲突、
#       取消、重试上限耗尽这些错误路径，靠真机偶发是测不出来的。
# 做法：用 Linux gcc 编译**同一份 src4/OMCopyCore.c** + 注入失败桩的测试程序，真实跑。
sect "3b. 复制内核错误路径单测（宿主机真实执行）"
HOSTCC="${HOSTCC:-gcc}"
command -v "$HOSTCC" >/dev/null 2>&1 || fail no-hostcc
if ! "$HOSTCC" -O2 -Wall -Wextra -I src4 src4/OMCopyCore.c tests/om_copy_core_test.c \
      -o build/copy_core_test >> "$LOG" 2>&1; then
  say "单测编译失败（原始日志见 build.log）"
  fail copy-core-test-compile
fi
if ! ./build/copy_core_test > dist/copy-core-test.txt 2>&1; then
  say "单测有断言失败（见 dist/copy-core-test.txt）"
  tail -40 dist/copy-core-test.txt >> "$LOG" 2>&1
  fail copy-core-test
fi
say "$(tail -2 dist/copy-core-test.txt | head -1)"
say "单测结论：$(tail -1 dist/copy-core-test.txt)"

# ---------- 4. 按 SDK .tbd 造 5 个存根 + 严格两级绑定链接 ----------
sect "4. 存根与链接"
STUBDIR="$ROOT/build/stubs"
rm -rf "$STUBDIR"; mkdir -p "$STUBDIR"
export OM_EXPECT_DYLIBS="/usr/lib/libSystem.B.dylib,/usr/lib/libobjc.A.dylib,/System/Library/Frameworks/Foundation.framework/Foundation,/System/Library/Frameworks/UIKit.framework/UIKit,/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
: > dist/stub-report.txt

mkstub() { # $1=tbd 相对路径  $2=库短名  $3=输出文件名
  if ! python3 scripts/mkstub4.py --sdk "$SDK" --tbd "$SDK/$1" --expand-reexports \
      --lib-key "$2" --extra-symbols scripts/stub_extra_symbols.txt \
      --out "$STUBDIR/$3" >> dist/stub-report.txt 2>&1; then
    tail -5 dist/stub-report.txt >> "$LOG" 2>&1
    fail "mkstub:$2"
  fi
  say "$(grep "^STUB_OK $3" dist/stub-report.txt | tail -1)"
}
mkstub usr/lib/libSystem.B.tbd                            libSystem.B  libSystem.B.dylib
mkstub usr/lib/libobjc.A.tbd                             libobjc.A    libobjc.A.dylib
mkstub System/Library/Frameworks/Foundation.framework/Foundation.tbd  Foundation   Foundation.dylib
mkstub System/Library/Frameworks/UIKit.framework/UIKit.tbd            UIKit        UIKit.dylib
mkstub System/Library/Frameworks/CoreGraphics.framework/CoreGraphics.tbd CoreGraphics CoreGraphics.dylib
STUBS="$STUBDIR/libSystem.B.dylib $STUBDIR/libobjc.A.dylib $STUBDIR/Foundation.dylib $STUBDIR/UIKit.dylib $STUBDIR/CoreGraphics.dylib"

OUT="$ROOT/build/oldmusicimport4"

try_link() {
  local tag="$1"; shift
  say "[$tag] $*"
  rm -f "$OUT"
  # shellcheck disable=SC2086
  if ! "$@" >> "$LOG" 2>&1; then
    say "[$tag] ld 返回非零"
    return 1
  fi
  [ -f "$OUT" ] || { say "[$tag] 没有产出"; return 1; }
  if python3 scripts/macho_inspect4.py "$OUT" --assert > "dist/macho-report.txt" 2>&1; then
    say "[$tag] 链接与关键检查通过"
    echo "$tag" > dist/link-strategy.txt
    return 0
  fi
  say "[$tag] 关键检查未通过，见 dist/macho-report.txt"
  tail -20 dist/macho-report.txt >> "$LOG" 2>&1
  return 1
}

OK=0
# 主方案：不加 -undefined dynamic_lookup。所有符号都必须在 5 个存根里找到定义，
# 这样 ld64 才会写出"符号 -> 具体库序号"的两级绑定，而不是平坦查找。
# shellcheck disable=SC2086
try_link "twolevel+stubs" "$LD" -arch armv7 -platform_version ios 6.1 6.1 \
  -e _start -pie -o "$OUT" $OBJS $STUBS && OK=1
if [ "$OK" = 0 ]; then
  # 兜底（会被 bind_audit 判为 FLAT_LOOKUP，仅用于诊断，不当作通过）
  # shellcheck disable=SC2086
  try_link "twolevel+stubs+dynamic_lookup" "$LD" -arch armv7 -platform_version ios 6.1 6.1 \
    -undefined dynamic_lookup -e _start -pie -o "$OUT" $OBJS $STUBS && OK=1
fi
if [ "$OK" = 0 ]; then
  say "--- 诊断：ld 输出尾部 ---"
  tail -40 "$LOG" >> "$LOG"
  fail link
fi

python3 scripts/macho_inspect4.py "$OUT" > dist/macho-report.txt 2>&1
python3 scripts/macho_inspect4.py "$OUT" --assert >> dist/macho-report.txt 2>&1 || fail macho-assert
say "link 策略 = $(cat dist/link-strategy.txt 2>/dev/null || echo unknown)"

# 绑定审计：每个外部符号绑到哪个库、是不是 FLAT_LOOKUP
python3 scripts/bind_audit4.py --macho "$OUT" --expect "$OM_EXPECT_DYLIBS" \
  --out dist/bind-report.txt > /dev/null 2>&1 || { tail -30 dist/bind-report.txt >> "$LOG" 2>&1; fail bind-audit; }
say "bind 审计结论：$(grep '^## 结论' dist/bind-report.txt | tail -1)"

# 符号来源审计：逐个对到 SDK .tbd
python3 scripts/tbd_audit.py --sdk "$SDK" --macho "$OUT" \
  --extra-symbols scripts/stub_extra_symbols.txt --out dist/symbol-providers.txt > /dev/null 2>&1 \
  || { tail -30 dist/symbol-providers.txt >> "$LOG" 2>&1; fail symbol-audit; }
say "符号来源审计通过：$(grep '^未定义符号总数:' dist/symbol-providers.txt)"

# ---------- 4c. 原始 Mach-O 工具输出（不加工，原样落盘） ----------
sect "4c. 原始工具输出"
OTOOL=""; CI_NM=""
for c in "$ROOT/ct/install/bin/arm-apple-darwin-otool" "$ROOT/ct/install/bin/otool" /usr/bin/otool; do
  [ -x "$c" ] && { OTOOL="$c"; break; }
done
for c in "$ROOT/ct/install/bin/arm-apple-darwin-nm" "$ROOT/ct/install/bin/nm"; do
  [ -x "$c" ] && { CI_NM="$c"; break; }
done
OBJDUMP="$(command -v llvm-objdump || command -v llvm-objdump-14 || command -v llvm-objdump-15 || true)"
LLVMNM="$(command -v llvm-nm || command -v llvm-nm-14 || command -v llvm-nm-15 || true)"
{
  echo "otool=$OTOOL"
  echo "nm=$CI_NM"
  echo "llvm-objdump=$OBJDUMP"
  echo "llvm-nm=$LLVMNM"
  echo "--- ct/install/bin 实际内容 ---"
  ls "$ROOT/ct/install/bin" 2>/dev/null | head -40
  echo "--- ct/cctools 是否存在 ---"
  [ -d "$ROOT/ct/cctools" ] && echo yes || echo no
} > dist/raw-tools.txt
say "$(tr '\n' ' ' < dist/raw-tools.txt)"

RAW_OK=0
if [ -n "$OTOOL" ]; then
  "$OTOOL" -hv "$OUT" > dist/raw-otool-hv.txt 2>&1 || say "otool -hv 返回非零（原始输出已保留）"
  "$OTOOL" -l  "$OUT" > dist/raw-otool-l.txt  2>&1 || say "otool -l 返回非零（原始输出已保留）"
  "$OTOOL" -ov "$OUT" > dist/raw-otool-ov.txt 2>&1 || say "otool -ov 返回非零（原始输出已保留）"
  RAW_OK=1
fi
if [ -n "$CI_NM" ]; then
  "$CI_NM" -m "$OUT" > dist/raw-nm-m.txt 2>&1 || say "nm -m 返回非零（原始输出已保留）"
  RAW_OK=1
fi
if [ -n "$OBJDUMP" ]; then
  "$OBJDUMP" --macho -h "$OUT" > dist/raw-llvm-h.txt 2>&1 || say "llvm-objdump -h 返回非零"
  "$OBJDUMP" --macho -l "$OUT" > dist/raw-llvm-l.txt 2>&1 || say "llvm-objdump -l 返回非零"
  "$OBJDUMP" --macho --objc-meta-data "$OUT" > dist/raw-llvm-objc-meta.txt 2>&1 || say "llvm-objdump --objc-meta-data 返回非零"
  RAW_OK=1
fi
if [ -n "$LLVMNM" ]; then
  "$LLVMNM" -m "$OUT" > dist/raw-llvm-nm-m.txt 2>&1 || say "llvm-nm -m 返回非零"
  RAW_OK=1
fi
[ "$RAW_OK" = 1 ] || { say "没有任何 Mach-O 反汇编/符号工具可用"; fail no-macho-tool; }
say "原始输出文件：$(ls dist/raw-*.txt 2>/dev/null | tr '\n' ' ')"

# ---------- 4d. ObjC 类清单（从最终产物直接解析） ----------
sect "4d. ObjC 类清单"
python3 scripts/objc_inventory4.py --macho "$OUT" --methods --out dist/objc-inventory.txt > /dev/null 2>&1 \
  || { tail -20 dist/objc-inventory.txt >> "$LOG" 2>&1; fail objc-inventory; }
say "$(grep '^# 汇总' dist/objc-inventory.txt)"
if grep -q '重复：[^无]' dist/objc-inventory.txt; then
  fail "objc-duplicate-class"
fi

# ---------- 4e. iOS 6.1.3 API 兼容性核验（>6.1 或来源不明即失败） ----------
sect "4e. API 兼容性"
if ! python3 scripts/api_audit4.py --binary "$OUT" --sdk "$SDK" \
    --providers dist/symbol-providers.txt --sources src4 \
    --out dist/api-compat.txt --json dist/api-compat.json > dist/api-audit.log 2>&1; then
  tail -5 dist/api-audit.log >> "$LOG" 2>&1
  grep -E "LATER|UNKNOWN" dist/api-compat.txt >> "$LOG" 2>&1 || true
  fail api-audit
fi
say "$(tail -2 dist/api-audit.log | head -1)"

# ---------- 4f. 独立重复链接：同样的输入再链一次，比对哈希 ----------
sect "4f. 重复构建比对"
OUT2="$ROOT/build/relink/oldmusicimport4"
mkdir -p "$ROOT/build/relink"
# shellcheck disable=SC2086
if "$LD" -arch armv7 -platform_version ios 6.1 6.1 -e _start -pie -o "$OUT2" $OBJS $STUBS >> "$LOG" 2>&1; then
  H1="$(sha256sum "$OUT" | awk '{print $1}')"
  H2="$(sha256sum "$OUT2" | awk '{print $1}')"
  {
    echo "第一次: $H1  $(stat -c %s "$OUT") bytes"
    echo "第二次: $H2  $(stat -c %s "$OUT2") bytes"
    if [ "$H1" = "$H2" ]; then echo "结论: REPRODUCIBLE（两次独立链接字节完全一致）"; else echo "结论: DIFFERS（两次链接不一致，需排查）"; fi
  } > dist/rebuild-compare.txt
  cat dist/rebuild-compare.txt >> "$LOG" 2>&1
  [ "$H1" = "$H2" ] || fail rebuild-not-reproducible
  say "$(tail -1 dist/rebuild-compare.txt)"
else
  say "第二次链接失败（原始日志已保留）"
  fail relink
fi

# ---------- 5. 图标 ----------
sect "5. 图标"
SRCICON="$ROOT/dist/source-icon.png"
ICON_URL="https://aka.doubaocdn.com/s/fNkZU73V9p"
ICON_SHA="df38156ff1021084dc445040c1e4670057e0b5f8dcb96ee380f5584541da6ebe"
if [ -f "$ROOT/source-icon.png" ]; then
  cp "$ROOT/source-icon.png" "$SRCICON"
else
  curl -fsSL --retry 3 --max-time 90 "$ICON_URL" -o "$SRCICON" >> "$LOG" 2>&1 || fail icon-download
fi
GOT=$(sha256sum "$SRCICON" | awk '{print $1}')
say "图标源图 SHA256 = $GOT"
[ "$GOT" = "$ICON_SHA" ] || fail "icon-source-mismatch($GOT)"
python3 scripts/make_icons4.py "$SRCICON" "$ROOT/dist/icons" "$ROOT/dist/icon-512.png" > dist/icon-report.txt 2>&1 || fail icon-generate
grep -q "ICON_OK" dist/icon-report.txt || fail icon-check
tail -20 dist/icon-report.txt >> "$LOG" 2>&1
# 打包器从 pkg4/icons 取图标，.app 从 dist/icons 取；两边必须是同一批文件，先归位
mkdir -p pkg4/icons
cp dist/icons/*.png pkg4/icons/
say "图标已归位到 pkg4/icons（$(ls pkg4/icons | tr '\n' ' ')）"

# ---------- 6. 组装 .app ----------
sect "6. 组装 .app"
APP="$ROOT/build/OldMusicImporter4.app"
rm -rf "$APP"
mkdir -p "$APP"
cp "$OUT" "$APP/oldmusicimport4"
chmod 755 "$APP/oldmusicimport4"
cp pkg4/Info.plist "$APP/Info.plist"
chmod 644 "$APP/Info.plist"
for f in Icon.png Icon@2x.png Icon-Small.png Icon-Small@2x.png Icon-72.png Icon-72@2x.png; do
  cp "dist/icons/$f" "$APP/$f" || fail "icon-missing:$f"
  chmod 644 "$APP/$f"
done
python3 - "$APP" > dist/app-listing.txt 2>&1 <<'PY'
import hashlib, os, sys
app = sys.argv[1]
for name in sorted(os.listdir(app)):
    p = os.path.join(app, name)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    print("%-22s %8d  %s  %s" % (name, os.path.getsize(p), oct(os.stat(p).st_mode)[-3:], h))
PY
cat dist/app-listing.txt >> "$LOG" 2>&1
python3 - "$APP" >> "$LOG" 2>&1 <<'PY'
import os, plistlib, sys
app = sys.argv[1]
pl = plistlib.load(open(os.path.join(app, "Info.plist"), "rb"))
need = ["CFBundleExecutable", "CFBundleIdentifier", "CFBundleIconFiles"]
for k in need:
    assert k in pl, "Info.plist 缺 %s" % k
for name in pl["CFBundleIconFiles"]:
    assert os.path.isfile(os.path.join(app, name)), "Info.plist 指向的图标不存在: %s" % name
assert pl["CFBundleExecutable"] == "oldmusicimport4"
assert pl["CFBundleIdentifier"] == "com.oldmusic.importer4"
print("APP_PLIST_OK")
PY
grep -q "APP_PLIST_OK" "$LOG" || fail app-plist

# ---------- 7. 打包 ----------
sect "7. 打包 deb"
DEB="$ROOT/dist/oldmusicimport_1.0-fix4_iphoneos-arm.deb"
rm -f "$DEB"
python3 scripts/makedeb4.py "$APP/oldmusicimport4" "$DEB" > dist/pack-report.txt 2>&1
RC=$?
tail -40 dist/pack-report.txt >> "$LOG" 2>&1
[ $RC -eq 0 ] || fail "package(rc=$RC)"

DEB_SHA=$(sha256sum "$DEB" | awk '{print $1}')
DEB_BYTES=$(stat -c%s "$DEB")
BIN_SHA=$(sha256sum "$APP/oldmusicimport4" | awk '{print $1}')
BIN_BYTES=$(stat -c%s "$APP/oldmusicimport4")
say "binary = $BIN_BYTES 字节 sha256=$BIN_SHA"
say "deb    = $DEB_BYTES 字节 sha256=$DEB_SHA"

{
  echo "commit=$GITHUB_SHA"
  echo "binary_bytes=$BIN_BYTES"
  echo "binary_sha256=$BIN_SHA"
  echo "deb_file=oldmusicimport_1.0-fix4_iphoneos-arm.deb"
  echo "deb_bytes=$DEB_BYTES"
  echo "deb_sha256=$DEB_SHA"
  echo "link_strategy=$(cat dist/link-strategy.txt 2>/dev/null || echo unknown)"
  echo "sdk=$(basename "$SDK")"
} > dist/checksums.txt

{
  echo "OK"
  echo "deb_bytes=$DEB_BYTES"
  echo "deb_sha256=$DEB_SHA"
  echo "binary_bytes=$BIN_BYTES"
  echo "binary_sha256=$BIN_SHA"
  echo "link_strategy=$(cat dist/link-strategy.txt 2>/dev/null || echo unknown)"
  echo "finished=$(date -u +%H:%M:%S)"
} > dist/status.txt

tail -c 60000 "$LOG" > dist/build.log 2>/dev/null || cp "$LOG" dist/build.log
say "完成"
