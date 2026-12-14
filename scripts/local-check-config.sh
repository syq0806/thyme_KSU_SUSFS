#!/usr/bin/env bash
# 精确复刻 CI 的 "Prepare config" 步骤，验证配置基底与版本串
set -uo pipefail

KT=/home/sunkist/kernel/thyme-ksu/kernel
OUT=/home/sunkist/kernel/thyme-ksu/out-ci
REPO=/mnt/f/thyme-KSUN-SUSFS
EXPECT_RELEASE=4.19.325-cip136-st20-perf-g6b34d2476532

export PATH="$HOME/kernel/thyme-ksu/clang/bin:$PATH"
export ARCH=arm64 SUBARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
       CLANG_TRIPLE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 CC=clang HOSTCC=clang

cd "$KT"
rm -rf "$OUT"
mkdir -p "$OUT"

echo "########## CI 步骤 1: make vendor/kona-perf_defconfig ##########"
if ! make -s O="$OUT" vendor/kona-perf_defconfig; then
  echo "!!! vendor/kona-perf_defconfig 目标失败"; exit 1
fi
echo "  生成 .config 行数: $(wc -l < "$OUT/.config")"

echo
echo "########## CI 步骤 2: merge_config 叠加官方片段 + KSUN 片段 ##########"
ARCH=arm64 scripts/kconfig/merge_config.sh -m -O "$OUT" "$OUT/.config" \
  arch/arm64/configs/vendor/debugfs.config \
  arch/arm64/configs/vendor/xiaomi/sm8250-common.config \
  arch/arm64/configs/vendor/xiaomi/thyme.config \
  "$REPO/configs/ksun-nomount.config" 2>&1 | tail -5

echo
echo "########## CI 步骤 3: olddefconfig ##########"
make -s O="$OUT" olddefconfig 2>&1 | tail -3

echo
echo "########## CI 自检项 ##########"
echo "--- 关键配置 ---"
grep -E '^CONFIG_(KSU|KSU_DEBUG|KSU_MANUAL_HOOK|KSU_SYSCALL_TABLE_HOOK|KSU_KPROBES_HOOK|NOMOUNT|KPROBES|KPROBE_EVENTS|KRETPROBES|KEYS)=' "$OUT/.config" | sort
rc=0
for c in '^CONFIG_KSU=y' '^CONFIG_KSU_SYSCALL_TABLE_HOOK=y' '^CONFIG_NOMOUNT=y' '^CONFIG_KPROBES=y'; do
  if grep -q "$c" "$OUT/.config"; then echo "  ✅ $c"; else echo "  ❌ $c"; rc=1; fi
done

echo
echo "--- 版本串 ---"
echo "-g6b34d2476532" > .scmversion
rel=$(make -s O="$OUT" kernelrelease)
echo "kernelrelease = $rel"
[ "$rel" = "$EXPECT_RELEASE" ] && echo "  ✅ 版本串匹配" || { echo "  ❌ 版本串不匹配"; rc=1; }

echo
echo "--- 与设备实测 config 的差异行数 ---"
diff <(grep -E '^CONFIG|^# CONFIG' /mnt/f/tmp_los/config/thyme-los24.config | sort) \
     <(grep -E '^CONFIG|^# CONFIG' "$OUT/.config" | sort) | grep -c '^[<>]'
echo "--- 差异明细（最多 60 行）---"
diff <(grep -E '^CONFIG|^# CONFIG' /mnt/f/tmp_los/config/thyme-los24.config | sort) \
     <(grep -E '^CONFIG|^# CONFIG' "$OUT/.config" | sort) | grep '^[<>]' | head -60

echo
echo "--- BTF/pahole 需求（CI 需装 dwarves）---"
grep -E 'DEBUG_INFO_BTF' "$OUT/.config" || echo "  (无 BTF，不需要 pahole)"

exit $rc
