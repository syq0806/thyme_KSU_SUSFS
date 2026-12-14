#!/usr/bin/env bash
# SUSFS -> KernelSU-Next 补丁的 .rej 适配（**尚未完成**）
#
# 现状：susfs4ksu kernel-4.19 分支（SUSFS v1.5.5）的
#       10_enable_susfs_for_ksu.patch 是按官方 KernelSU 的目录结构写的：
#           kernel/sucompat.c        → KSUN: feature/sucompat.c
#           kernel/throne_tracker.c  → KSUN: manager/throne_tracker.c
#       而 KSUN v3.4.2 又把旧式源码内调用点 API（ksu_handle_*）换成了
#       dispatcher / functable hook，因此社区现成的 WildKernels fix 补丁集
#       （v1.5.8~v1.5.12）也无法直接套用。
#
# 所以 SUSFS 集成默认关闭。需要开启时，请先完成本脚本的适配工作，
# 并同步打开 scripts/integrate.sh 中的 SUSFS 分支。
set -euo pipefail

KTREE="${1:?用法: fix-ksun-rejects.sh <KernelSU-Next 目录> <susfs 补丁路径>}"
PATCH="${2:?用法: fix-ksun-rejects.sh <KernelSU-Next 目录> <susfs 补丁路径>}"

echo "::error::SUSFS x KernelSU-Next 适配尚未完成（见 docs/SUSFS-KSUN-适配.md）"
echo "  KernelSU-Next 目录: $KTREE"
echo "  待适配补丁:        $PATCH"
echo ""
echo "  当前主线交付的是 KernelSU-Next + NoMount，NoMount 已能替代 MagicMount。"
exit 1
