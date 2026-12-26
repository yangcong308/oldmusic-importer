#!/bin/bash
# 在 Ubuntu 上从源码编 cctools-port 的 ld64（保留 armv7 Mach-O 支持）
set -uo pipefail
CT="$PWD/ct"
LLVMCFG="$(command -v llvm-config || ls /usr/bin/llvm-config-* 2>/dev/null | head -1)"
echo "llvm-config = $LLVMCFG"
[ -n "$LLVMCFG" ] || { echo NO_LLVM_CONFIG; exit 1; }

cd "$CT/cctools" || { echo NO_CCTOOLS_DIR; ls -la "$CT" 2>/dev/null; exit 1; }

echo "--- configure ---"
./configure \
  --prefix="$CT/install" \
  --target=arm-apple-darwin \
  --with-llvm-config="$LLVMCFG" \
  --disable-dependency-tracking \
  2>&1 | tail -60
echo "configure exit=$?"

if [ ! -f Makefile ]; then
  echo "CONFIGURE_FAILED"
  exit 1
fi

echo "--- make (只编 ld64 相关) ---"
make -j"$(nproc)" 2>&1 | tail -120
echo "make exit=$?"

echo "--- install ---"
make install 2>&1 | tail -30
echo "install exit=$?"

echo "--- 找产物 ---"
find "$CT/install" -maxdepth 4 -type f -name '*ld*' -o -maxdepth 4 -type f -name 'arm-apple-darwin*-ld*' 2>/dev/null | head -20
