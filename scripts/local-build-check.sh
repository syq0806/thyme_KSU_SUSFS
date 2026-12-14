#!/usr/bin/env bash
# 本地编译验证：KSUN + NoMount 在 4.19 上完整编译（clang r383902，仅验证 API 兼容性）
# CI 用官方同款 clang r596125。
set -uo pipefail

KT=/home/sunkist/kernel/thyme-ksu/kernel
OUT=/home/sunkist/kernel/thyme-ksu/out
LOG=/mnt/f/thyme-KSUN-SUSFS/logs/ksun-build.log
cd "$KT"

export PATH="$HOME/kernel/thyme-ksu/clang/bin:$PATH"
export ARCH=arm64 SUBARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CLANG_TRIPLE=aarch64-linux-gnu-
export LLVM=1 LLVM_IAS=1 CC=clang HOSTCC=clang

echo "=== 准备配置（设备实测 config 为基底）==="
cp /mnt/f/tmp_los/config/thyme-los24.config "$OUT/.config"
./scripts/config --file "$OUT/.config" -e KSU
./scripts/config --file "$OUT/.config" -e KPROBES
./scripts/config --file "$OUT/.config" -e KPROBE_EVENTS
./scripts/config --file "$OUT/.config" -e NOMOUNT
./scripts/config --file "$OUT/.config" -e KEYS
echo "-g6b34d2476532" > .scmversion
make -s O="$OUT" olddefconfig 2>&1 | tail -3

echo "--- 关键配置 ---"
grep -E "^CONFIG_(KSU|KSU_DEBUG|NOMOUNT|KPROBES|KPROBE_EVENTS|KEYS|EXT4_FS)=" "$OUT/.config" | sort
echo "--- 版本串 ---"
echo "kernelrelease = $(make -s O=$OUT kernelrelease)"

echo
echo "=== 完整编译 make Image ==="
if ! make O="$OUT" Image -j"$(nproc)" > "$LOG" 2>&1; then
  echo "!!! 编译失败，日志末尾："
  tail -60 "$LOG"
  exit 1
fi
echo "✅ 编译成功"
ls -lh "$OUT/arch/arm64/boot/Image"
echo "--- KSUN 对象数 / NoMount 对象数 ---"
find "$OUT/drivers/kernelsu" -name '*.o' | wc -l
find "$OUT/fs/nomount" -name '*.o' 2>/dev/null | wc -l
echo "--- 版本串自检 ---"
cat "$OUT/include/config/kernel.release"
strings "$OUT/arch/arm64/boot/Image" | grep -m1 -E '^Linux version [0-9]'
