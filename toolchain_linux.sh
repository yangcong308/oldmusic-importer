#!/bin/bash
# 在 Ubuntu 上从源码编 cctools-port 的 ld64（保留 armv7 Mach-O 支持）
set -uo pipefail
ROOT="$PWD"
CT="$ROOT/ct"
mkdir -p "$ROOT/dist"
LLVMCFG="$(command -v llvm-config || ls /usr/bin/llvm-config-* 2>/dev/null | head -1)"
echo "llvm-config = $LLVMCFG"
[ -n "$LLVMCFG" ] || { echo NO_LLVM_CONFIG; exit 1; }

STUB="$ROOT/stub"
mkdir -p "$STUB/include/dispatch"

if ! ldconfig -p 2>/dev/null | grep -qi 'libBlocksRuntime'; then
  echo "--- 自建 libBlocksRuntime 替身 ---"
  cat > "$STUB/blocks.c" <<'C'
void *_Block_copy(const void *a) { return (void *)a; }
void _Block_release(const void *a) { (void)a; }
void *_NSConcreteStackBlock[32];
void *_NSConcreteGlobalBlock[32];
C
  clang -shared -fPIC -fblocks "$STUB/blocks.c" -o "$STUB/libBlocksRuntime.so" || { echo BLOCKSTUB_FAIL; exit 1; }
else
  echo "系统已有 libBlocksRuntime"
fi

if ! ldconfig -p 2>/dev/null | grep -qi 'libdispatch'; then
  echo "--- 自建 libdispatch 替身（C 编译，头文件用 extern C 引）---"
  cat > "$STUB/dispatch.c" <<'C'
#include <stddef.h>
typedef void (^dispatch_block_t)(void);
typedef void (^dispatch_apply_t)(size_t);
void *dispatch_queue_create(const char *label, void *attr) { (void)label; (void)attr; return (void *)0; }
void dispatch_once(long *pred, dispatch_block_t block) { if (!*pred) { *pred = 1; block(); } }
void dispatch_once_f(long *pred, void *ctx, void (*fn)(void *)) { if (!*pred) { *pred = 1; fn(ctx); } }
void *dispatch_get_global_queue(long id, unsigned long flags) { (void)id; (void)flags; return (void *)0; }
void *dispatch_get_main_queue(void) { return (void *)0; }
void dispatch_apply(size_t n, void *q, dispatch_apply_t b) { (void)q; for (size_t i = 0; i < n; i++) b(i); }
void dispatch_async(void *q, dispatch_block_t b) { (void)q; b(); }
void dispatch_sync(void *q, dispatch_block_t b) { (void)q; b(); }
void *dispatch_group_create(void) { return (void *)0; }
void dispatch_group_async(void *g, void *q, dispatch_block_t b) { (void)g; (void)q; b(); }
void dispatch_group_enter(void *g) { (void)g; }
void dispatch_group_leave(void *g) { (void)g; }
long dispatch_group_wait(void *g, unsigned long long t) { (void)g; (void)t; return 0; }
void dispatch_retain(void *o) { (void)o; }
void dispatch_release(void *o) { (void)o; }
C
  clang -shared -fPIC -fblocks "$STUB/dispatch.c" -o "$STUB/libdispatch.so" \
    -L"$STUB" -lBlocksRuntime || { echo DISPATCHSTUB_FAIL; exit 1; }
fi

echo "--- 导出符号抽查 ---"
nm -D "$STUB/libdispatch.so" 2>/dev/null | grep -E " T dispatch_(once|apply|group_async)$" || true

cat > "$STUB/include/dispatch/dispatch.h" <<'H'
#ifndef _STUB_DISPATCH_H
#define _STUB_DISPATCH_H
#include <stddef.h>
typedef long dispatch_once_t;
typedef void (^dispatch_block_t)(void);
typedef void (^dispatch_apply_t)(size_t);
typedef void *dispatch_queue_t;
typedef void *dispatch_queue_global_t;
typedef void *dispatch_queue_attr_t;
typedef void *dispatch_group_t;
#ifdef __cplusplus
extern "C" {
#endif
dispatch_queue_t dispatch_queue_create(const char *label, dispatch_queue_attr_t attr);
void dispatch_once(dispatch_once_t *pred, dispatch_block_t block);
void dispatch_once_f(dispatch_once_t *pred, void *ctx, void (*fn)(void *));
dispatch_queue_global_t dispatch_get_global_queue(long id, unsigned long flags);
dispatch_queue_t dispatch_get_main_queue(void);
void dispatch_apply(size_t n, dispatch_queue_t q, dispatch_apply_t b);
void dispatch_async(dispatch_queue_t q, dispatch_block_t b);
void dispatch_sync(dispatch_queue_t q, dispatch_block_t b);
dispatch_group_t dispatch_group_create(void);
void dispatch_group_async(dispatch_group_t g, dispatch_queue_t q, dispatch_block_t b);
void dispatch_group_enter(dispatch_group_t g);
void dispatch_group_leave(dispatch_group_t g);
long dispatch_group_wait(dispatch_group_t g, unsigned long long t);
void dispatch_retain(void *o);
void dispatch_release(void *o);
#ifdef __cplusplus
}
#endif
#define DISPATCH_QUEUE_SERIAL ((dispatch_queue_attr_t)0)
#define DISPATCH_QUEUE_CONCURRENT ((dispatch_queue_attr_t)1)
#define DISPATCH_APPLY_AUTO ((dispatch_queue_t)0)
#define DISPATCH_TIME_NOW 0ull
#define DISPATCH_TIME_FOREVER (~0ull)
#define DISPATCH_QUEUE_PRIORITY_HIGH 2
#define DISPATCH_QUEUE_PRIORITY_DEFAULT 0
#define DISPATCH_QUEUE_PRIORITY_LOW (-2)
#define DISPATCH_QUEUE_PRIORITY_BACKGROUND (-32768)
#endif
H

export LDFLAGS="-L$STUB ${LDFLAGS:-}"
export CPPFLAGS="-I$STUB/include ${CPPFLAGS:-}"

cd "$CT/cctools" || { echo NO_CCTOOLS_DIR; exit 1; }

echo "--- configure ---"
./configure --prefix="$CT/install" --target=arm-apple-darwin \
  --with-llvm-config="$LLVMCFG" > "$ROOT/configure.log" 2>&1
echo "configure rc=$?"
if [ ! -f Makefile ]; then
  echo CONFIGURE_FAILED
  grep -E "Required library|dispatch|error" "$ROOT/configure.log" | tail -10
  exit 1
fi

echo "--- make ---"
make -j"$(nproc)" > "$ROOT/make.log" 2>&1
echo "make rc=$?"
grep -E "undefined reference|error:" "$ROOT/make.log" | sort -u | head -20
tail -c 8000 "$ROOT/make.log" > "$ROOT/dist/make.log"

echo "--- install ---"
make install > "$ROOT/install.log" 2>&1

if [ -f "$CT/install/bin/arm-apple-darwin-ld" ]; then
  echo "LD_OK=$CT/install/bin/arm-apple-darwin-ld"
  "$CT/install/bin/arm-apple-darwin-ld" -v 2>&1 | head -3
else
  echo NO_LD_IN_BIN
fi
