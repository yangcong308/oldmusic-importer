#!/bin/bash
# fix4 源码包引导：每次构建都从固定源码包恢复 src4/ scripts/ pkg4/ reports/
# 为什么改成每次：本轮改的是链接方式、入口注释和审计脚本，仓库里的旧拷贝必须被覆盖，
# 否则 CI 会继续用旧脚本（上一版只在文件缺失时才恢复，容易把旧脚本带进构建）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

URL="https://aka.doubaocdn.com/s/ldEVSqRQVx"
SHA="eb58e284b63053110b7cfdcfba8b37ae4efd3dcd65bc1c6b8a27000402c04c99"

mkdir -p .bootstrap
echo "下载源码包: $URL"
curl -fsSL --retry 3 --retry-delay 2 --max-time 180 "$URL" -o .bootstrap/fix4-src.tar.gz
ACT="$(sha256sum .bootstrap/fix4-src.tar.gz | awk '{print $1}')"
echo "期望 SHA256: $SHA"
echo "实际 SHA256: $ACT"
[ "$ACT" = "$SHA" ] || { echo "BOOTSTRAP: SHA256 MISMATCH"; exit 2; }
tar -xzf .bootstrap/fix4-src.tar.gz -C "$ROOT"
echo "BOOTSTRAP: OK"
ls -l src4 scripts | sed -n '1,40p'
