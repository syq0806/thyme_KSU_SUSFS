#!/usr/bin/env bash
# 与 CI 完全同构的全量验证：
#   1. 全新 out 目录（不复用任何旧产物）
#   2. 用 CI 同款 clang r596125
#   3. 配置流程逐行复刻 CI 的 Prepare config
#   4. make Image
#
# 用法: full-ci-check.sh
set -uo pipefail

KT=/home/sunkist/kernel/thyme-ksu/kernel
OUT=${OUT_DIR:-/home/sunkist/kernel/thyme-ksu/out-ci3}
REFS=/home/sunkist/kernel/thyme-ksu/refs
REPO=/mnt/f/thyme-KSUN-SUSFS
CLANG=/home/sunkist/kernel/thyme-ksu/clang-r596125
LOG=/mnt/f/thyme-KSUN-SUSFS/logs/full-ci.log
EXPECT_RELEASE=4.19.325-cip136-st20-perf-g6b34d2476532
EXPECT_CC=r596125

export PATH="$CLANG/bin:$PATH"
export ARCH=arm64 SUBARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
       CLANG_TRIPLE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 CC=clang HOSTCC=clang

fail() { echo "!!! $1"; exit 1; }

echo "########## 0. 工具链自检 ##########"
clang --version > clang-ver.txt
head -2 clang-ver.txt
grep -q "$EXPECT_CC" clang-ver.txt || fail "clang 版本不对"

echo
echo "########## 1. 重置内核树到钉死的 commit ##########"
cd "$KT"
git checkout -- . 2>/dev/null
git clean -fdq 2>/dev/null
rm -rf KernelSU KernelSU-Next NoMount drivers/kernelsu fs/nomount
git checkout -q 6b34d24765327d746074c8e53b5ad0d24a51acc7
echo "HEAD = $(git rev-parse HEAD)"

echo
echo "########## 2. 拉取 NoMount ##########"
rm -rf "$REFS/nomount"
git clone --filter=blob:none --no-checkout https://github.com/maxsteeel/nomount.git "$REFS/nomount" 2>&1 | tail -1
git -C "$REFS/nomount" fetch --depth 1 origin 0824fe86a1c105cdf4a120b9263e00ef619a14a1 2>&1 | tail -1
git -C "$REFS/nomount" checkout --detach FETCH_HEAD 2>&1 | tail -1

echo
echo "########## 3. integrate.sh（KSUN legacy + NoMount + 4.19 修补）##########"
bash "$REPO/scripts/integrate.sh" "$KT" "$REFS/nomount" 2>&1 | tail -30
rc=${PIPESTATUS[0]}
[ "$rc" -eq 0 ] || fail "集成失败 rc=$rc"

echo
echo "########## 4. Prepare config（逐行复刻 CI）##########"
rm -rf "$OUT"; mkdir -p "$OUT"
echo "-g6b34d2476532" > .scmversion
make -s O="$OUT" vendor/kona-perf_defconfig || fail "kona-perf_defconfig 失败"
ARCH=arm64 scripts/kconfig/merge_config.sh -m -O "$OUT" "$OUT/.config" \
  arch/arm64/configs/vendor/debugfs.config \
  arch/arm64/configs/vendor/xiaomi/sm8250-common.config \
  arch/arm64/configs/vendor/xiaomi/thyme.config \
  "$REPO/configs/ksun-nomount.config" >/dev/null 2>&1
make -s O="$OUT" olddefconfig 2>&1 | tail -3

echo "--- 关键配置 ---"
grep -E '^CONFIG_(KSU|KSU_MANUAL_HOOK|KSU_SYSCALL_TABLE_HOOK|KSU_KPROBES_HOOK|NOMOUNT|KPROBES|KPROBE_EVENTS|KRETPROBES|KEYS)=' "$OUT/.config" | sort
grep -q '^CONFIG_KSU=y'                   "$OUT/.config" || fail "CONFIG_KSU 未启用"
grep -q '^CONFIG_KSU_SYSCALL_TABLE_HOOK=y' "$OUT/.config" || fail "CONFIG_KSU_SYSCALL_TABLE_HOOK 未启用"
grep -q '^CONFIG_NOMOUNT=y'               "$OUT/.config" || fail "CONFIG_NOMOUNT 未启用"
grep -q '^CONFIG_KPROBES=y'               "$OUT/.config" || fail "CONFIG_KPROBES 未启用"

rel=$(make -s O="$OUT" kernelrelease)
echo "kernelrelease = $rel"
[ "$rel" = "$EXPECT_RELEASE" ] || fail "版本串不符：$rel"

cc=$(grep -m1 '^CONFIG_CC_VERSION_TEXT=' "$OUT/.config" | cut -d'"' -f2)
echo "CC_VERSION_TEXT = $cc"
echo "$cc" | grep -q "$EXPECT_CC" || fail "编译器版本不符"

echo
echo "########## 5. make Image（全新 out，全量编译）##########"
start=$(date +%s)
if ! make O="$OUT" Image -j"$(nproc)" > "$LOG" 2>&1; then
  echo "!!! 编译失败，错误摘录："
  grep -E "error:|Error [0-9]" "$LOG" | head -30
  exit 1
fi
echo "✅ 编译成功，耗时 $(( ($(date +%s) - start) / 60 )) 分钟"

ls -lh "$OUT/arch/arm64/boot/Image"
echo "--- 内核内嵌版本串 ---"
strings "$OUT/arch/arm64/boot/Image" > "$OUT/strings.txt"
grep -m1 -E '^Linux version [0-9]' "$OUT/strings.txt"
echo "--- kernel.release ---"
cat "$OUT/include/config/kernel.release"

echo
echo "########## 6. 产物硬校验（与 CI 一致）##########"
img="$OUT/arch/arm64/boot/Image"
# 注意：`strings | grep -q` 在 pipefail 下会因 SIGPIPE 误判失败，先落盘再 grep
strings "$img" > "$OUT/strings.txt"
grep -qE 'KernelSU: welcome to KernelSU version [0-9]+' "$OUT/strings.txt" \
  || fail "Image 中找不到 KernelSU 版本串"
grep -m1 -E 'KernelSU: welcome to KernelSU version [0-9]+' "$OUT/strings.txt"
grep -q 'NoMount: Loaded successfully' "$OUT/strings.txt" \
  || fail "Image 中找不到 NoMount 特征"
echo "  ✅ KSUN + NoMount 均已编入"

echo "--- 符号抽查 ---"
nm "$OUT/vmlinux" > "$OUT/syms.txt"
grep -E ' T (ksu_syscall_table_hook_init|anon_ksu_ioctl|__ksu_is_allow_uid)$' "$OUT/syms.txt"
echo "--- 对象统计 ---"
echo "  KSUN .o    : $(find "$OUT/drivers/kernelsu" -name '*.o' | wc -l)"
echo "  NoMount .o : $(find "$OUT/fs/nomount" -name '*.o' 2>/dev/null | wc -l)"

echo
echo "########## 7. 与设备实测 config 的差异 ##########"
diff <(grep -E '^CONFIG|^# CONFIG' /mnt/f/tmp_los/config/thyme-los24.config | sort) \
     <(grep -E '^CONFIG|^# CONFIG' "$OUT/.config" | sort) | grep '^[<>]' | head -40
echo "差异行数: $(diff <(grep -E '^CONFIG|^# CONFIG' /mnt/f/tmp_los/config/thyme-los24.config | sort) \
                          <(grep -E '^CONFIG|^# CONFIG' "$OUT/.config" | sort) | grep -c '^[<>]')"

echo
echo "✅✅ 全流程通过：与 CI 同构的干净编译成功 ✅✅"
