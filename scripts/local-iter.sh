#!/usr/bin/env bash
# 快速迭代：只做「集成 + 增量编译」，用于快速发现 KSUN legacy 在 4.19 上的剩余问题
# （out/ 目录已有上次编译的大部分 .o，增量编译很快）
set -uo pipefail

KT=/home/sunkist/kernel/thyme-ksu/kernel
OUT=/home/sunkist/kernel/thyme-ksu/out
LOG=/mnt/f/thyme-KSUN-SUSFS/logs/ksun-iter.log

export PATH="$HOME/kernel/thyme-ksu/clang/bin:$PATH"
export ARCH=arm64 SUBARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CLANG_TRIPLE=aarch64-linux-gnu-
export LLVM=1 LLVM_IAS=1 CC=clang HOSTCC=clang

cd "$KT"

echo "########## 集成（复用已 clone 的 KernelSU-Next） ##########"
# 不重新 clone：直接在现有树上重跑 integrate 的关键步骤
if [ ! -d KernelSU-Next ]; then
  echo "KernelSU-Next 不存在，先跑完整 integrate"
  bash /mnt/f/thyme-KSUN-SUSFS/scripts/integrate.sh "$KT" /home/sunkist/kernel/thyme-ksu/refs/nomount 2>&1 | tail -20
  rc=${PIPESTATUS[0]}
  [ "$rc" -eq 0 ] || { echo "!!! 集成失败 rc=$rc"; exit 1; }
else
  echo "复用 KernelSU-Next，重新应用修补 + 重置修补过的文件"
  git -C KernelSU-Next checkout -- . 2>/dev/null || true
  bash /mnt/f/thyme-KSUN-SUSFS/scripts/fix-ksun-4.19.sh "$KT"
fi

echo
echo "########## 增量编译 make Image ##########"
make O="$OUT" Image -j"$(nproc)" > "$LOG" 2>&1
rc=$?
if [ $rc -ne 0 ]; then
  echo "!!! 编译失败，错误摘录："
  grep -E "error:|Error [0-9]|warning: implicit" "$LOG" | head -40
  exit 1
fi
echo "✅ 编译成功"
ls -lh "$OUT/arch/arm64/boot/Image"
echo "--- 版本串自检 ---"
cat "$OUT/include/config/kernel.release"
strings "$OUT/arch/arm64/boot/Image" | grep -m1 -E '^Linux version [0-9]'
