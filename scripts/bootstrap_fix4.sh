#!/bin/bash
# fix4 首次引导：从已交付的源码包恢复 src4/ pkg4/ scripts/ .github/（SHA256 固定校验）
# 仅在分支里源码缺失时执行一次；CI 会把恢复后的源码提交进 fix4 分支，此后无需再跑。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

URL="https://aka.doubaocdn.com/s/Lq8gXYql8X"
SHA="a2c826d8df37d0a6a3f095afdb5e1a67ad53f2e5fb6cec37af7c32ff08a16685"

mkdir -p .bootstrap
echo "下载源码包: $URL"
curl -fsSL --retry 3 --retry-delay 2 --max-time 180 "$URL" -o .bootstrap/fix4-src.tar.gz
ACT="$(sha256sum .bootstrap/fix4-src.tar.gz | awk '{print $1}')"
echo "期望 SHA256: $SHA"
echo "实际 SHA256: $ACT"
[ "$ACT" = "$SHA" ] || { echo "BOOTSTRAP: SHA256 MISMATCH"; exit 2; }
tar -xzf .bootstrap/fix4-src.tar.gz -C "$ROOT"
echo "BOOTSTRAP: OK"
ls -l src4 pkg4 scripts | sed -n '1,40p'
