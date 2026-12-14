#!/usr/bin/env bash
# KernelSU-Next (legacy 分支) 在 4.19 非 GKI 内核上的兼容性修补
#
# 已知问题清单：
#   1) hook/patch_memory.c 的 copy_to_kernel_nofault fallback 宏
#      —— 小米10S 的 4.19 LineageOS 内核已 backport 真正的 copy_to_kernel_nofault，
#         KSUN 的 probe_kernel_write fallback 宏会把内核的函数声明展开坏。
#
# 用法: fix-ksun-4.19.sh <内核源码目录>
set -euo pipefail

KTREE="${1:?用法: fix-ksun-4.19.sh <内核源码目录>}"
KSU="$KTREE/KernelSU-Next/kernel"
[ -d "$KSU" ] || { echo "  [fix] KernelSU-Next 未找到，跳过"; exit 0; }

info() { echo "  [fix] $*"; }

# ---------- 1. copy_to_kernel_nofault fallback 宏 ----------
# 上游逻辑：copy_to_kernel_nofault() 在 5.8 才引入，更早的内核用 probe_kernel_write()。
# 但 4.19 LineageOS 内核已 backport：
#     include/linux/uaccess.h: long notrace copy_to_kernel_nofault(void *dst, const void *src, size_t size);
# KSUN 的 fallback 宏会把它展开成
#     long notrace probe_kernel_write((dst), (src), (size));
# 从而报 "declaration specifier missing, defaulting to 'int'"。
# 检测到内核已提供该函数时，移除 fallback 宏（改用内核自带实现）。
if grep -q 'copy_to_kernel_nofault' "$KTREE/include/linux/uaccess.h" 2>/dev/null \
   && grep -q 'KERNEL_VERSION(5, 8, 0)' "$KSU/hook/patch_memory.c" 2>/dev/null; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
import re

p = 'KernelSU-Next/kernel/hook/patch_memory.c'
s = open(p, encoding='utf-8').read()

# 匹配整个 fallback 宏块（用正则容忍空白差异）
pat = re.compile(
    r'#if\s+LINUX_VERSION_CODE\s*<\s*KERNEL_VERSION\(\s*5,\s*8,\s*0\s*\)\s*\n'
    r'#define\s+copy_to_kernel_nofault\(dst,\s*src,\s*size\)[^\n]*\\\s*\n'
    r'[ \t]*probe_kernel_write\(\(dst\),\s*\(src\),\s*\(size\)\)\s*\n'
    r'#endif\s*\n'
)
new = ("// NOTE(thyme-4.19): 本机 4.19 LineageOS 内核已 backport copy_to_kernel_nofault，\n"
       "// 上游的 probe_kernel_write fallback 宏会把内核的函数声明展开坏，故在此移除。\n")

s2, n = pat.subn(new, s, count=1)
if n:
    open(p, 'w', encoding='utf-8').write(s2)
    print("  [fix] ✅ patch_memory.c: 移除 copy_to_kernel_nofault fallback 宏")
else:
    print("  [fix] patch_memory.c: fallback 宏块未找到（可能已处理），跳过")
PYEOF
  )
else
  info "内核未提供 copy_to_kernel_nofault（或 KSUN 已无该宏），跳过"
fi

echo "  [fix] 4.19 兼容性修补完成"
