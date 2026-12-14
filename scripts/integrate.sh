#!/usr/bin/env bash
# 小米10S (thyme) — KernelSU-Next + NoMount 集成脚本（供 GitHub Actions 调用）
#
# 用法: integrate.sh <内核源码目录> <nomount 目录> [susfs4ksu 目录]
#
# 为什么是 KernelSU-Next 而不是官方 KernelSU：
#   NoMount 以 metamodule 形式分发，而 metamodule 机制只有 KernelSU-Next /
#   APatch 才有，官方 KernelSU v1.0.5 不支持。
#
# 钩子方式：CONFIG_KPROBES=y，KSUN 走 kprobe 钩子路径，
#            完全不需要手工修改内核源码（fs/exec.c / kernel/cred.c 等）。
#
# SUSFS（可选）：SUSFS 的 kernel-4.19 分支是 v1.5.5，其
#   10_enable_susfs_for_ksu.patch 是按官方 KernelSU 的目录结构写的
#   （kernel/sucompat.c、kernel/throne_tracker.c），
#   而 KSUN 把它们挪到了 feature/ 和 manager/，补丁大面积失败。
#   因此 SUSFS 集成默认关闭，等完成 KSUN 目录适配后再开。
#   见 docs/SUSFS-KSUN-适配.md。
set -euo pipefail

KTREE="${1:?用法: integrate.sh <内核源码目录> <nomount 目录> [susfs4ksu 目录]}"
NOMOUNT="${2:?用法: integrate.sh <内核源码目录> <nomount 目录> [susfs4ksu 目录]}"
SUSFS="${3:-}"

KSU_REPO="https://github.com/KernelSU-Next/KernelSU-Next.git"
# KernelSU-Next 的 legacy 分支：专为「非 GKI / 老内核」准备，
# 提供 CONFIG_KSU_SYSCALL_TABLE_HOOK（直接 patch sys_call_table），
# 官方说明：Intended for non-GKI kernels ... Requires kernel >= 4.17
# 注意：legacy 分支只有 kernel/ 与 uapi/，没有 manager 与 CI，
# manager 需从 dev 分支的 Release 取（版本号与 legacy 编译产物对齐，见 README）。
KSU_COMMIT="${KSUN_REF:-e5f5ec998de88b9fc43c62cff8f7ae12d3f4800a}"
# legacy 分支的 KSU 版本 = 30000 + commit_count + 289
KSU_VERSION_OFFSET=289
NOMOUNT_COMMIT="0824fe86a1c105cdf4a120b9263e00ef619a14a1"

info() { echo "  [thyme] $*"; }
die() { echo "::error::$*" >&2; exit 1; }

cd "$KTREE"

# ================= 1. KernelSU-Next =================
info "克隆 KernelSU-Next (legacy) @ $KSU_COMMIT"
rm -rf KernelSU-Next drivers/kernelsu
# 用 --filter=blob:none 保留完整历史（KSUN 版本号由 commit_count 推导），
# 同时不下载 blob，节省时间和空间
git clone --filter=blob:none "$KSU_REPO" KernelSU-Next
git -C KernelSU-Next checkout --detach "$KSU_COMMIT"
KSU_ACTUAL=$(git -C KernelSU-Next rev-parse HEAD)
[ "$KSU_ACTUAL" = "$KSU_COMMIT" ] || die "KSUN commit 不符: $KSU_ACTUAL"
KSU_COUNT=$(git -C KernelSU-Next rev-list --count HEAD)
info "  KSUN HEAD: $(git -C KernelSU-Next log --oneline -1)"
info "  KSUN version: $((30000 + KSU_COUNT + KSU_VERSION_OFFSET))"

# setup.sh 等价动作：软链 + Makefile + Kconfig
ln -sfn ../KernelSU-Next/kernel drivers/kernelsu
grep -q 'obj-$(CONFIG_KSU) += kernelsu/' drivers/Makefile || \
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
grep -q 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig || \
  sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' drivers/Kconfig
[ -L drivers/kernelsu ] || die "drivers/kernelsu 软链缺失"

# ================= 1b. 4.19 兼容性修补 =================
# KSUN legacy 面向 4.17+ 的老内核，但没考虑「4.19 已 backport 5.8 特性」的情况，
# 需要针对本机内核做少量打补丁，详见 scripts/fix-ksun-4.19.sh。
info "应用 KSUN legacy 的 4.19 兼容性修补"
bash "$(dirname "$0")/fix-ksun-4.19.sh" "$KTREE"

# ================= 2. NoMount（built-in VFS 子系统） =================
info "集成 NoMount（maxsteeel/nomount）"
# setup.sh 固定在「内核树根/NoMount」下操作，先把仓库挪到位
if [ "$NOMOUNT" != "$KTREE/NoMount" ]; then
  rm -rf "$KTREE/NoMount"
  mv "$NOMOUNT" "$KTREE/NoMount"
  NOMOUNT="$KTREE/NoMount"
fi
NM_ACTUAL=$(git -C "$NOMOUNT" rev-parse HEAD)
if [ "$NM_ACTUAL" != "$NOMOUNT_COMMIT" ]; then
  info "  切到 NoMount 目标 commit $NOMOUNT_COMMIT"
  git -C "$NOMOUNT" fetch --depth 1 origin "$NOMOUNT_COMMIT" 2>/dev/null || true
  git -C "$NOMOUNT" checkout --detach "$NOMOUNT_COMMIT" 2>/dev/null \
    || git -C "$NOMOUNT" checkout --detach FETCH_HEAD
  NM_ACTUAL=$(git -C "$NOMOUNT" rev-parse HEAD)
fi
[ "$NM_ACTUAL" = "$NOMOUNT_COMMIT" ] || die "NoMount commit 不符: $NM_ACTUAL"
bash "$NOMOUNT/kernel/setup.sh" "$NOMOUNT_COMMIT"
[ -L fs/nomount ] || die "NoMount 集成失败：fs/nomount 软链缺失"
grep -qF 'obj-$(CONFIG_NOMOUNT) += nomount/' fs/Makefile || die "fs/Makefile 未接入 NoMount"
grep -qF 'source "fs/nomount/Kconfig"' fs/Kconfig || die "fs/Kconfig 未接入 NoMount"
info "  NoMount HEAD: $(git -C "$NOMOUNT" log --oneline -1)"

# ================= 3. SUSFS（可选，默认关闭） =================
if [ -n "$SUSFS" ]; then
  info "应用 SUSFS（kernel-4.19, v1.5.5）"
  cp "$SUSFS/kernel_patches/fs/"* fs/
  cp "$SUSFS/kernel_patches/include/linux/"* include/linux/
  [ -f fs/susfs.c ] || die "fs/susfs.c 缺失"
  [ -f include/linux/susfs.h ] || die "include/linux/susfs.h 缺失"
  info "  SUSFS version: $(grep '#define SUSFS_VERSION' include/linux/susfs.h | awk -F'"' '{print $2}')"

  patch -p1 --forward --no-backup-if-mismatch \
    < "$SUSFS/kernel_patches/50_add_susfs_in_kernel-4.19.patch" || true
  find . -name '*.orig' -delete
  bash "$(dirname "$0")/fix-rejects.sh" "$KTREE"

  info "应用 SUSFS -> KernelSU-Next 补丁（目录结构需适配）"
  bash "$(dirname "$0")/fix-ksun-rejects.sh" "$KTREE/KernelSU-Next" \
    "$SUSFS/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"
fi

# ================= 4. 终验 =================
REJ=$(find . -name '*.rej' | wc -l)
info "全树残留 .rej: $REJ"
if [ "$REJ" -ne 0 ]; then
  find . -name '*.rej' -exec sh -c 'echo "== $1"; cat "$1"' _ {} \;
  die "仍有未处理的 .rej"
fi
[ -L drivers/kernelsu ] || die "drivers/kernelsu 软链缺失"
[ -L fs/nomount ] || die "fs/nomount 软链缺失"

# hook 模式自检：legacy 分支用 syscall table hook（4.19 非 GKI 专用）
grep -q 'config KSU_SYSCALL_TABLE_HOOK' KernelSU-Next/kernel/Kconfig \
  || die "KSUN legacy 分支缺少 KSU_SYSCALL_TABLE_HOOK 选项"
grep -rq 'sys_call_table' KernelSU-Next/kernel/hook/ \
  || die "KSUN legacy 分支缺少 sys_call_table patch 实现"
grep -q 'config KSU_MANUAL_HOOK' KernelSU-Next/kernel/Kconfig \
  || die "KSUN legacy 分支缺少 KSU_MANUAL_HOOK 选项（用于关闭手动 hook）"
info "✅ 集成完成：KernelSU-Next(legacy, syscall-table hook) + NoMount"
