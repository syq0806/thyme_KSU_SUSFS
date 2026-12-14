#!/usr/bin/env bash
# legacy 分支 KSUN + NoMount 在 4.19 上的完整编译验证
set -uo pipefail

KT=/home/sunkist/kernel/thyme-ksu/kernel
OUT=/home/sunkist/kernel/thyme-ksu/out
LOG=/mnt/f/thyme-KSUN-SUSFS/logs/ksun-build.log
REFS=/home/sunkist/kernel/thyme-ksu/refs

export MSYS_NO_PATHCONV=1

echo "########## 1. 重置内核树 ##########"
cd "$KT"
git checkout -- . 2>/dev/null
git clean -fdq 2>/dev/null
rm -rf KernelSU KernelSU-Next NoMount drivers/kernelsu fs/nomount
echo "改动数: $(git status --short | wc -l)"

echo
echo "########## 2. 准备 nomount 参考仓库 ##########"
rm -rf "$REFS/nomount"
git clone --filter=blob:none --no-checkout https://github.com/maxsteeel/nomount.git "$REFS/nomount" 2>&1 | tail -1
git -C "$REFS/nomount" fetch --depth 1 origin 0824fe86a1c105cdf4a120b9263e00ef619a14a1 2>&1 | tail -1
git -C "$REFS/nomount" checkout --detach FETCH_HEAD 2>&1 | tail -1

echo
echo "########## 3. 集成 KSUN(legacy) + NoMount ##########"
bash /mnt/f/thyme-KSUN-SUSFS/scripts/integrate.sh "$KT" "$REFS/nomount" 2>&1 | tail -25
rc=${PIPESTATUS[0]}
[ "$rc" -eq 0 ] || { echo "!!! 集成失败 rc=$rc"; exit 1; }

echo
echo "########## 4. 准备配置 ##########"
cd "$KT"
export PATH="$HOME/kernel/thyme-ksu/clang/bin:$PATH"
export ARCH=arm64 SUBARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CLANG_TRIPLE=aarch64-linux-gnu-
export LLVM=1 LLVM_IAS=1 CC=clang HOSTCC=clang

cp /mnt/f/tmp_los/config/thyme-los24.config "$OUT/.config"
ARCH=arm64 scripts/kconfig/merge_config.sh -m -O "$OUT" "$OUT/.config" \
  arch/arm64/configs/vendor/debugfs.config \
  arch/arm64/configs/vendor/xiaomi/sm8250-common.config \
  arch/arm64/configs/vendor/xiaomi/thyme.config \
  /mnt/f/thyme-KSUN-SUSFS/configs/ksun-nomount.config >/dev/null 2>&1
echo "-g6b34d2476532" > .scmversion
make -s O="$OUT" olddefconfig 2>&1 | tail -3

echo "--- 关键配置 ---"
grep -E "^CONFIG_(KSU|KSU_MANUAL_HOOK|KSU_SYSCALL_TABLE_HOOK|KSU_KPROBES_HOOK|NOMOUNT|KPROBES|KPROBE_EVENTS|KRETPROBES|KEYS)=" "$OUT/.config" | sort
echo "--- 版本串: $(make -s O=$OUT kernelrelease) ---"

echo
echo "########## 5. 完整编译 make Image ##########"
if ! make O="$OUT" Image -j"$(nproc)" > "$LOG" 2>&1; then
  echo "!!! 编译失败，错误摘录："
  grep -E "error:|Error [0-9]" "$LOG" | head -25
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
