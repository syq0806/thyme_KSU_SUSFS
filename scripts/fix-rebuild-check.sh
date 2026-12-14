#!/usr/bin/env bash
# 应用 4.19 修补后增量重编译（clang r596125 / out-ci2）
set -uo pipefail

KT=/home/sunkist/kernel/thyme-ksu/kernel
OUT=/home/sunkist/kernel/thyme-ksu/out-ci2
CLANG=/home/sunkist/kernel/thyme-ksu/clang-r596125
LOG=/mnt/f/thyme-KSUN-SUSFS/logs/fix-rebuild.log

export PATH="$CLANG/bin:$PATH"
export ARCH=arm64 SUBARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
       CLANG_TRIPLE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 CC=clang HOSTCC=clang

cd "$KT"

echo "########## 重置 KSUN 源码并重新应用 4.19 修补 ##########"
git -C KernelSU-Next checkout -- . 2>/dev/null || true
bash /mnt/f/thyme-KSUN-SUSFS/scripts/fix-ksun-4.19.sh "$KT"

echo
echo "########## 验证 fs/namespace.c 的改动 ##########"
grep -n -B2 -A2 'EXPORT_SYMBOL(path_umount)' fs/namespace.c | head -20

echo
echo "########## 增量编译 make Image ##########"
if ! make O="$OUT" Image -j"$(nproc)" > "$LOG" 2>&1; then
  echo "!!! 编译失败，错误摘录："
  grep -E "error:|Error [0-9]|undefined symbol" "$LOG" | head -25
  exit 1
fi
echo "✅ 编译成功"
ls -lh "$OUT/arch/arm64/boot/Image"
cat "$OUT/include/config/kernel.release"
echo "--- path_umount 是否导出 ---"
nm "$OUT/vmlinux" | grep -E ' [TtWw] path_umount$|__ksymtab_path_umount'
echo "--- KSUN 版本串 ---"
strings "$OUT/arch/arm64/boot/Image" | grep -m1 -E 'KernelSU: welcome to KernelSU version [0-9]+'
echo "--- NoMount 特征 ---"
strings "$OUT/arch/arm64/boot/Image" | grep -m1 'NoMount: Loaded successfully'
