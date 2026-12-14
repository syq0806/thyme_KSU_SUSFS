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

# ---------- 2. KSU_HAS_PATH_UMOUNT 探测误判 ----------
# KSUN 的 Kbuild 用「文本 grep」判断内核是否提供 path_umount：
#
#   ifeq ($(shell grep -q "int\s\+path_umount" $(srctree)/fs/namespace.c; echo $$?),0)
#   ccflags-y += -DKSU_HAS_PATH_UMOUNT
#   endif
#
# 小米10S 的 4.19 里 fs/namespace.c **确实**有 path_umount，于是 KSUN 走
# `path_umount()` 分支。但：
#   1) path_umount 在整个内核里**没有任何内部引用**（ksys_umount 自己实现了那套逻辑）；
#   2) 本工程用 clang r596125（= clang 22）+ CONFIG_LTO_CLANG 编译，
#      LTO 会把这种「模块内无人引用」的全局函数直接从 bitcode 里消掉；
#   3) 于是链接期报 `ld.lld: error: undefined symbol: path_umount`。
#
# 官方 LineageOS 内核同样用 clang 22 编、同样没有这个符号 —— 所以这不是本工程
# 引入的问题，而是 KSUN 的 grep 探测在「开了 LTO 的内核」上的固有误判。
#
# 正确条件是「该符号被 EXPORT_SYMBOL 导出」（外部模块要能链接到它）。
# 不满足时 KSUN 会自动走它自己为 <5.9 内核准备的回退路径 ksys_umount()，
# 而 ksys_umount 在 4.19 的 include/linux/syscalls.h:1147 有声明、vmlinux 里也存在。
KBUILD="$KSU/Kbuild"
if [ -f "$KBUILD" ] && grep -q 'grep -q "int\\s\\+path_umount"' "$KBUILD"; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
p = 'KernelSU-Next/kernel/Kbuild'
s = open(p, encoding='utf-8').read()
old = 'grep -q "int\\s\\+path_umount"'
new = 'grep -q "EXPORT_SYMBOL(path_umount)"'
if old in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ Kbuild: path_umount 探测改为要求 EXPORT_SYMBOL 导出")
else:
    print("  [fix] Kbuild: 未找到目标探测，跳过")
PYEOF
  )
else
  info "Kbuild 中未找到 path_umount 探测（或已处理），跳过"
fi

# ---------- 3. 说明（path_umount 的处置） ----------
# KSUN legacy 的 Kbuild 会在**编译期**用 sed 把 can_umount / path_umount
# 自动注入到 fs/namespace.c（并在 fs/internal.h 补声明），
# 然后在 feature/kernel_umount.c 里调用 path_umount() 做「尝试卸载模块」。
#
# 注入出来的 path_umount 在**内核内部没有任何引用**（ksys_umount 自己实现了一套
# 等价逻辑），而本工程用 clang r596125（= clang 22）+ CONFIG_THINLTO=y 编译：
# ThinLTO 的 PreLinkModule pass 会在编译期对每个模块做 internalize + 死符号消除，
# 「本模块内无人引用的全局函数」被直接消掉 —— 于是链接期报
#     ld.lld: error: undefined symbol: path_umount
#
# 官方 LineageOS 内核同样用 clang 22 编、同样开了 THINLTO，所以官方内核里也没有
# 这个符号 —— 这不是本工程引入的问题，而是 KSUN 的 grep 探测在「开了 LTO 的内核」
# 上的固有误判。
#
# 本脚本第 2 步把探测条件改成「该符号必须被 EXPORT_SYMBOL 导出才算可用」。
# 本机内核不满足 → KSU_HAS_PATH_UMOUNT 不定义 → KSUN 自动走它自己为 <5.9 内核
# 准备的回退路径 ksys_umount()：
#     - ksys_umount 在 4.19 的 include/linux/syscalls.h:1147 有声明、vmlinux 里也存在；
#     - arm64 的 set_fs(KERNEL_DS) 是完整实现（设 addr_limit + 打开 UAO），
#       允许 copy_from_user 访问内核地址，用法与 x86 一致；
#     - 「尝试卸载模块」功能因此照常工作。
#
# 已实测：走这条回退路径后整个内核编译 + 链接全部通过。

echo "  [fix] 4.19 兼容性修补完成"
