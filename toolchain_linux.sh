#!/bin/bash
# 在 Ubuntu 上从源码编 cctools-port 的 ld64（保留 armv7 Mach-O 支持）
set -uo pipefail
CT="$PWD/ct"
LLVMCFG="$(command -v llvm-config || ls /usr/bin/llvm-config-* 2>/dev/null | head -1)"
echo "llvm-config = $LLVMCFG"
[ -n "$LLVMCFG" ] || { echo NO_LLVM_CONFIG; exit 1; }

# cctools 的 configure 硬要 libBlocksRuntime（只检查 _Block_release）。
# 没装就自建一个最小替身库，满足 configure/link，不影响 ld64 本身。
if ! ldconfig -p 2>/dev/null | grep -qi 'libBlocksRuntime'; then
  echo "--- 自建 blocksruntime 替身 ---"
  mkdir -p blockstub
  cat > blockstub/blocks.c <<'C'
#include <stdlib.h>
void *_Block_copy(const void *a) { return (void *)a; }
void _Block_release(const void *a) { (void)a; }
void *_NSConcreteStackBlock[32];
void *_NSConcreteGlobalBlock[32];
C
  clang -shared -fPIC blockstub/blocks.c -o blockstub/libBlocksRuntime.so || { echo BLOCKSTUB_FAIL; exit 1; }
  export LDFLAGS="-L$PWD/blockstub ${LDFLAGS:-}"
  export CPPFLAGS="-I$PWD/blockstub ${CPPFLAGS:-}"
  echo "blockstub ok: $(ls -l blockstub/libBlocksRuntime.so | awk '{print $5}') 字节"
fi

cd "$CT/cctools" || { echo NO_CCTOOLS_DIR; ls -la "$CT" 2>/dev/null; exit 1; }

echo "--- configure ---"
./configure \
  --prefix="$CT/install" \
  --target=arm-apple-darwin \
  --with-llvm-config="$LLVMCFG" \
  --disable-dependency-tracking \
  2>&1 | tail -40
RC=${PIPESTATUS[0]}
echo "configure exit=$RC"
[ -f Makefile ] || { echo CONFIGURE_FAILED; exit 1; }

echo "--- make ---"
make -j"$(nproc)" 2>&1 | tail -150
echo "make rc=${PIPESTATUS[0]}"

echo "--- install ---"
make install 2>&1 | tail -20
echo "install rc=${PIPESTATUS[0]}"

echo "--- bin 目录 ---"
ls -l "$CT/install/bin" 2>&1 | head -30
