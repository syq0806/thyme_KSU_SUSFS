#!/usr/bin/env bash
# 重置 4.19 内核树并重新准备 nomount 参考仓库
set -uo pipefail
KT=/home/sunkist/kernel/thyme-ksu/kernel
REFS=/home/sunkist/kernel/thyme-ksu/refs

cd "$KT"
git checkout -- . 2>/dev/null
git clean -fdq 2>/dev/null
rm -rf KernelSU KernelSU-Next NoMount drivers/kernelsu fs/nomount
echo "内核树状态: $(git status --short | wc -l) 个改动"

rm -rf "$REFS/nomount"
git clone --filter=blob:none --no-checkout https://github.com/maxsteeel/nomount.git "$REFS/nomount" 2>&1 | tail -1
git -C "$REFS/nomount" fetch --depth 1 origin 0824fe86a1c105cdf4a120b9263e00ef619a14a1 2>&1 | tail -1
git -C "$REFS/nomount" checkout --detach FETCH_HEAD 2>&1 | tail -1
echo "nomount HEAD: $(git -C "$REFS/nomount" rev-parse HEAD)"
