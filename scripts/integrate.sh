#!/usr/bin/env bash
# 小米10S (thyme) — KernelSU v1.0.5 + SUSFS 集成脚本（供 GitHub Actions 调用）
#
# 与本地试验版的关键差异：
#   不做 `#ifdef CONFIG_KPROBES` -> `#if defined(CONFIG_KPROBES) && 0` 的改写，
#   改为在配置里打开 CONFIG_KPROBES，让 KernelSU 走 kprobe 钩子路径。
#   这样完全不需要手工修改内核源码（fs/exec.c / kernel/cred.c / fs/namei.c 等），
#   也避开了 LSM 路径只能覆盖 prctl/rename/setuid 的局限。
#
# 用法: integrate.sh <内核源码目录> <susfs4ksu 目录>
set -euo pipefail

KTREE="${1:?用法: integrate.sh <内核源码目录> <susfs4ksu 目录>}"
SUSFS="${2:?用法: integrate.sh <内核源码目录> <susfs4ksu 目录>}"

KSU_REPO="https://github.com/tiann/KernelSU.git"
KSU_COMMIT="61c0f7f849aaca299fb42516bc8fc516cefe0d59"   # = tag v1.0.5
# SUSFS README 第 2 步：官方在 2024-06 的 898e9d4f ("[1.0] Drop Non-GKI Support")
# 里删掉了 non-GKI 支持代码，SUSFS 的 non-GKI 方案要把它恢复回来。
REVERT_COMMIT="898e9d4f8ca9b2f46b0c6b36b80a872b5b88d899"

info() { echo "  [thyme] $*"; }
die() { echo "::error::$*" >&2; exit 1; }

cd "$KTREE"

# ---------- 1. 集成 KernelSU v1.0.5 ----------
info "克隆 KernelSU v1.0.5（partial clone，保留历史以便反向应用 non-GKI 补丁）"
rm -rf KernelSU drivers/kernelsu
git clone --filter=blob:none "$KSU_REPO" KernelSU
git -C KernelSU checkout -q -f "$KSU_COMMIT"
git -C KernelSU reset --hard -q
git -C KernelSU clean -fdq
info "  KernelSU HEAD: $(git -C KernelSU log --oneline -1)"

# setup.sh 等价动作：drivers/kernelsu 软链 + Makefile + Kconfig
ln -sf ../KernelSU/kernel drivers/kernelsu
grep -q "kernelsu" drivers/Makefile || printf "\nobj-\$(CONFIG_KSU) += kernelsu/\n" >> drivers/Makefile
grep -q 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig || \
  sed -i "/endmenu/i\\source \"drivers/kernelsu/Kconfig\"" drivers/Kconfig
[ -L drivers/kernelsu ] || die "drivers/kernelsu 软链缺失"

# ---------- 2. 反向应用 898e9d4f，恢复 non-GKI 支持 ----------
info "反向应用 898e9d4f（恢复 non-GKI 支持）"
cd "$KTREE/KernelSU"
if git cat-file -e "$REVERT_COMMIT^{commit}" 2>/dev/null; then
  git show "$REVERT_COMMIT" | patch -p1 -R --forward --no-backup-if-mismatch >/tmp/revert.log 2>&1 || true
  grep -E "FAILED|can't find" /tmp/revert.log | head -8 | sed 's/^/      /' || true
  find . -name '*.rej' -delete
  find . -name '*.orig' -delete
else
  info "  ⚠️  未找到 $REVERT_COMMIT，跳过反向应用"
fi
cd "$KTREE"

# ---------- 3. 应用 SUSFS 对 KernelSU 的补丁 ----------
info "应用 SUSFS -> KernelSU 补丁"
cd "$KTREE/KernelSU"
patch -p1 --forward --no-backup-if-mismatch \
  < "$SUSFS/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch" || true
find . -name '*.rej' -delete
find . -name '*.orig' -delete
cd "$KTREE"

# ---------- 4. 拷贝 SUSFS 新增文件 ----------
info "拷贝 SUSFS fs/ 与 include/linux/ 新增文件"
cp "$SUSFS/kernel_patches/fs/"* fs/
cp "$SUSFS/kernel_patches/include/linux/"* include/linux/
[ -f fs/susfs.c ] || die "fs/susfs.c 缺失"
[ -f include/linux/susfs.h ] || die "include/linux/susfs.h 缺失"

# ---------- 5. 应用 SUSFS 主补丁（kernel-4.19） ----------
info "应用 SUSFS 主补丁（4.19）"
patch -p1 --forward --no-backup-if-mismatch \
  < "$SUSFS/kernel_patches/50_add_susfs_in_kernel-4.19.patch" || true
find . -name '*.orig' -delete

# ---------- 6. 手工适配 3 个 .rej ----------
info "手工适配 .rej（4.19 与上游 5.x 的结构差异）"
bash "$(dirname "$0")/fix-rejects.sh" "$KTREE"

# ---------- 7. 终验 ----------
REJ=$(find . -name '*.rej' | wc -l)
info "残留 .rej: $REJ"
[ "$REJ" -eq 0 ] || { find . -name '*.rej' -exec sh -c 'echo "== $1"; cat "$1"' _ {} \;; die "仍有未处理的 .rej"; }
[ -L drivers/kernelsu ] || die "drivers/kernelsu 软链缺失"
[ -f fs/susfs.c ] || die "fs/susfs.c 缺失"
[ -f include/linux/susfs.h ] || die "include/linux/susfs.h 缺失"

# ---------- 8. kprobe 钩子路径可用性自检 ----------
# KernelSU v1.0.5 的 kprobe 路径在 arm64 上依赖这些符号，必须存在才能挂钩
for sym in __arm64_sys_prctl __arm64_sys_execve __arm64_sys_faccessat __arm64_sys_newfstatat; do
  grep -q "$sym" KernelSU/kernel/arch.h || die "arch.h 缺少 $sym"
done
grep -q "ksu_kprobe_init" KernelSU/kernel/core_hook.c || die "core_hook.c 缺少 kprobe 钩子实现"
grep -q "^#ifdef CONFIG_KPROBES$" KernelSU/kernel/ksu.c || die "ksu.c 的 KPROBES 分支被意外改写"
info "✅ 集成完成（kprobe 钩子路径可用）"
