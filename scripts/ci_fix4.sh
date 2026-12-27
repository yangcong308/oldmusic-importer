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
for src in src4/crt0.S src4/main.m src4/OMCore.m src4/OMRoot.m src4/OMBrowse.m src4/OMImport.m; do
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
say "bind 审计：$(grep -c '^  [A-Za-z_].*->' dist/bind-report.txt || true) 条，结论 $(grep -c '^## 结论：\[OK\]' dist/bind-report.txt)"

# 符号来源审计：逐个对到 SDK .tbd
python3 scripts/tbd_audit.py --sdk "$SDK" --macho "$OUT" \
  --extra-symbols scripts/stub_extra_symbols.txt --out dist/symbol-providers.txt > /dev/null 2>&1 \
  || { tail -30 dist/symbol-providers.txt >> "$LOG" 2>&1; fail symbol-audit; }
say "符号来源审计通过：$(grep '^未定义符号总数:' dist/symbol-providers.txt)"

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
