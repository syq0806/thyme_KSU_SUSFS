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

# ---------- 4. 补全 syscall-table hook 模式缺失的两个钩子 ----------
#
# 【问题】KSUN legacy 的 hook 模式三选一（Kconfig 的 choice）：
#
#     choice
#         depends on KSU && !KSU_MANUAL_HOOK
#         default KSU_KPROBES_HOOK
#     config KSU_KPROBES_HOOK          # tracepoint + kretprobe
#     config KSU_SYSCALL_TABLE_HOOK    # 直接改 sys_call_table
#     endchoice
#
# 我们选的是 CONFIG_KSU_SYSCALL_TABLE_HOOK（4.19 非 GKI 的正解）。
# 但逐行核对 legacy 分支源码后发现，这个模式**漏掉了两个必需的钩子**：
#
#   (1) setresuid —— hook/setuid_hook.c 的 ksu_handle_setresuid()
#       kprobes 模式下由 hook_manager.c 的 syscall tracepoint 触发
#       （ksu_sys_enter_handler 里对 __NR_setresuid 的分支）；
#       syscall-table 模式下 hooks[] 里根本没有它。
#       后果：manager 永远拿不到 driver fd（setuid_hook.c 里
#       「is_uid_manager(new_uid) -> disable_seccomp() + ksu_install_fd()」
#       这条路径根本不会执行）→ 管理器连不上内核 → root 不成立。
#
#   (2) reboot —— supercall 通道
#       supercall/supercall.c 里 ksu_handle_sys_reboot() **只**被
#       reboot_handler_pre()（一个 kprobe）调用，而那个 kprobe 被
#       #ifdef KSU_KPROBES_HOOK 包着。
#       后果：supercall 通道不存在，manager 连 fd 都拿不到。
#
# 补充说明：ksu_handle_sys_reboot() 的实现存在于 supercall/supercall.c，
# 但**没有头文件声明**，所以这里同时给 supercall/supercall.h 补上声明。
#
# 【为什么不用 kprobes 模式】
# kprobes 模式本身在 4.19 上是能用的（4.19 arm64 的 syscall_trace_enter()
# 传的是真实可写的 pt_regs，且在 invoke_syscall() 之前触发），
# 但它依赖 TIF_SYSCALL_TRACEPOINT 这个**按线程**的标志：
# 只有被 ksu_set_task_tracepoint_flag() 标记过的线程，tracepoint 才会触发。
# 而开机时的批量标记走的是 kretprobe("syscall_regfunc")，
# syscall_regfunc 是 **5.10 才引入**的符号，4.19 上注册必然失败
# （init_kretprobe 返回 NULL，标记不会发生）——
# 于是 zygote 永远不被标记 → manager 启动时的 setresuid 不被捕获 → 死锁。
#
# 而 sys_call_table 的钩子是**全局、无条件**生效的，不依赖线程标记，
# 所以「把两个钩子补到 table hook 里」是 4.19 上最确定的方案。
#
# 【语义与 kprobes 模式严格对齐】
#   setresuid：old_uid = current_uid().val，new_uid = euid（与 tracepoint 版一致）
#   reboot   ：magic1/magic2/cmd/arg 分别取 PT_REGS_PARM1/2/3/SYSCALL_PARM4
#              （与 reboot_handler_pre 一致）
# 两者处理完都会继续调用原系统调用，所以正常重启、普通 setresuid 不受影响。

STH="$KSU/hook/syscall_table_hook.c"
if [ -f "$STH" ] && grep -q 'ksu_sth_setresuid' "$STH"; then
  info "syscall_table_hook.c 已补过 setresuid/reboot 钩子，跳过"
elif [ -f "$STH" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
import sys

sth = 'KernelSU-Next/kernel/hook/syscall_table_hook.c'
hdr = 'KernelSU-Next/kernel/supercall/supercall.h'


def patch(path, edits):
    s = open(path, encoding='utf-8').read()
    for old, new, what in edits:
        if old not in s:
            print(f'  [fix] ❌ {path}: 找不到锚点（{what}），补丁未应用')
            sys.exit(1)
        s = s.replace(old, new, 1)
    open(path, 'w', encoding='utf-8').write(s)


# ---------- 1) supercall.h：补 ksu_handle_sys_reboot 声明 ----------
patch(hdr, [(
    'void ksu_supercalls_init(void);\n'
    'void ksu_supercalls_exit(void);\n'
    '#endif // __KSU_H_SUPERCALL\n',
    'void ksu_supercalls_init(void);\n'
    'void ksu_supercalls_exit(void);\n'
    '\n'
    '// NOTE(thyme-4.19): syscall-table hook 模式也要用 reboot 系统调用承载 supercall，\n'
    '// 这里把实现暴露给 hook/syscall_table_hook.c。\n'
    'int ksu_handle_sys_reboot(int magic1, int magic2, unsigned int cmd,\n'
    '                          void __user **arg);\n'
    '#endif // __KSU_H_SUPERCALL\n',
    'supercall.h 声明',
)])

# ---------- 2) syscall_table_hook.c ----------
INC_OLD = '#include "runtime/ksud.h"\n'
INC_NEW = (
    '#include "runtime/ksud.h"\n'
    '// NOTE(thyme-4.19): syscall-table 模式补上 setresuid / reboot 两个钩子，\n'
    '// 原因与语义说明见本文件末尾的注释块。\n'
    '#include "hook/setuid_hook.h"\n'
    '#include "supercall/supercall.h"\n'
)

WRAP = '''// NOTE(thyme-4.19): 下面两个包装器补齐了 KSUN legacy 的 syscall-table hook 模式
// 相对 kprobes 模式缺失的两个钩子（setresuid 与 reboot）。
// 原因与语义说明见本文件末尾的注释块。

#ifdef __NR_setresuid
static long ksu_sth_setresuid(const struct pt_regs *regs)
{
	uid_t ruid = (uid_t)PT_REGS_PARM1(regs);
	uid_t euid = (uid_t)PT_REGS_PARM2(regs);
	uid_t suid = (uid_t)PT_REGS_PARM3(regs);

	// 与 kprobes 模式（hook_manager.c 的 ksu_sys_enter_handler）逐字一致：
	// old_uid 用 current_uid()，new_uid 用 **ruid（PARM1）**。
	// AOSP zygote 在 fork 子进程里调用 setresuid(uid, uid, uid)（三个参数相同，
	// 见 frameworks/base/core/jni/com_android_internal_os_Zygote.cpp），
	// 所以 PARM1/PARM2/PARM3 等价；这里仍然取 PARM1 以与上游保持一致。
	//
	// 命中 manager 时会 disable_seccomp() + ksu_install_fd()：
	//   - disable_seccomp()：Android 的 zygote 是「先装 app 域 seccomp 过滤器、
	//     再调 setresuid」（同文件 SetUpSeccompFilter() 在 setresuid 之前），
	//     所以此刻解除 seccomp 正好放行 manager 后续的 reboot supercall。
	//   - ksu_install_fd()：给 manager 进程装 [ksu_driver] 匿名 inode。
	ksu_handle_setresuid(current_uid().val, ruid);

	return ksu_sth_call_orig(__NR_setresuid, regs);
}
#endif

#ifdef __NR_reboot
static long ksu_sth_reboot(const struct pt_regs *regs)
{
	int magic1 = (int)PT_REGS_PARM1(regs);
	int magic2 = (int)PT_REGS_PARM2(regs);
	unsigned int cmd = (unsigned int)PT_REGS_PARM3(regs);
	unsigned long arg4 = (unsigned long)PT_REGS_SYSCALL_PARM4(regs);

	// supercall 通道：KSUN 用 reboot 系统调用 + 魔法值传递命令。
	// 非 KSUN 魔法的调用原样落到真正的 reboot 实现（正常重启）；
	// KSUN 魔法的调用被就地处理，随后真正的 reboot 因为 magic 不匹配
	// （或没有 CAP_SYS_BOOT）返回 -EINVAL/-EPERM，不会误重启。
	ksu_handle_sys_reboot(magic1, magic2, cmd, (void __user **)&arg4);

	return ksu_sth_call_orig(__NR_reboot, regs);
}
#endif

'''

INIT_OLD = 'void __init ksu_syscall_table_hook_init(void)\n{\n\tstruct {\n'
INIT_NEW = WRAP + INIT_OLD

HOOKS_OLD = (
    '#ifdef __NR_newfstatat\n'
    '\t\t{ __NR_newfstatat, ksu_sth_newfstatat },\n'
    '#endif\n'
    '\t};\n'
)
HOOKS_NEW = (
    '#ifdef __NR_newfstatat\n'
    '\t\t{ __NR_newfstatat, ksu_sth_newfstatat },\n'
    '#endif\n'
    '#ifdef __NR_setresuid\n'
    '\t\t{ __NR_setresuid, ksu_sth_setresuid },\n'
    '#endif\n'
    '#ifdef __NR_reboot\n'
    '\t\t{ __NR_reboot, ksu_sth_reboot },\n'
    '#endif\n'
    '\t};\n'
)

patch(sth, [
    (INC_OLD, INC_NEW, 'include 段'),
    (INIT_OLD, INIT_NEW, '两个包装器'),
    (HOOKS_OLD, HOOKS_NEW, 'hooks[] 数组'),
])

# ---------- 3) 文件末尾说明 ----------
s = open(sth, encoding='utf-8').read()
if 'why-reboot-and-setresuid' not in s:
    s += (
        '\n'
        '/* why-reboot-and-setresuid:\n'
        ' *\n'
        ' * KSUN legacy 的 syscall-table hook 模式原本只接管 execve / execveat /\n'
        ' * faccessat / newfstatat 四个系统调用（用于 sucompat 与 adb_root），\n'
        ' * 但漏掉了两个**必需**的钩子：\n'
        ' *\n'
        ' *   setresuid —— manager 拿到 driver fd 的唯一路径\n'
        ' *       （setuid_hook.c: is_uid_manager(new_uid) -> disable_seccomp()\n'
        ' *        + ksu_install_fd()）。kprobes 模式下由 syscall tracepoint 触发，\n'
        ' *       table 模式下原本没有，manager 因此连不上内核。\n'
        ' *\n'
        ' *   reboot —— supercall 通道\n'
        ' *       （supercall.c: ksu_handle_sys_reboot() 只被 reboot kprobe 调用，\n'
        ' *        而那个 kprobe 被 #ifdef KSU_KPROBES_HOOK 包着）。\n'
        ' *\n'
        ' * 两者都已在本文件补齐，语义与 kprobes 模式严格对齐。\n'
        ' * 之所以不用 kprobes 模式：它依赖按线程的 TIF_SYSCALL_TRACEPOINT 标志，\n'
        ' * 而开机时的批量标记走 kretprobe("syscall_regfunc")，\n'
        ' * syscall_regfunc 是 5.10 才有的符号，4.19 上注册必然失败，\n'
        ' * zygote 就永远不会被标记 -> manager 启动时的 setresuid 不被捕获 -> 死锁。\n'
        ' * sys_call_table 的钩子全局无条件生效，不依赖线程标记。\n'
        ' *\n'
        ' * manager 侧的完整握手链路（已对 manager APK 反汇编核实）：\n'
        ' *\n'
        ' *  1) 内核开机时扫描 /data/system/packages（throne_tracker），\n'
        ' *     按包名认出 manager 并记下它的 uid（ksu_set_manager_appid）。\n'
        ' *  2) zygote fork 出 manager 进程，子进程调用 setresuid(uid,uid,uid)\n'
        ' *     -> 本文件的 setresuid 钩子命中 is_uid_manager()\n'
        ' *        -> disable_seccomp()：Android 是「先装 app 域 seccomp 过滤器、\n'
        ' *           再调 setresuid」，此刻解除过滤器，manager 之后才能调 reboot；\n'
        ' *        -> ksu_install_fd()：装 [ksu_driver] 匿名 inode（O_CLOEXEC，\n'
        ' *           会被随后的 exec 关闭，所以 manager 还要走下面第 3 步）。\n'
        ' *  3) manager 进程内加载 libksud.so，原生调用\n'
        ' *        reboot(0xDEADBEEF, 0xCAFEBABE, 0, &fd)\n'
        ' *     -> 本文件的 reboot 钩子 -> ksu_handle_sys_reboot()\n'
        ' *        -> 命中 KSU_INSTALL_MAGIC2，task_work 把 fd 写回用户态 &fd。\n'
        ' *        此处不再受 seccomp 限制（第 2 步已解除），且不经过 exec，fd 存活。\n'
        ' *  4) manager 的 libkernelsu.so 扫描 /proc/self/fd 找到名为 [ksu_driver]\n'
        ' *     的 fd，之后全部走 ioctl(KSU_IOCTL_*) 通信。\n'
        ' *\n'
        ' * 缺任何一个钩子，manager 都会停在「未连接」。\n'
        ' */\n'
    )
    open(sth, 'w', encoding='utf-8').write(s)

print('  [fix] ✅ syscall_table_hook.c: 补上 setresuid / reboot 两个钩子')
print('  [fix] ✅ supercall.h: 补 ksu_handle_sys_reboot 声明')
PYEOF
  )
else
  info "找不到 $STH，跳过"
fi

echo "  [fix] 第 1~4 步完成（sethook 钩子已补齐）"

# ---------- 5) 补上 syscall-table 模式缺失的 ksud 初始化探测 ----------
#
# 上游 kprobes 模式靠 ksu_handle_execveat_ksud() 在 execve/execveat 时探测两件事：
#   1) /system/bin/init second_stage
#        -> apply_kernelsu_rules() + setup_ksu_cred()
#      不应用 SELinux 规则，内核连 /data/system/packages.list 都读不到，
#      track_throne() 直接 pr_err 返回，manager 永远识别不出来。
#   2) /system/bin/app_process -Xzygote
#        -> on_post_fs_data() -> ksu_observer_init()
#      注册 /data/system 的 fsnotify，是 manager 识别的唯一触发器。
#
# 但 CONFIG_KSU_SYSCALL_TABLE_HOOK 模式下，syscall_table_hook.c 只调
# ksu_handle_execveat_sucompat_user()，从不调 ksu_handle_execveat_ksud()，
# 于是内建模式（ksu_late_loaded == false）里上面两件事一次都不会发生。
#
# syscall-table 钩子拿不到内核态的 struct user_arg_ptr 数组
# （那是 fs/exec.c 的 do_execveat_common() 构造的），也拿不到 struct filename 对象；
# 而上游 kprobes 的 ksu_execve_syscall_common() 在 4.19 上又编译不过
# （它用了 5.18+ 才有的 user_arg_ptr.ptr.native）。
# 所以这里按用户态指针做等价探测：只读 filename 与 argv[1] 两个字符串。

if [ -f "$KSU/runtime/ksud_integration.c" ] && [ -f "$KSU/hook/syscall_table_hook.c" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
import sys

# ---------- A) ksud_integration.c: 新增 ksu_ksud_execve_probe() ----------
p = 'KernelSU-Next/kernel/runtime/ksud_integration.c'
s = open(p, encoding='utf-8').read()

if 'ksu_ksud_execve_probe' in s:
    print("  [fix] ksud_integration.c: ksu_ksud_execve_probe 已存在，跳过")
else:
    ANCHOR_A = "// IMPORTANT NOTE: the call from execve_handler_pre WON'T provided correct value for envp and flags in GKI version"
    if ANCHOR_A not in s:
        print("  [fix] ❌ ksud_integration.c: 找不到锚点，无法插入 ksu_ksud_execve_probe")
        sys.exit(1)

    NEW_A = '''/*
 * NOTE(thyme-4.19): 4.19 syscall-table hook 模式的 ksud 初始化探测。
 *
 * 上游 kprobes 模式靠 ksu_handle_execveat_ksud() 在 execve/execveat 时探测两件事：
 *   1) /system/bin/init second_stage
 *        -> apply_kernelsu_rules() + setup_ksu_cred()
 *      不应用 SELinux 规则，内核连 /data/system/packages.list 都读不到，
 *      track_throne() 直接 pr_err 返回，manager 永远识别不出来。
 *   2) /system/bin/app_process -Xzygote
 *        -> on_post_fs_data() -> ksu_observer_init()
 *      注册 /data/system 的 fsnotify，是 manager 识别的唯一触发器。
 *
 * 但 CONFIG_KSU_SYSCALL_TABLE_HOOK 模式下 syscall_table_hook.c 只调
 * ksu_handle_execveat_sucompat_user()，从不调 ksu_handle_execveat_ksud()，
 * 于是内建模式（ksu_late_loaded == false）里上面两件事一次都不会发生。
 *
 * syscall-table 钩子拿不到内核态的 struct user_arg_ptr 数组
 * （那是 fs/exec.c 的 do_execveat_common() 构造的），也拿不到 struct filename 对象，
 * 而上游 kprobes 的 ksu_execve_syscall_common() 在 4.19 上又编译不过
 * （它用了 5.18+ 才有的 user_arg_ptr.ptr.native）。
 * 所以这里按用户态指针做等价探测：只读 filename 与 argv[1] 两个字符串，
 * 语义与上游 ksu_handle_execveat_ksud() 的两个探测点一致。
 */
static bool ksu_4_19_read_user_str(const char __user *p, char *buf, size_t len)
{
\tif (!p || !buf || len == 0)
\t\treturn false;
\tmemset(buf, 0, len);
\tif (strncpy_from_user(buf, p, len - 1) < 0)
\t\treturn false;
\treturn true;
}

static const char __user *ksu_4_19_user_arg1(
\tconst char __user *const __user *argv_user)
{
\tconst char __user *arg = NULL;

\tif (!argv_user)
\t\treturn NULL;
\tif (get_user(arg, argv_user + 1))
\t\treturn NULL;
\treturn arg;
}

void ksu_ksud_execve_probe(const char __user *filename_user,
\t\t\t   const char __user *const __user *argv_user)
{
\tstatic bool init_second_stage_executed;
\tstatic bool first_zygote = true;
\tchar path[64];
\tchar arg1[64];

\tif (!filename_user || !argv_user)
\t\treturn;

\tif (!ksu_4_19_read_user_str(filename_user, path, sizeof(path)))
\t\treturn;

\tif (!init_second_stage_executed && !strcmp(path, "/system/bin/init")) {
\t\tif (ksu_4_19_read_user_str(ksu_4_19_user_arg1(argv_user),
\t\t\t\t\t    arg1, sizeof(arg1)) &&
\t\t    !strcmp(arg1, "second_stage")) {
\t\t\tstruct callback_head *cb;

\t\t\tpr_info("sth: init second_stage executed\\n");
\t\t\tcb = kzalloc(sizeof(*cb), GFP_ATOMIC);
\t\t\tif (cb) {
\t\t\t\tcb->func = ksu_initialize_selinux_tw_func;
\t\t\t\tif (task_work_add(current, cb, TWA_RESUME)) {
\t\t\t\t\tkfree(cb);
\t\t\t\t\tpr_warn("sth: selinux init task_work failed\\n");
\t\t\t\t}
\t\t\t} else {
\t\t\t\tpr_warn("sth: selinux init alloc failed\\n");
\t\t\t}
\t\t\tinit_second_stage_executed = true;
\t\t}
\t}

\tif (first_zygote && !strcmp(path, "/system/bin/app_process")) {
\t\tif (ksu_4_19_read_user_str(ksu_4_19_user_arg1(argv_user),
\t\t\t\t\t    arg1, sizeof(arg1)) &&
\t\t    !strcmp(arg1, "-Xzygote")) {
\t\t\tstruct task_struct *init_task;

\t\t\tpr_info("sth: exec zygote, /data prepared\\n");
\t\t\trcu_read_lock();
\t\t\tinit_task = rcu_dereference(current->real_parent);
\t\t\tif (init_task)
\t\t\t\ttask_work_add(init_task, &on_post_fs_data_cb,
\t\t\t\t\t\tTWA_RESUME);
\t\t\trcu_read_unlock();
\t\t\tfirst_zygote = false;
\t\t}
\t}
}

'''

    s = s.replace(ANCHOR_A, NEW_A + ANCHOR_A, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ ksud_integration.c: 新增 ksu_ksud_execve_probe()")

# ---------- B) syscall_table_hook.c: 在 execve / execveat 钩子里调用它 ----------
p = 'KernelSU-Next/kernel/hook/syscall_table_hook.c'
s = open(p, encoding='utf-8').read()

if 'ksu_ksud_execve_probe' in s:
    print("  [fix] syscall_table_hook.c: 已调用 ksu_ksud_execve_probe，跳过")
else:
    DECL_OLD = '#include "runtime/ksud.h"\n'
    DECL_NEW = ('#include "runtime/ksud.h"\n'
                '// NOTE(thyme-4.19): syscall-table 模式补上 ksud 初始化探测，\n'
                '// 原因与语义说明见 runtime/ksud_integration.c 里同名函数的注释。\n'
                'extern void ksu_ksud_execve_probe(const char __user *filename_user,\n'
                '\t\t\t   const char __user *const __user *argv_user);\n')

    EXECVE_OLD = ('\tlong adb_ret = 0;\n'
                  '\n'
                  '\tif (current->pid != 1 && is_init(current_cred())) {\n'
                  '\t\tksu_sth_init_exec_tracker(*filename_user);\n')
    EXECVE_NEW = ('\tlong adb_ret = 0;\n'
                  '\n'
                  '\t// NOTE(thyme-4.19): 补上 ksud 初始化探测（init second_stage / zygote）。\n'
                  '\tksu_ksud_execve_probe((const char __user *)PT_REGS_PARM1(regs),\n'
                  '\t\t\t      (const char __user *const __user *)PT_REGS_PARM2(regs));\n'
                  '\n'
                  '\tif (current->pid != 1 && is_init(current_cred())) {\n'
                  '\t\tksu_sth_init_exec_tracker(*filename_user);\n')

    EXECVEAT_OLD = ('\tlong adb_ret = 0;\n'
                    '\n'
                    '\t// New bionic maps execve to execveat(AT_FDCWD, path, argv, envp, 0)\n')
    EXECVEAT_NEW = ('\tlong adb_ret = 0;\n'
                    '\n'
                    '\t// NOTE(thyme-4.19): 补上 ksud 初始化探测（init second_stage / zygote）。\n'
                    '\tksu_ksud_execve_probe((const char __user *)PT_REGS_PARM2(regs),\n'
                    '\t\t\t      (const char __user *const __user *)PT_REGS_PARM3(regs));\n'
                    '\n'
                    '\t// New bionic maps execve to execveat(AT_FDCWD, path, argv, envp, 0)\n')

    for old, new, tag in ((DECL_OLD, DECL_NEW, 'include 段'),
                          (EXECVE_OLD, EXECVE_NEW, 'execve 钩子'),
                          (EXECVEAT_OLD, EXECVEAT_NEW, 'execveat 钩子')):
        if old not in s:
            print("  [fix] ❌ syscall_table_hook.c: 找不到锚点(%s)" % tag)
            sys.exit(1)
        s = s.replace(old, new, 1)

    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ syscall_table_hook.c: execve / execveat 钩子补上 ksu_ksud_execve_probe()")

# ---------- C) boot_event.c: 内建模式补一次主动的 manager 识别 ----------
p = 'KernelSU-Next/kernel/runtime/boot_event.c'
s = open(p, encoding='utf-8').read()

MARK_C = 'NOTE(thyme-4.19): 内建模式补一次主动的 manager 识别'
if MARK_C in s:
    print("  [fix] boot_event.c: 已补主动识别，跳过")
else:
    OLD = ('\tksu_observer_init();\n'
           "\t/* After the observer is up, so a ksud install can't slip in between. */\n")
    NEW = ('\tksu_observer_init();\n'
           '\t/*\n'
           '\t * NOTE(thyme-4.19): 内建模式补一次主动的 manager 识别。\n'
           '\t * 上游只在 late-load 分支调用 track_throne(false)；内建分支没有这一步，\n'
           '\t * 开机后 ksu_manager_appid 一直是 KSU_INVALID_APPID(-1)，\n'
           '\t * manager 一直停在「未连接」。\n'
           '\t * 正常路径是 PMS 每次开机扫描完成后重写 /data/system/packages.list，\n'
           '\t * 由 /data/system 的 fsnotify 事件被动触发 track_throne(false)；\n'
           '\t * 这里再主动做一次，把识别时点提前到 post-fs-data，\n'
           '\t * 消除「PMS 还没写 packages.list，manager 就来握手」的竞态。\n'
           '\t */\n'
           '\ttrack_throne(false);\n'
           "\t/* After the observer is up, so a ksud install can't slip in between. */\n")

    if OLD not in s:
        print("  [fix] ❌ boot_event.c: 找不到锚点")
        sys.exit(1)

    s = s.replace(OLD, NEW, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ boot_event.c: on_post_fs_data() 补一次 track_throne(false)")
PYEOF
  )
else
  info "找不到 ksud_integration.c / syscall_table_hook.c，跳过第 5 步"
fi

# ---------- 6) 修复 patch_memory.c 在 4.19 上物理地址解析必然失败 ----------
#
# 现象（真机 kernel log，决定性证据）：
#   KernelSU: sth: sys_call_table=0xffffff94eb0587a0
#   KernelSU: sth: patch syscall 221: 0xffffff94ea002894 -> 0xffffff94ea002c64
#   KernelSU: failed to find phy addr for patch dst addr 0xffffff94eb058e88
#   KernelSU: sth: patch syscall 221 failed
#   （281=execveat、48=faccessat ... 逐个同样的 failed）
#   → hooks[] 里一个都没真正写进 sys_call_table
#   → manager 拿不到 fd，界面永远「不支持 | 未集成」，su 命令不存在。
#
# 根因：phys_from_virt() 手工遍历 init_mm，靠
#       pmd_leaf() / pud_leaf() / p4d_leaf()
#   识别大页。这三个宏在 4.19 的 arm64 上**根本不存在**
#   （4.19 用的是 pmd_sect() / pud_sect()），于是所有 leaf 分支被预处理器
#   整体编译掉；而内核镜像（.text/.rodata —— sys_call_table 就在这里）在
#   CONFIG_STRICT_KERNEL_RWX=y 下是用 2MB block 映射的，落到
#       if (pmd_none(*pmd) || pmd_bad(*pmd)) goto fail;
#   而 pmd_bad() 的定义是
#       #define pmd_bad(pmd) (!(pmd_val(pmd) & PMD_TABLE_BIT))
#   对 block 描述符（bits[1:0]=00）返回 true → 必然 goto fail。
#   也就是说：只要内核镜像是 block 映射，这段代码在 4.19 上 100% 失败，
#   与机型、与配置细节都无关。
#
# 修法：patch 目标恒为 sys_call_table[] 的槽位（内核镜像地址），而 arm64 的
#   __virt_to_phys() 本身就已经用 kimage_voffset 处理镜像地址：
#       #define __virt_to_phys_nodebug(x) ({          \
#           phys_addr_t __x = (phys_addr_t)(x);       \
#           __is_lm_address(__x) ? __lm_to_phys(__x) : \
#                                  __kimg_to_phys(__x); })
#   直接用它，不需要手写页表遍历。phys_from_virt() 保留给 x86_64 分支。
if [ -f "$KSU/hook/patch_memory.c" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
p = 'KernelSU-Next/kernel/hook/patch_memory.c'
s = open(p, encoding='utf-8').read()

MARK = 'NOTE(thyme-4.19): phys_from_virt'
if MARK in s:
    print("  [fix] patch_memory.c: 物理地址解析已修复，跳过")
else:
    # 只改 aarch64 段，x86_64 段（phys_from_virt 可正常工作）保持原样
    idx = s.find('#elif defined(__x86_64__)')
    if idx < 0:
        print("  [fix] ❌ patch_memory.c: 找不到 __x86_64__ 分界")
        raise SystemExit(1)
    head, tail = s[:idx], s[idx:]

    # (a) 引入 asm/memory.h（__virt_to_phys 的定义处）
    INC_OLD = '#include "asm-generic/fixmap.h"\n'
    INC_NEW = ('#include "asm-generic/fixmap.h"\n'
               '#include <asm/memory.h>   /* NOTE(thyme-4.19): __virt_to_phys */\n')
    if INC_OLD not in head:
        print("  [fix] ❌ patch_memory.c: 找不到 fixmap.h 锚点")
        raise SystemExit(1)
    head = head.replace(INC_OLD, INC_NEW, 1)

    # (b) 插入镜像地址 → 物理地址的解析函数
    HELPER = '''/*
 * NOTE(thyme-4.19): phys_from_virt() 用 pmd_leaf()/pud_leaf()/p4d_leaf()
 * 识别大页，而这三个宏在 4.19 上不存在，leaf 分支被整体编译掉；内核镜像
 * （.rodata —— sys_call_table 就在其中）在 STRICT_KERNEL_RWX 下是 2MB block
 * 映射，于是必然落进 pmd_bad()。pmd_bad() 定义为
 * !(pmd_val(pmd) & PMD_TABLE_BIT)，对 block 描述符返回 true，于是
 * "failed to find phy addr for patch dst addr" 必然发生。
 * arm64 的 __virt_to_phys() 已用 kimage_voffset 正确处理镜像地址，直接用它。
 */
static unsigned long ksu_img_phys(unsigned long addr, int *err)
{
\tunsigned long phy;

\t*err = 0;
\tphy = (unsigned long)__virt_to_phys((phys_addr_t)addr);
\tif (!phy) {
\t\t*err = -ENOENT;
\t\treturn 0;
\t}
\treturn phy;
}

'''
    ANCHOR = 'static int ksu_patch_text_nosync(void *dst, void *src, size_t len, int flags)\n'
    if ANCHOR not in head:
        print("  [fix] ❌ patch_memory.c: 找不到 ksu_patch_text_nosync 锚点")
        raise SystemExit(1)
    head = head.replace(ANCHOR, HELPER + ANCHOR, 1)

    # (c) 把 dst 的物理地址解析换成新函数
    CALL_OLD = '    unsigned long phy = phys_from_virt(p, &phy_err);\n'
    CALL_NEW = '    unsigned long phy = ksu_img_phys(p, &phy_err);\n'
    if CALL_OLD not in head:
        print("  [fix] ❌ patch_memory.c: 找不到 phys_from_virt 调用")
        raise SystemExit(1)
    head = head.replace(CALL_OLD, CALL_NEW, 1)

    open(p, 'w', encoding='utf-8').write(head + tail)
    print("  [fix] ✅ patch_memory.c: dst 物理地址改用 __virt_to_phys()（4.19 block 映射）")
PYEOF
  )
else
  info "找不到 patch_memory.c，跳过第 6 步"
fi

# ---------- 7) 修正 zygote 探测的路径匹配（app_process64 不被 strcmp 命中） ----------
#
# 真机日志（钩子已全部装上的那一版）：
#   sth: 6/6 syscalls hooked
#   sth: init second_stage executed        <- 生效
#   （没有 "sth: exec zygote, /data prepared"）  <- 没触发
#   （没有 "Crowning manager"）                 <- 因此 manager 永远识别不出来
#
# 原因：本工程补的探测函数用 strcmp 全等比较
#       path == "/system/bin/app_process"
#   但真机上 init 执行的是
#       /system/bin/app_process64 -Xzygote /system/bin --zygote --start-system-server
#   （init.zygote64.rc 里写死的，32 位补位是 app_process32）。
#   上游的判定本来就是**前缀匹配**：
#       !memcmp(filename->name, app_process, sizeof(app_process) - 1)
#   所以这里改回前缀匹配。
#
# 这一条的影响是链式的：
#   zygote 探测不触发
#     -> on_post_fs_data() 不执行
#     -> ksu_observer_init() 不注册 /data/system 的 fsnotify
#     -> PMS 重写 /data/system/packages.list 时没有事件
#     -> track_throne(false) 只有开机那一次（还早于 PMS 写盘）
#     -> ksu_manager_appid 一直 -1 -> manager 永远「未连接」
if [ -f "$KSU/runtime/ksud_integration.c" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
p = 'KernelSU-Next/kernel/runtime/ksud_integration.c'
s = open(p, encoding='utf-8').read()

MARK = 'app_process64'
if MARK in s:
    print("  [fix] ksud_integration.c: zygote 已用前缀匹配，跳过")
else:
    OLD = ('\tif (first_zygote && !strcmp(path, "/system/bin/app_process")) {\n')
    NEW = ('\t/*\n'
           '\t * NOTE(thyme-4.19): 真机上 init 执行的是 /system/bin/app_process64\n'
           '\t * （init.zygote64.rc 写死；32 位补位是 app_process32），全等比较永远\n'
           '\t * 命中不了。上游的判定本来就是前缀匹配：\n'
           '\t *     !memcmp(filename->name, app_process, sizeof(app_process) - 1)\n'
           '\t * 这里照做，否则 on_post_fs_data() 不会执行 -> fsnotify 不注册 ->\n'
           '\t * manager 永远识别不出来。\n'
           '\t */\n'
           '\tif (first_zygote &&\n'
           '\t    !strncmp(path, "/system/bin/app_process",\n'
           '\t\t     sizeof("/system/bin/app_process") - 1)) {\n')
    if OLD not in s:
        print("  [fix] ❌ ksud_integration.c: 找不到 zygote strcmp 锚点")
        raise SystemExit(1)
    s = s.replace(OLD, NEW, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ ksud_integration.c: zygote 探测改为 app_process 前缀匹配")
PYEOF
  )
else
  info "找不到 ksud_integration.c，跳过第 7 步"
fi

# ---------- 8) 降级 handle_setresuid 的 per-call 日志（会刷爆环形缓冲区） ----------
#
# 上游 hook/setuid_hook.c 的 ksu_handle_setresuid() 第一行就是
#     pr_info("handle_setresuid from %d to %d\n", old_uid, new_uid);
# 而 setresuid 在 Android 上极其频繁（每个 app / 每个 service 启动都会调），
# 于是内核环形缓冲区被这种无价值日志持续冲刷。
#
# 实测后果：开机 1 分钟后 dmesg 里已经查不到开机那几个关键行
# （KernelSU: welcome / sth: 6/6 syscalls hooked / sth: init second_stage executed /
#  sth: exec zygote / NoMount: Loaded successfully），验证完全没法做。
#
# 这几行是排障用的，不是运行必需，降级为 pr_debug（默认不输出，
# 需要时可用 dyndbg 打开）。
if [ -f "$KSU/hook/setuid_hook.c" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
p = 'KernelSU-Next/kernel/hook/setuid_hook.c'
s = open(p, encoding='utf-8').read()

MARK = 'NOTE(thyme-4.19): handle_setresuid 每次调用都打印'
if MARK in s:
    print("  [fix] setuid_hook.c: handle_setresuid 日志已降级，跳过")
else:
    OLD = '    pr_info("handle_setresuid from %d to %d\\n", old_uid, new_uid);\n'
    NEW = ('    /*\n'
           '     * NOTE(thyme-4.19): handle_setresuid 每次调用都打印会刷爆环形缓冲区，\n'
           '     * 开机一分钟后就连 KernelSU: welcome / sth: 6/6 这些关键行都查不到了。\n'
           '     * 这些只是排障日志，降级为 pr_debug（默认不输出，需要时用 dyndbg 打开）。\n'
           '     */\n'
           '    pr_debug("handle_setresuid from %d to %d\\n", old_uid, new_uid);\n')
    if OLD not in s:
        print("  [fix] ❌ setuid_hook.c: 找不到 handle_setresuid 日志锚点")
        raise SystemExit(1)
    s = s.replace(OLD, NEW, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ setuid_hook.c: handle_setresuid 日志降级为 pr_debug")
PYEOF
  )
else
  info "找不到 setuid_hook.c，跳过第 8 步"
fi

echo "  [fix] 8. handle_setresuid 日志降级完成"

# ---------- 9. syscall-table hook 漏了 read：init.rc 注入从不发生 ----------
# KernelSU 启动 ksud 开机阶段的机制是「rc 注入」：
#   ksud_integration.c 里的 KERNEL_SU_RC 片段包含
#       on post-fs-data
#           start logd
#           exec u:r:su:s0 root -- /data/adb/ksud post-fs-data
#   它靠 hook init 读 init.rc 的那一次 read(2)，把这段内容追加到 rc 末尾，
#   由 init 自己把 ksud 拉起来。
#
# 上游有两条实现路径：
#   * kprobe 构建：sys_read 的 kprobe -> ksu_handle_sys_read()
#   * 手工 hook 构建：fs/read_write.c 里直接调 ksu_handle_vfs_read()
# 而 CONFIG_KSU_SYSCALL_TABLE_HOOK 只替换 sys_call_table 里的表项，
# 上游 hooks[] 里只有 execve / execveat / faccessat / newfstatat 四个，
# **read 不在其中** —— 两条路径都没走到，rc 注入从来没发生过。
#
# 实测后果（真机，2026-12-14）：
#   init 永远看不到那条 exec -> ksud post-fs-data 从不执行
#   -> 所有模块脚本（Zygisk Next / LSPosed / HMA）不跑、sepolicy.rule 不应用
#   -> Zygisk Next 装了也是 "Could not connect to service!"
#   反过来，内核侧（6/6 hooks、Crowning manager）和 manager 侧都正常，
#   所以 root / NoMount 一切正常，这个缺陷极难被发现。
#
# 修法：把 read 也挂进 sys_call_table，转调上游现成的 ksu_handle_sys_read()。
# is_init_rc() 第一行就是 strcmp(current->comm, "init")，非 init 进程
# 只多一次字符串比较，全局开销可忽略。
if [ -f "$KSU/hook/syscall_table_hook.c" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
p = 'KernelSU-Next/kernel/hook/syscall_table_hook.c'
s = open(p, encoding='utf-8').read()

MARK = 'NOTE(thyme-4.19): 补 read 钩子'
if MARK in s:
    print("  [fix] syscall_table_hook.c: read 钩子已存在，跳过")
else:
    # --- 9.1 声明 ksu_handle_sys_read ---
    DECL_OLD = 'typedef long (*ksu_syscall_fn_t)(const struct pt_regs *regs);\n'
    DECL_NEW = (DECL_OLD +
                '\n'
                '/*\n'
                ' * NOTE(thyme-4.19): 补 read 钩子。\n'
                ' *\n'
                ' * KernelSU 靠 hook init 读 init.rc 的那一次 read(2)，把\n'
                ' * "on post-fs-data / exec ... ksud post-fs-data" 追加进 rc，\n'
                ' * 从而启动 ksud 的开机阶段。kprobe 构建用 sys_read kprobe，\n'
                ' * 手工 hook 构建用 fs/read_write.c；sys_call_table 构建两条都不走，\n'
                ' * 结果 ksud 从不执行、所有模块脚本都不跑。\n'
                ' */\n'
                'extern void ksu_handle_sys_read(unsigned int fd);\n')
    if DECL_OLD not in s:
        print("  [fix] ❌ syscall_table_hook.c: 找不到 ksu_syscall_fn_t 锚点")
        raise SystemExit(1)
    s = s.replace(DECL_OLD, DECL_NEW, 1)

    # --- 9.2 加 read 的 wrapper ---
    WRAP_ANCHOR = 'void __init ksu_syscall_table_hook_init(void)\n'
    WRAP_NEW = ('#ifdef __NR_read\n'
                '/* NOTE(thyme-4.19): 补 read 钩子，见文件头说明 */\n'
                'static long ksu_sth_read(const struct pt_regs *regs)\n'
                '{\n'
                '\tksu_handle_sys_read((unsigned int)PT_REGS_PARM1(regs));\n'
                '\treturn ksu_sth_call_orig(__NR_read, regs);\n'
                '}\n'
                '#endif\n'
                '\n' + WRAP_ANCHOR)
    if WRAP_ANCHOR not in s:
        print("  [fix] ❌ syscall_table_hook.c: 找不到 ksu_syscall_table_hook_init 锚点")
        raise SystemExit(1)
    s = s.replace(WRAP_ANCHOR, WRAP_NEW, 1)

    # --- 9.3 挂进 hooks[] ---
    HOOK_ANCHOR = '\t} hooks[] = {\n'
    HOOK_NEW = (HOOK_ANCHOR +
                '#ifdef __NR_read\n'
                '\t\t{ __NR_read, ksu_sth_read },\n'
                '#endif\n')
    if HOOK_ANCHOR not in s:
        print("  [fix] ❌ syscall_table_hook.c: 找不到 hooks[] 锚点")
        raise SystemExit(1)
    s = s.replace(HOOK_ANCHOR, HOOK_NEW, 1)

    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ syscall_table_hook.c: 补上 read 钩子（init.rc 注入 / ksud 开机阶段）")
PYEOF
  )
else
  info "找不到 syscall_table_hook.c，跳过第 9 步"
fi

# ============================================================================
# 第 10 步：补 fstat 钩子 —— 篡改 init.rc 的 st_size，让 init 读满注入的 rc
# ============================================================================
# 第 9 步补的 read 钩子只完成了 rc 注入链路的三分之一：
#   read 钩子 -> 识别 init 读 init.rc，把该文件的 f_op 换成代理 read_proxy。
# 但 read_proxy 只在「读到 EOF」之后才追加那段 rc 内容，而 init 读 init.rc
# 之前会先 fstat(fd, &st) 拿 st_size，按这个大小去 read —— 读到原文件末尾
# （58412 字节）就停了，永远触发不到 read_proxy 的「EOF 追加」分支。
#
# 上游 kprobe 模式的完整链路是三个 hook 点协同：
#   1. sys_read  kprobe       -> ksu_handle_sys_read()    替换 f_op 为代理
#   2. sys_newfstat kretprobe -> sys_fstat_handler_post() 篡改 st_size += ksu_rc_len
#   3. 代理 read_proxy        -> init 读到「假 EOF」时追加 rc
# 其中第 2 步 hook 的是 __arm64_sys_newfstat（fstat, __NR_fstat=80），
# 而不是 newfstatat。syscall-table 模式里 newfstatat 钩子只做 sucompat
# （ksu_handle_stat 把 su 路径重定向到 sh），根本没有 fstat 的 st_size 篡改。
#
# 真机证据（2026-12-14，第 9 步刷入后）：
#   [2.162] KernelSU: read init.rc, comm: init, rc_count: 355, module_rc: 0
#   （read 钩子生效了，识别到 init.rc）
#   但之后没有任何 read_proxy: append 日志 —— 因为 init 读到 58412 就停了。
#   结果 ksud 开机阶段依然不执行，Zygisk Next 依然 "Could not connect to service!"。
#
# 修法：把 fstat（__NR_fstat）也挂进 sys_call_table，在调完原 fstat 后
# 转调上游现成的 ksu_handle_newfstat_ret()，把 init.rc 的 st_size 改成
# 原值 + ksu_rc_len + module_rc_len。ksu_handle_newfstat_ret() 内部第一行
# 就是 is_init(current_cred()) 判断，非 init 进程开销可忽略。
if [ -f "$KSU/hook/syscall_table_hook.c" ]; then
  ( cd "$KTREE" && python3 - <<'PYEOF'
p = 'KernelSU-Next/kernel/hook/syscall_table_hook.c'
s = open(p, encoding='utf-8').read()

MARK = 'NOTE(thyme-4.19): 补 fstat 钩子'
if MARK in s:
    print("  [fix] syscall_table_hook.c: fstat 钩子已存在，跳过")
else:
    # --- 10.1 声明 ksu_handle_newfstat_ret ---
    # 该函数在 ksud_integration.c 里定义但未导出到任何头文件，
    # 需要在这里手动 extern 声明。签名：
    #   void ksu_handle_newfstat_ret(unsigned int *fd, struct stat __user **statbuf_ptr);
    DECL_ANCHOR = 'extern void ksu_handle_sys_read(unsigned int fd);\n'
    DECL_NEW = (DECL_ANCHOR +
                '/* NOTE(thyme-4.19): 补 fstat 钩子。\n'
                ' * 上游 kprobe 模式靠 kretprobe 挂在 __arm64_sys_newfstat 返回后，\n'
                ' * 把 init.rc 的 st_size 改成 原值 + ksu_rc_len + module_rc_len，\n'
                ' * 这样 init 会继续读到 read_proxy 追加的那段 rc。\n'
                ' * syscall-table 模式没有这个 hook，这里手动补上。\n'
                ' */\n'
                'extern void ksu_handle_newfstat_ret(unsigned int *fd,\n'
                '                                   struct stat __user **statbuf_ptr);\n')
    if DECL_ANCHOR not in s:
        print("  [fix] ❌ syscall_table_hook.c: 找不到 ksu_handle_sys_read 声明锚点")
        raise SystemExit(1)
    s = s.replace(DECL_ANCHOR, DECL_NEW, 1)

    # --- 10.2 加 fstat 的 wrapper ---
    # 注意：arm64 上 fstat 的用户态 syscall 宏是 __NR_fstat（=80），
    # **不是** __NR_newfstat —— 后者是 x86 老名字，arm64 的
    # asm-generic/unistd.h 里只定义了 __NR_fstat / __NR_fstat64
    # （都等于 __NR3264_fstat=80）。内核符号才是 __arm64_sys_newfstat。
    # 所以这里必须用 __NR_fstat，否则 #ifdef 分支在 arm64 上被整体编译掉，
    # fstat 钩子一个都挂不上（真机实测还是 7/7 就是这个原因）。
    WRAP_ANCHOR = 'void __init ksu_syscall_table_hook_init(void)\n'
    WRAP_NEW = ('#ifdef __NR_fstat\n'
                '/* NOTE(thyme-4.19): 补 fstat 钩子，见文件头说明。\n'
                ' * 先调原 fstat，再对 init 进程的 init.rc 篡改返回的 st_size，\n'
                ' * 让 init 以为文件更大、继续读，从而触发 read_proxy 追加 rc。\n'
                ' */\n'
                'static long ksu_sth_fstat(const struct pt_regs *regs)\n'
                '{\n'
                '\tlong ret = ksu_sth_call_orig(__NR_fstat, regs);\n'
                '\tif (ret == 0) {\n'
                '\t\tunsigned int fd = (unsigned int)PT_REGS_PARM1(regs);\n'
                '\t\tstruct stat __user *statbuf =\n'
                '\t\t\t(struct stat __user *)PT_REGS_PARM2(regs);\n'
                '\t\tksu_handle_newfstat_ret(&fd, &statbuf);\n'
                '\t}\n'
                '\treturn ret;\n'
                '}\n'
                '#endif\n'
                '\n' + WRAP_ANCHOR)
    if WRAP_ANCHOR not in s:
        print("  [fix] ❌ syscall_table_hook.c: 找不到 ksu_syscall_table_hook_init 锚点")
        raise SystemExit(1)
    s = s.replace(WRAP_ANCHOR, WRAP_NEW, 1)

    # --- 10.3 挂进 hooks[] ---
    HOOK_ANCHOR = '\t} hooks[] = {\n'
    HOOK_NEW = (HOOK_ANCHOR +
                '#ifdef __NR_fstat\n'
                '\t\t{ __NR_fstat, ksu_sth_fstat },\n'
                '#endif\n')
    if HOOK_ANCHOR not in s:
        print("  [fix] ❌ syscall_table_hook.c: 找不到 hooks[] 锚点")
        raise SystemExit(1)
    s = s.replace(HOOK_ANCHOR, HOOK_NEW, 1)

    open(p, 'w', encoding='utf-8').write(s)
    print("  [fix] ✅ syscall_table_hook.c: 补上 fstat 钩子（st_size 篡改 / rc 注入闭环）")
PYEOF
  )
else
  info "找不到 syscall_table_hook.c，跳过第 10 步"
fi

echo "  [fix] 10. 全部 4.19 兼容性修补完成"
