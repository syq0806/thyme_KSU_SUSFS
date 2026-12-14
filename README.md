# 小米10S (thyme) LineageOS 24 — KernelSU-Next + NoMount 内核

用 GitHub Actions 编译小米10S（thyme）的 LineageOS 24 内核，内置
**KernelSU-Next（legacy 分支）+ NoMount**。

---

## 一、为什么必须自己编译内核

小米10S 是 4.19 非 GKI 内核，**LKM（内核模块方式）这条路是死的**：

| 阻断点 | 事实 |
|---|---|
| 官方不支持 | KernelSU v0.9.0 更新日志明文：「LKM 不支持非 GKI 内核，以后也不会支持」 |
| 内核没开 kprobe | 设备 `/proc/config.gz` 里 `# CONFIG_KPROBES is not set`，`register_kprobe()` 在内核里只是个返回 `-ENOSYS` 的空壳 |
| 没有 KMI | 4.19 非 GKI 无 KMI，管理器根本找不到能用的 `kernelsu.ko` |
| NoMount 也没有 | susfs4ksu / NoMount 提供的 LKM 预编译包覆盖 5.10～6.18，**没有 4.19** |

所以只剩一条路：**把 root 方案编进内核（built-in）**。

---

## 二、为什么用 KernelSU-Next 而不是官方 KernelSU

**关键原因：NoMount 是 metamodule。**

NoMount 以 `module.prop` 里 `metamodule=true` 的形式分发，用途是
「拦截并接管其他模块的挂载过程」，从而替代 KernelSU 的 MagicMount。
而 **metamodule 机制只有 KernelSU-Next / APatch 才有**，
官方 KernelSU v1.0.5 的仓库里根本没有 metamodule 相关代码。

| | 官方 KernelSU v1.0.5 | KernelSU-Next（legacy 分支） |
|---|---|---|
| metamodule | ❌ 无 | ✅ 有 |
| 4.19 可用 | ✅（SUSFS 补丁匹配） | ✅（见下） |
| NoMount 用户态 | ❌ 装不上 | ✅ |

官方 KSU + SUSFS 4.19 确实能编译（0 rej），但那样就**用不了 NoMount**。
既然要「参考一加11」上 NoMount，就必须走 KSUN。

### KSUN 在 4.19 上的可行性

**用 KernelSU-Next 的 `legacy` 分支**（commit `e5f5ec99`）。这个分支就是 upstream
专门为「非 GKI / 老内核」维护的，其 `kernel/Kconfig` 里有一个直白的选项：

```kconfig
config KSU_SYSCALL_TABLE_HOOK
	bool "KernelSU syscall table patching hook"
	depends on ARM64 || X86_64
	help
	  Patch sys_call_table entries directly to hook syscalls without
	  kprobes or tracepoints. Intended for non-GKI kernels where kprobes
	  are unavailable or non-functional.
	  Requires kernel >= 4.17 (pt_regs-based syscall ABI).
```

> **Requires kernel >= 4.17 (pt_regs-based syscall ABI)** —— 小米10S 的 4.19 正好在范围内。

对照事实：

| 事实 | 结论 |
|---|---|
| 4.19 arm64 有 `sys_call_table`（`arch/arm64/include/asm/syscall.h:25`） | ✅ 可直接 patch |
| 4.19 arm64 自带 `typedef long (*syscall_fn_t)(const struct pt_regs *)` | ✅ 类型与 KSUN 完全一致 |
| legacy 分支的 `file_wrapper.c` 已按版本分层（`remap_file_range` 要求 ≥4.20、`iopoll` 要求 ≥5.1） | ✅ 原生兼容 4.19 |
| legacy 分支额外提供 `kernel/compat/kernel_compat.c` | ✅ 老内核 API 兜底 |

> 注：KSUN 的 `dev` / `v3.4.x` 主线**不行**——它们的 `infra/file_wrapper.c` 直接用了
> 5.x 才有的 fops 成员（`iopoll`、`remap_file_range`）与 `REMAP_FILE_DEDUP`，
> 在 4.19 上直接编译失败。legacy 分支已经把这些都做了版本判断。

### 关于 `__arm64_sys_*`（必须查证，否则会「编译通过但运行失效」）

KSUN legacy 的 `kernel/include/arch.h` 按版本选符号名：

```c
#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 16, 0)
#define SYS_EXECVE_SYMBOL "__arm64_sys_execve"
#define REBOOT_SYMBOL    "__arm64_sys_reboot"
...
#else
#define SYS_EXECVE_SYMBOL "sys_execve"
```

`__arm64_sys_*` 这套 wrapper 是 Linux 5.0 才引入的，而小米10S 是 **4.19**。
如果这棵树没有 backport，KSUN 用 kallsyms 解析这些符号时会**静默失败**——
内核能编译、能开机，但 execve hook 装不上，root 就是坏的。

**已查证结论：这棵树有 backport。**

* `arch/arm64/include/asm/syscall_wrapper.h` 存在，`CONFIG_ARCH_HAS_SYSCALL_WRAPPER=y`
* 实测 `vmlinux` 中符号齐全：

  | 符号 | 状态 |
  |---|---|
  | `__arm64_sys_execve` | ✅ |
  | `__arm64_sys_execveat` | ✅ |
  | `__arm64_sys_read` | ✅ |
  | `__arm64_sys_reboot` | ✅ |
  | `__arm64_sys_newfstat` | ✅ |
  | `__arm64_sys_setns` | ✅ |
  | `__arm64_sys_ni_syscall` | ✅ |

这同时也验证了 legacy 分支 Kconfig 里那句
`Requires kernel >= 4.17 (pt_regs-based syscall ABI)` 在本机成立：
`sys_call_table` 的表项指向的就是 `__arm64_sys_xxx`，而 KSUN 的
`syscall_fn_t` 正是 `long (*)(const struct pt_regs *)`，ABI 完全对得上。

### 三种 hook 模式的取舍

| 模式 | 说明 | 4.19 上的选择 |
|---|---|---|
| `KSU_MANUAL_HOOK` | 需要往内核源码（`fs/exec.c`、`fs/open.c`、`fs/stat.c`…）插调用点 | ❌ 关闭（改动大、易翻车） |
| `KSU_KPROBES_HOOK` | kprobe + kretprobe + tracepoint | ❌ upstream 注明「不应用于 5.10 以下内核」 |
| `KSU_SYSCALL_TABLE_HOOK` | 直接 patch `sys_call_table` 表项 | ✅ **启用** |

### legacy 分支在 4.19 上需要的额外适配

`scripts/fix-ksun-4.19.sh` 处理两处上游没覆盖的情况。

#### (1) `copy_to_kernel_nofault` fallback 宏

```c
/* KSUN legacy: kernel/hook/patch_memory.c */
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)
#define copy_to_kernel_nofault(dst, src, size)  \
	probe_kernel_write((dst), (src), (size))
#endif
```

上游假设「5.8 之前没有 `copy_to_kernel_nofault`」。但小米10S 这颗 4.19 的
LineageOS 内核**已经 backport 了真正的实现**：

```c
/* include/linux/uaccess.h:306 */
long notrace copy_to_kernel_nofault(void *dst, const void *src, size_t size);
```

宏一展开就变成 `long notrace probe_kernel_write((dst), (src), (size));`
→ `include/linux/uaccess.h:306:37: error: declaration specifier missing,
defaulting to 'int' [-Werror]`。

修补脚本检测到内核已提供该函数时，移除 fallback 宏，改用内核自带实现。

#### (2) `path_umount` 在 ThinLTO 下被消掉（**最隐蔽的一个**）

KSUN 的 `kernel/feature/kernel_umount.c` 要调 `path_umount()` 来做「尝试卸载模块」。
而这棵 4.19 内核**原本并没有** `path_umount` —— KSUN legacy 的 `kernel/Kbuild`
会在**编译期**用 `sed -i` 把它自动注入进 `fs/namespace.c`：

```make
ifneq ($(shell grep -Eq "^int path_umount" $(srctree)/fs/namespace.c; echo $$?),0)
$(info -- KSU_NEXT: adding function 'int path_umount(struct path *path, int flags);' ...)
$(shell sed -i '/^static bool is_mnt_ns_file/i $(PATH_UMOUNT)' $(srctree)/fs/namespace.c;)
endif
```

同时 `kernel_umount.c` 靠另一段 grep 决定走哪个分支：

```c
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 9, 0) || defined(KSU_HAS_PATH_UMOUNT)
	int err = path_umount(path, flags);      // 走注入进来的那个
#else
	ksys_umount(usermnt, flags);               // <5.9 的回退路径
#endif
```

**问题在于注入出来的 `path_umount` 在内核内部没有任何引用**
（`ksys_umount` 自己实现了一套等价逻辑），而本工程用
clang r596125（= clang 22.0.2）+ `CONFIG_THINLTO=y` 编译：

> ThinLTO 的 **PreLinkModule** pass 会在**编译期**对每个模块做 internalize + 死符号消除，
> 「本模块内无人引用的全局函数」被直接消掉。

于是这个函数根本没进 bitcode（`llvm-nm fs/namespace.o` 里查不到），
链接期直接报：

```
ld.lld: error: undefined symbol: path_umount
>>> referenced by kernel_umount.c:53
>>>               vmlinux.o:(umount_tw_func)
>>> did you mean: path_mount
```

**官方 LineageOS 内核同样用 clang 22 编、同样开了 THINLTO，所以官方内核里也没有这个符号。**
这不是本工程引入的问题，而是 KSUN 的 grep 探测在「开了 LTO 的内核」上的固有误判。

**修法**（`scripts/fix-ksun-4.19.sh`）：把 KSUN 的探测条件从
「源码/注入里有这个函数」改成「**这个函数被 `EXPORT_SYMBOL` 导出**」——
后者才是外部模块能真正链接到它的条件：

```make
# 原：grep -q "int\s\+path_umount"   → 有就定义 KSU_HAS_PATH_UMOUNT
# 改：grep -q "EXPORT_SYMBOL(path_umount)"  → 必须真的导出才算可用
```

本机内核不满足 → `KSU_HAS_PATH_UMOUNT` 不定义 → KSUN 自动走它自己为 <5.9 内核
准备的回退路径 `ksys_umount()`。这条路在本机是安全的：

| 依赖 | 4.19 实际情况 |
|---|---|
| `ksys_umount` 声明 | `include/linux/syscalls.h:1147` ✓ |
| `ksys_umount` 符号 | `vmlinux` 里 `T ksys_umount` ✓ |
| `set_fs(KERNEL_DS)` | arm64 上是完整实现（设 `addr_limit` + 开 UAO）✓ |
| `get_fs()` / `mm_segment_t` | `arch/arm64/include/asm/uaccess.h` ✓ |

所以「尝试卸载模块」功能照常工作，`path_umount` 走的是等价语义。

> 顺带说明为什么不能靠「关掉 ThinLTO」来绕过：内核必须与官方用**同样的编译选项**，
> 否则 `CONFIG_MODVERSIONS` 的符号 CRC 对不上，vendor 模块（rmnet/gspca）全部加载失败。

**已实测：修补后整个内核 42 个 KSUN 对象 + NoMount 全部零错误编译通过。**

#### (3) syscall-table hook 模式漏了 `setresuid` 与 `reboot`（**最致命的一个**）

KSUN legacy 的 hook 模式是三选一（Kconfig 的 `choice`）：

```kconfig
choice
	depends on KSU && !KSU_MANUAL_HOOK
	default KSU_KPROBES_HOOK
config KSU_KPROBES_HOOK          # tracepoint + kretprobe
config KSU_SYSCALL_TABLE_HOOK    # 直接改 sys_call_table
endchoice
```

4.19 非 GKI 我们选 `CONFIG_KSU_SYSCALL_TABLE_HOOK`。**但逐行核对 legacy 源码后发现，
这个模式只接管了 4 个系统调用（execve / execveat / faccessat / newfstatat），
漏掉了两个**必需**的钩子**：

| 漏掉的钩子 | 作用 | 后果 |
|---|---|---|
| `setresuid` | manager 拿到 driver fd 的唯一路径：`setuid_hook.c` 里 `is_uid_manager(new_uid)` → `disable_seccomp()` + `ksu_install_fd()` | manager 连不上内核 → **root 完全不成立** |
| `reboot` | supercall 通道：`supercall.c` 的 `ksu_handle_sys_reboot()` **只**被 `reboot_handler_pre()`（一个 kprobe）调用，而那个 kprobe 被 `#ifdef KSU_KPROBES_HOOK` 包着 | supercall 通道不存在 → manager 连 fd 都拿不到 |

kprobes 模式下这两个钩子分别由 syscall tracepoint（`__NR_setresuid` 分支）和
reboot kprobe 提供，所以 kprobes 模式是完整的；**table 模式是半成品**。

> 这个缺陷极其隐蔽：内核能编译、能启动、`dmesg` 里能看到
> `KernelSU: welcome to KernelSU version 33327`，但**装上 manager 后它永远显示
> 「未连接」**，`su` 也用不了 —— 所有静态检查都发现不了，只有真机才暴露。

**为什么不用 kprobes 模式**：它依赖 `TIF_SYSCALL_TRACEPOINT` 这个**按线程**的标志，
只有被 `ksu_set_task_tracepoint_flag()` 标记过的线程 tracepoint 才会触发。
而开机时的批量标记走 `kretprobe("syscall_regfunc")` —— `syscall_regfunc` 是
**5.10 才引入**的符号，4.19 上注册必然失败（`init_kretprobe()` 返回 NULL），
于是 zygote 永远不会被标记 → manager 启动时的 `setresuid` 不被捕获 → 死锁。

（4.19 arm64 的 tracepoint 机制本身是好的：`syscall_trace_enter()` 传的是真实可写的
`pt_regs`，且在 `invoke_syscall()` 之前触发。问题只出在「谁来设置那个按线程的标志」。）

**所以采取的方案**：`scripts/fix-ksun-4.19.sh` 第 4 步把这两个钩子补进
`hook/syscall_table_hook.c`，复用现成的 `ksu_sth_patch()` / `ksu_sth_call_orig()` 机制，
语义与 kprobes 模式严格对齐：

```c
#ifdef __NR_setresuid
static long ksu_sth_setresuid(const struct pt_regs *regs)
{
	uid_t ruid = (uid_t)PT_REGS_PARM1(regs);
	uid_t euid = (uid_t)PT_REGS_PARM2(regs);
	uid_t suid = (uid_t)PT_REGS_PARM3(regs);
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
	ksu_handle_sys_reboot(magic1, magic2, cmd, (void __user **)&arg4);
	return ksu_sth_call_orig(__NR_reboot, regs);
}
#endif
```

`sys_call_table` 的钩子**全局无条件生效**，不依赖线程标记，这才是在 4.19 上确定的方案。

补上后 `hooks[]` 有 6 项，运行时日志应为 `sth: 6/6 syscalls hooked`。
处理完都会继续调用原系统调用，所以正常重启、普通 `setresuid` 完全不受影响
（KSUN 魔法的 reboot 调用会落到真正的 reboot 实现，因 magic 不匹配 / 无
`CAP_SYS_BOOT` 返回 `-EINVAL`/`-EPERM`，不会误重启）。

**已实测**：本地用 CI 同款 clang r596125 重新编译通过（`EXIT=0`），
`vmlinux` 里 `ksu_sth_setresuid` / `ksu_sth_reboot` / `ksu_handle_sys_reboot` /
`ksu_handle_setresuid` / `__arm64_sys_reboot` / `__arm64_sys_setresuid` 六个符号齐全，
这六项也是流水线里的硬校验。

> `setresuid` 的第二个参数取 **`PT_REGS_PARM1`（ruid）**，与 kprobes 模式的参考实现
> （`hook_manager.c` 的 `ksu_sys_enter_handler`）**逐字一致**。
> AOSP zygote 调的是 `setresuid(uid, uid, uid)`，三个参数相同，
> 所以 PARM1/PARM2/PARM3 实际等价，但对齐上游可以消除一切疑虑。
>
> `PT_REGS_PARM*` 不是内核自带的宏 —— KSUN 在
> `KernelSU-Next/kernel/include/arch.h` 里自己定义了一套
> （arm64：PARM1/2/3 = `regs[0]`/`regs[1]`/`regs[2]`，第 4 个参数是 `regs[3]`）。

> ⚠️ **校验这一步本身踩过 SIGPIPE 的坑**：最初写成
> `echo "$nmout" | grep -qE " [tT] ${sym}"`，在 GitHub runner 上
> （bash 默认 `set -o pipefail`）一旦 grep 命中就提前退出，
> 上游 `echo` 收到 SIGPIPE → 管道返回 141 → 被误判成「符号缺失」。
> 更坑的是**逻辑正好反了**：真缺符号时 grep 会读完整个输入、返回 1，反而判为通过。
> 现在改成 `llvm-nm > out/vmlinux.nm` 后 `grep -q out/vmlinux.nm`，不经过管道。
> 同样的坑在 `strings "$img" | grep -q` 上也踩过一次。

#### (4) syscall-table 模式从不调用 `ksu_handle_execveat_ksud()`（**第二个致命缺陷**）

上游 kprobes 模式靠 `ksu_handle_execveat_ksud()`（`runtime/ksud_integration.c`）
在每次 `execve`/`execveat` 时探测两件**开机必需**的事：

| 探测点 | 触发动作 | 不做会怎样 |
|---|---|---|
| `/system/bin/init second_stage` | `apply_kernelsu_rules()` + `setup_ksu_cred()` | **SELinux 规则从未应用** → 内核连 `/data/system/packages.list` 都读不到 → `track_throne()` 直接 `pr_err` 返回 → manager 永远识别不出来 |
| `/system/bin/app_process -Xzygote` | 给 init 加 task_work → `on_post_fs_data()` → `ksu_observer_init()` | **`/data/system` 的 fsnotify 从未注册** → manager 识别的唯一触发器不存在 |

而 `hook/syscall_table_hook.c` 的 `ksu_sth_execve()` / `ksu_sth_execveat()`
**只调 `ksu_handle_execveat_sucompat_user()`，从不调 `ksu_handle_execveat_ksud()`**：

```c
static long ksu_sth_execveat(const struct pt_regs *regs)
{
	...
	} else {
		ksu_handle_execveat_sucompat_user(filename_user, __NR_execveat, regs);
	}                      // ← 没有 ksu_handle_execveat_ksud()
	return ksu_sth_call_orig(__NR_execveat, regs);
}
```

于是**内建模式**（`ksu_late_loaded == false`，即 `core/init.c` 的 `else` 分支）
里，上面两件事一次都不会发生。这个缺陷和 (3) 一样隐蔽：内核照样编译、照样启动、
`dmesg` 一切正常，但 manager 永远停在「未连接」。

> 为什么不能直接复用上游的 `ksu_handle_execveat_ksud()`：
> 它要求 `struct filename *`（内核对象）和 `struct user_arg_ptr *`（内核态的
> argv 数组，由 `fs/exec.c` 的 `do_execveat_common()` 构造）。
> syscall-table 钩子两样都拿不到 —— 只有用户态的裸指针。
> 而上游 kprobes 的 `ksu_execve_syscall_common()` 虽然手工构造了这两个结构，
> 但它用的是 `user_arg_ptr.ptr.native`，那是 **5.18+** 的定义，
> 4.19 的 `struct user_arg_ptr` 只有 `{ void __user *ptr; unsigned long len; }`，
> 在 4.19 上**根本编译不过**（所以它被 `#ifdef KSU_KPROBES_HOOK` 包着）。

**采取的方案**：`scripts/fix-ksun-4.19.sh` 第 5 步新增 `ksu_ksud_execve_probe()`，
按用户态指针做**等价探测**（只读 `filename` 与 `argv[1]` 两个字符串），
语义与上游的两个探测点一一对应：

```c
/* /system/bin/init second_stage */
if (!init_second_stage_executed && !strcmp(path, "/system/bin/init")) {
	if (!strcmp(arg1, "second_stage")) {
		cb->func = ksu_initialize_selinux_tw_func;   /* apply_kernelsu_rules + setup_ksu_cred */
		task_work_add(current, cb, TWA_RESUME);
		init_second_stage_executed = true;
	}
}

/* /system/bin/app_process -Xzygote */
if (first_zygote && !strcmp(path, "/system/bin/app_process")) {
	if (!strcmp(arg1, "-Xzygote")) {
		init_task = rcu_dereference(current->real_parent);   /* init */
		task_work_add(init_task, &on_post_fs_data_cb, TWA_RESUME);
		first_zygote = false;
	}
}
```

然后在 `ksu_sth_execve()` / `ksu_sth_execveat()` 里调用它。
`ksu_ksud_execve_probe` 也是流水线里的硬校验符号之一。

#### (5) 内建模式开机没有主动的 manager 识别（**第三个缺陷，竞态**）

`core/init.c` 里 `track_throne(false)`（完整识别）**只在 late-load 分支**被调用：

```c
if (ksu_late_loaded) {
	...
	ksu_boot_completed = true;
	track_throne(false);        // ← 只有这里
} else {
	ksu_syscall_hook_manager_init();
	ksu_allowlist_init();
	ksu_throne_tracker_init();
	ksu_ksud_init();
	ksu_preinit_init();
	ksu_file_wrapper_init();
	// ← 没有 track_throne
}
```

内建模式（我们）走 `else` 分支，完整识别只能靠
`/data/system` 的 fsnotify 事件被动触发（`pkg_observer.c` 监听 packages.list 的
`FS_CREATE`/`FS_MOVED_TO`），而 `on_boot_completed()` 里调的 `track_throne(true)`
是 **prune 模式**，不做识别。

这条链路的正常时序是：

```
init second_stage ──> apply_kernelsu_rules()          （SELinux 规则就位）
        │
        v
zygote exec       ──> on_post_fs_data() ──> ksu_observer_init()   （fsnotify 就位）
        │
        v
PMS 扫描完成      ──> 重写 /data/system/packages.list
        │              （LineageOS 24 的 Settings.writeLPr() → writePackageListLPr()，
        │               PackageManagerService.java L2635，每次开机必写）
        v
fsnotify 事件      ──> track_throne(false) ──> 认出 manager ──> ksu_set_manager_appid(uid)
        │
        v
manager 启动       ──> reboot supercall ──> is_manager() 成立 ──> 拿到 fd ──> root 成立
```

时序上是成立的，但**中间有一段依赖 PMS 行为**：万一 PMS 这一轮没重写
packages.list，识别就永远不会发生，manager 握手直接失败。

**采取的方案**：第 5 步同时在 `boot_event.c` 的 `on_post_fs_data()` 里
（`ksu_observer_init()` 之后）主动补一次 `track_throne(false)`，
把识别时点从「PMS_READY 之后」提前到「post-fs-data」，
消除「PMS 还没写 packages.list，manager 就来握手」的竞态。

> **关于 `/data/system/packages.list` 是否还在（已查实）**：
> 这是 manager 识别的数据源，必须确认 Android 17 上它没被废弃。
> 直接拉 LineageOS 的 `android_frameworks_base` 分支 `lineage-24.2`
> （= LineageOS 24 / Android 17）的 `services/core/java/com/android/server/pm/Settings.java`：
>
> * L791 `mPackageListFilename = new File(mSystemDir, "packages.list");` —— 仍在
> * L3414 `void writePackageListLPr()` / L3418 `writePackageListLPr(int creatingUserId)` —— 仍在
> * L3534 `writePackageListLPrInternal()` —— 仍在
> * `PackageManagerService.java` L2635 在 package scanning 之后调 `writeSettingsLPrTEMP()`
>   → `mSettings.writeLPr()` → `writePackageListLPr()`，**每次开机必写**
>
> 行格式也与 KSUN 的解析器逐字一致（`<包名> <uid> <0|1> <数据目录> <seinfo> <gids> ...`），
> KSUN 取前两列（包名 + uid），其余字段截断也不影响。

##### manager 侧的握手链路（已对 manager APK 逐字节反汇编核实）

要确认这两个钩子真的够，必须先搞清 manager 到底怎么跟内核对话。
把 `KernelSU_Next_manager_uapi6.apk` 解开后：

* `lib/arm64-v8a/libkernelsu.so`（13.8 KB，manager 的 JNI）导出 27 个
  `Java_com_rifsxd_ksunext_Natives_*`，**里面没有 `setresuid`**；
* `lib/arm64-v8a/libksud.so`（8.4 MB）里能直接找到
  `mov w8, #0x8e`（142 = `__NR_reboot`）+ `svc #0`，
  紧挨着 `0xDEADBEEF` / `0xCAFEBABE` 两个魔数；
* APK 里**没有独立的 ksud 可执行文件**，只有 `libksud.so` ——
  说明 ksud 是被 manager 进程**在进程内加载**的。

于是完整链路是：

| 步 | 谁做 | 做什么 | 依赖哪个钩子 |
|---|---|---|---|
| 1 | 内核 | 开机扫描 `/data/system/packages`（`throne_tracker`），按包名认出 manager，记下它的 uid（`ksu_set_manager_appid`） | — |
| 2 | 内核 | zygote fork 出 manager 进程，子进程调 `setresuid(uid,uid,uid)` → 命中钩子 → `disable_seccomp()` + 装 `[ksu_driver]` fd | **`setresuid`** |
| 3 | manager | 进程内 `libksud.so` 调 `reboot(0xDEADBEEF, 0xCAFEBABE, 0, &fd)` → 内核 `ksu_handle_sys_reboot()` → `task_work` 把 fd 写回用户态 | **`reboot`** |
| 4 | manager | `libkernelsu.so` 的 `scan_driver_fd()` 扫 `/proc/self/fd` 找到名为 `[ksu_driver]` 的 fd，之后全部走 `ioctl(KSU_IOCTL_*)` | — |

第 2 步的 `disable_seccomp()` 不是可选项。AOSP 的 zygote 在
`core/jni/com_android_internal_os_Zygote.cpp` 里是**先装 app 域的 seccomp 过滤器、
再调 `setresuid`**：

```cpp
SetUpSeccompFilter(uid, is_child_zygote);      // 先装 seccomp
if (setresuid(uid, uid, uid) == -1) { ... }     // 后切 uid
```

所以此刻解除 seccomp，正好放行第 3 步的 `reboot` supercall ——
**少了 `setresuid` 钩子，第 3 步会被 seccomp 拦掉；
少了 `reboot` 钩子，第 3 步根本没人应答。两个缺一不可。**

`is_manager()` 的判定是 `ksu_manager_appid == current_uid().val % 100000`，
`allowed_for_su()` = `is_manager() || ksu_is_allow_uid_for_current(uid)`，
所以第 3 步里 `ksu_handle_sys_reboot()` 的
`current_uid().val != 0 && !allowed_for_su()` 这个前置检查也能过。

##### manager 与内核的 ABI 兼容性（已逐项核对）

| 项 | legacy 内核 | dev @ `b810f4c6` manager | 结论 |
|---|---|---|---|
| `KERNEL_SU_UAPI_VERSION` | `#define ... 6` | `static const __u32 ... = 6` | ✅ 相等 |
| `KSU_INSTALL_MAGIC1/2` | `0xDEADBEEF` / `0xCAFEBABE` | 同 | ✅ |
| `struct ksu_get_info_cmd` | 4 个 `__u32` | 同 | ✅ 布局一致 |
| `KSU_IOCTL_*` 号 | 1–22、98、99 | 同（dev 多一个 `CHECK_FASTBOOTD`=23，legacy 不支持只会返回 `-EINVAL`） | ✅ |
| `uapi/app_profile.h` 等其余头 | — | 仅差一行 SPDX 注释 | ✅ |

`uapi/supercall.h` 两边的差异只有「`#define` vs `static const __u32`」这种写法差别，
数值全部相同 —— 所以 **uapi 数字相等就足够**，不需要额外的 ABI 适配。

> manager 侧还留了一条 `prctl(0xDEADBEEF, 2, &version, &flags, &result)`
> 的兜底路径（`legacy_get_info()`），legacy 内核**没有**实现 prctl 版 supercall。
> 但那条路径只在「拿不到 fd」时才会走，而第 3 步成功就有 fd、走 ioctl 正常通路，
> 所以不影响。

#### (6) `patch_memory.c` 的物理地址解析在 4.19 上必然失败（**第四个缺陷，真机才暴露**）

前五个缺陷修完后，真机日志给出了这一行 —— 六个补丁**一个都没成功**：

```
KernelSU: sth: sys_call_table=0xffffff94eb0587a0
KernelSU: sth: patch syscall 221: 0xffffff94ea002894 -> 0xffffff94ea002c64
KernelSU: failed to find phy addr for patch dst addr 0xffffff94eb058e88
KernelSU: sth: patch syscall 221 failed
```

（221=execve、281=execveat、48=faccessat、79=newfstatat、147=setresuid、142=reboot 逐个同样失败）

`patch_memory.c` 的 `phys_from_virt()` 手工遍历 `init_mm`，靠三个宏识别大页：

```c
#if defined(p4d_leaf) ... #endif
#if defined(pud_leaf) ... #endif
#if defined(pmd_leaf) ... #endif
if (pmd_none(*pmd) || pmd_bad(*pmd))
    goto fail;
```

**这三个宏在 4.19 的 arm64 上都不存在**（4.19 用的是 `pmd_sect()` / `pud_sect()`），
于是所有 leaf 分支被预处理器整体编译掉。而内核镜像（`.text` / `.rodata`，
`sys_call_table` 就在 `.rodata`）在 `CONFIG_STRICT_KERNEL_RWX=y` 下是 **2MB block 映射**，
`pmd_bad()` 的定义是

```c
#define pmd_bad(pmd) (!(pmd_val(pmd) & PMD_TABLE_BIT))
```

对 block 描述符（`bits[1:0] = 00`）返回 **true** → 必然 `goto fail`。

> 换句话说：**只要内核镜像是 block 映射，这段代码在 4.19 上 100% 失败**，
> 与机型、与具体配置细节无关。上游大概只在 5.x GKI（4KB 页映射 rodata）上验证过。

修法：patch 目标恒为 `sys_call_table[]` 的槽位（内核镜像地址），
而 arm64 的 `__virt_to_phys()` 本身就已经用 `kimage_voffset` 处理镜像地址：

```c
#define __virt_to_phys_nodebug(x) ({                     \
    phys_addr_t __x = (phys_addr_t)(x);                  \
    __is_lm_address(__x) ? __lm_to_phys(__x) :           \
                           __kimg_to_phys(__x); })
```

直接用它，不再手写页表遍历（`phys_from_virt()` 保留给 x86_64 分支）。
对应 `fix-ksun-4.19.sh` 第 6 步。

#### (7) zygote 探测用 `strcmp` 全等，命中不了 `app_process64`（**第五个缺陷**）

第 6 步修完后 6 个钩子全部装上：

```
sth: 6/6 syscalls hooked
sth: init second_stage executed
```

但 **`sth: exec zygote` 没有出现**，manager 也一直不 Crowning。原因：
真机上 init 执行的是

```
/system/bin/app_process64 -Xzygote /system/bin --zygote --start-system-server
```

（`init.zygote64.rc` 里写死的；32 位补位是 `app_process32`），
而我们补的探测函数写的是 `strcmp(path, "/system/bin/app_process")` 全等。
上游的判定本来就是**前缀匹配**：

```c
!memcmp(filename->name, app_process, sizeof(app_process) - 1)
```

这条的影响是**链式**的，非常隐蔽：

```
zygote 探测不触发
  -> on_post_fs_data() 不执行
  -> ksu_observer_init() 不注册 /data/system 的 fsnotify
  -> PMS 重写 /data/system/packages.list 时没有事件
  -> track_throne(false) 只剩开机那一次（还早于 PMS 写盘）
  -> ksu_manager_appid 一直 -1 -> manager 永远「不支持 | 未集成」
```

改成前缀匹配后，完整链路一次打通（真机实测）：

```
sth: 6/6 syscalls hooked
sth: init second_stage executed
sth: exec zygote, /data prepared
Crowning manager: com.rifsxd.ksunext(uid=10173)
install fd for manager: 10173
```

对应 `fix-ksun-4.19.sh` 第 7 步。

#### (8) syscall-table 模式漏了 `read`：ksud 开机阶段从不执行（**第六个缺陷，装 Zygisk 才暴露**）

这个缺陷的隐蔽程度比前五个都高 —— **root 完全正常、NoMount 完全正常、manager 显示「工作中」，
但所有模块脚本一个都不跑**。

KernelSU 启动 `ksud` 开机阶段的机制是 **rc 注入**。`runtime/ksud_integration.c` 里有一段：

```c
static const char KERNEL_SU_RC[] =
    "\n"
    "on post-fs-data\n"
    "    start logd\n"
    "    exec u:r:" KERNEL_SU_DOMAIN ":s0 root -- " KSUD_PATH " post-fs-data\n"
    "\n"
    "on nonencrypted\n"
    "    exec ... -- " KSUD_PATH " services\n"
    ...
```

它**不是**靠 execve 改写，而是靠 hook init 读 `init.rc` 的那一次 `read(2)`，
把上面这段追加到 rc 内容末尾，让 init 自己去 exec ksud（见 `read_proxy()` /
`ksu_apply_init_rc_proxy()` / `ksu_handle_sys_read()`）。

上游有两条实现路径：

| 构建模式 | read 拦截方式 |
|---|---|
| kprobe（GKI） | `sys_read` 的 kprobe → `ksu_handle_sys_read(fd)` |
| 手工 hook（非 GKI 源码改） | `fs/read_write.c` 里直接调 `ksu_handle_vfs_read()` |

而 `CONFIG_KSU_SYSCALL_TABLE_HOOK` 是**第三条路** —— 只替换 `sys_call_table` 里的表项。
上游 `hooks[]` 里只有 4 个：

```c
{ __NR_execve, ... }, { __NR_execveat, ... },
{ __NR_faccessat, ... }, { __NR_newfstatat, ... }
```

**`read` 不在其中**，两条 read 拦截路径都没走到。于是：

```
init 读 init.rc        -> 没人往里面追加 KERNEL_SU_RC
                       -> init 永远看不到 "exec ... ksud post-fs-data"
                       -> ksud post-fs-data 从不执行
                       -> sepolicy.rule 不应用、模块脚本一个不跑
                       -> Zygisk Next / LSPosed / HMA 全部不可用
```

真机证据（2026-12-14，这台 thyme）：

```
# ksud 自己的日志目录，停在上一次手动触发的时刻，说明开机没跑
/data/adb/ksu/log/dmesg.log   2026-12-14 16:39
/data/adb/ksu/log/logcat.log  2026-12-14 16:39

# modules_update 里的新模块始终没合并，/data/adb/modules/<id>/ 只有 module.prop + update
/data/adb/modules/zygisksu/{module.prop, update}
/data/adb/modules_update/zygisksu/{bin/,post-fs-data.sh,sepolicy.rule,...}

# Zygisk Next 自己诊断
$ cd /data/adb/modules/zygisksu && ./bin/zygiskd status
err:❌ Could not connect to service!

# 而内核侧一切正常
KernelSU: sth: 6/6 syscalls hooked
KernelSU: sth: init second_stage executed
KernelSU: Crowning manager: com.rifsxd.ksunext(uid=10173)
KernelSU: install fd for manager: 10173
```

**为什么极难发现**：root 是纯内核侧（sucompat + supercall），manager 识别是 fsnotify，
NoMount 是 `CONFIG_NOMOUNT=y` 内建 —— 三者全都不依赖 ksud。只有装 Zygisk / LSPosed
这种「必须靠模块脚本在开机早期拉守护进程」的东西才会撞上。

**修法**：把 `read` 也挂进 `sys_call_table`，转调上游现成的 `ksu_handle_sys_read()`：

```c
static long ksu_sth_read(const struct pt_regs *regs)
{
	ksu_handle_sys_read((unsigned int)PT_REGS_PARM1(regs));
	return ksu_sth_call_orig(__NR_read, regs);
}
```

性能上完全可接受 —— `is_init_rc()` 的第一行就是 `strcmp(current->comm, "init")`，
非 init 进程只多一次字符串比较就返回。

修好后 `sth: 6/6` 会变成 **`sth: 7/7`**，这也是 `verify-ksun.sh` 现在用来判定
「模块阶段是否真的在跑」的标志。

对应 `fix-ksun-4.19.sh` 第 9 步。

#### (9) 补了 `read` 还不够：缺 `fstat` 的 st_size 篡改，rc 注入仍不闭环（**第七个缺陷，真机才暴露**）

第 8 条补的 `read` 钩子只完成了 rc 注入链路的**三分之一**。刷入真机后日志是：

```
[2.162] KernelSU: read init.rc, comm: init, rc_count: 355, module_rc: 0
```

`read init.rc` 出现了，说明 `read` 钩子确实命中、`f_op` 也确实被换成了代理 `read_proxy`。
但之后**再也没有任何 `read_proxy: append` 日志**，ksud 开机阶段依旧不执行。

根因藏在 init 读文件的流程里。上游 kprobe 模式的 rc 注入是**三个 hook 点协同**：

| # | hook 点 | 作用 |
|---|---|---|
| 1 | `sys_read` kprobe | 识别 init 读 init.rc，把该文件的 `f_op` 换成代理 `read_proxy` |
| 2 | `sys_newfstat` kretprobe | 在 fstat 返回后把 `st_size` 篡改成 `原值 + ksu_rc_len` |
| 3 | 代理 `read_proxy` | init 读到「假 EOF」时，追加 KERNEL_SU_RC 内容 |

Android init 读 init.rc 用的是 libbase 的 `ReadFileToString`：先 `fstat(fd, &st)` 拿
`st_size`（58412 字节），再按这个大小去 `read`。**如果第 2 步不把 st_size 改大，
init 读到 58412 字节就停了，`read_proxy` 的「读到 EOF 就追加」分支永远触发不到。**

而 kprobe 模式 hook 的是 `__arm64_sys_newfstat`（`fstat`，`__NR_fstat`=80），
**不是** `newfstatat`。syscall-table 模式的 `newfstatat` 钩子只做 sucompat
（`ksu_handle_stat` 把 su 路径重定向到 sh），根本没有 fstat 的 st_size 篡改逻辑。
所以上游这套 syscall-table 模式自始至终就没实现过完整的 rc 注入。

**修法**：把 `fstat` 也挂进 `sys_call_table`，先调原 fstat，再转调上游现成的
`ksu_handle_newfstat_ret()`（它在 `ksud_integration.c` 里定义但没导出头文件，需手动
extern）：

```c
static long ksu_sth_fstat(const struct pt_regs *regs)
{
	long ret = ksu_sth_call_orig(__NR_fstat, regs);
	if (ret == 0) {
		unsigned int fd = (unsigned int)PT_REGS_PARM1(regs);
		struct stat __user *statbuf = (struct stat __user *)PT_REGS_PARM2(regs);
		ksu_handle_newfstat_ret(&fd, &statbuf);
	}
	return ret;
}
```

`ksu_handle_newfstat_ret()` 内部第一行就是 `is_init(current_cred())` 判断，非 init
进程只多一次判断就返回，全局开销可忽略。

> ⚠️ **注意宏名**：arm64 上 fstat 的用户态 syscall 宏是 `__NR_fstat`（=80），
> **不是** `__NR_newfstat`（后者是 x86 老名字，arm64 的 `asm-generic/unistd.h` 里
> 根本没有定义，只定义了 `__NR_fstat` / `__NR_fstat64`，都等于 `__NR3264_fstat`=80）。
> 内核符号才是 `__arm64_sys_newfstat`。用错宏名会让 `#ifdef __NR_newfstat` 分支在
> arm64 上被整体编译掉，fstat 钩子一个都挂不上——真机实测 `sth:` 还是 7/7 就是这个坑。

修好后 `sth: 7/7` 会变成 **`sth: 8/8`**。闭环成功的标志是开机日志里出现：

```
read init.rc, comm: init, rc_count: 355, module_rc: 0
sys_newfstat: adding ksu_rc_len: 58412 -> 58767    <- fstat 篡改生效
read_proxy: append ...                               <- init 读到假 EOF，追加 rc
```

对应 `fix-ksun-4.19.sh` 第 10 步。

---

## 三、三条铁律（缺一条就变砖）

### 1. 内核源码 commit 必须钉死

```
LineageOS/android_kernel_xiaomi_sm8250 @ 6b34d24765327d746074c8e53b5ad0d24a51acc7
```

这是设备**当前正在运行**的 commit。不一致 → 结构体布局不同 → 全部 vendor 模块崩。

### 2. 版本串必须与设备 `/proc/version` 完全一致

设备实测：

```
Linux version 4.19.325-cip136-st20-perf-g6b34d2476532 (root@7e48aa63425d) ...
```

做法：写 `.scmversion` 钉死 `-g6b34d2476532`。
4.19 的 `scripts/setlocalversion` 会优先读 `.scmversion` 并直接短路整个 scm_version 逻辑，
所以集成补丁造成的 dirty 状态**不会**追加 `-dirty` 后缀。

CI 里有一道硬校验：`make kernelrelease` 的输出必须等于
`4.19.325-cip136-st20-perf-g6b34d2476532`，不等就直接 `::error::` 失败。

> **已从原厂 boot.img 里直接验证过**（`magiskboot unpack` 出来的官方内核）：
> `Linux version 4.19.325-cip136-st20-perf-g6b34d2476532 (root@7e48aa63425d) (Android (15071444, +pgo, +bolt, +lto, +mlgo, based on r596125) clang version 22.0.2 …)`
> —— 版本串与编译器与本工程的构建**逐字一致**。

> 版本串不一致的后果：vermagic 不匹配 → vendor 模块（rmnet / gspca）加载失败
> → **无移动数据、无 WiFi**，但手机能开机，很难查。

### 3. 编译器必须和官方一致

设备官方内核是用 **clang r596125（clang 22.0.2）** 编译的：

```
Android (15071444, +pgo, +bolt, +lto, +mlgo, based on r596125) clang version 22.0.2
```

因为 `CONFIG_MODVERSIONS=y`，vendor 模块里记录了每个导入符号的 **CRC 校验值**。
这个 CRC 由 `genksyms` 从**预处理后的源码**算出 —— 编译器版本不同，宏展开/内建函数
行为就可能不同，CRC 就会变，模块直接拒绝加载。

所以 CI 固定使用：

```
https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/android17-release/clang-r596125.tar.gz
```

并在配置生成后校验 `CONFIG_CC_VERSION_TEXT` 里含 `r596125`，不符即失败。

---

## 四、配置基底：复现 LineageOS 官方构建流程

不用自己拼 defconfig，而是**完整复现 LineageOS 编译内核时的合并过程**：

```
vendor/kona-perf_defconfig          (基线)
+ vendor/debugfs.config
+ vendor/xiaomi/sm8250-common.config
+ vendor/xiaomi/thyme.config
+ configs/ksun-nomount.config         (本工程新增)
```

这四个官方片段都直接来自内核仓库本身（`arch/arm64/configs/vendor/`），
所以 CI 永远跟着上游走，不会和 LineageOS 的更新脱节。

**已本地逐行 diff 验证**：用 CI 同款 clang r596125 复现合并结果，与设备实测
`/proc/config.gz`（6538 行）相比，**只有 14 行差异**，全部属于：

* 编译器版本项（`CONFIG_CC_VERSION_TEXT` / `CLANG_VERSION` / `AS_VERSION` /
  `LLD_VERSION` / `CC_HAS_AUTO_VAR_INIT_ZERO_*`）；
* 我们主动添加的 `CONFIG_KSU*` / `CONFIG_KPROBES*` / `CONFIG_NOMOUNT` 条目。

其余 6524 行**完全一致**。

`configs/thyme-los24.config` 一并留在仓库里，作为「设备实测 ground truth」的存档。

> 本地用 clang 11 复现时差异是 24 行（多出编译器版本项）；
> 换成 CI 的 clang 22（r596125）后自动收敛到 14 行。
> 复现脚本：`scripts/local-check-config.sh` 与 `scripts/full-ci-check.sh`。

> 注意 `CONFIG_KSU` 依赖 `CONFIG_KPROBES && CONFIG_EXT4_FS`。
> 设备原生内核**没有开 KPROBES**，本工程主动打开（KSUN 的 Kconfig 依赖它，
> 且部分功能需要）。这不破坏 vendor 模块 ABI —— vermagic 不含编译器/配置指纹。

---

## 五、NoMount 集成

NoMount（`maxsteeel/nomount`）是**内置的 VFS 路径重定向子系统**，
作用是替代 MagicMount：不挂载任何东西，直接在 VFS 层做路径重定向与虚拟文件注入。
内核与用户态之间通过 Linux keyring（`add_key`）通信，不走 `/dev` 节点和 IOCTL。

集成方式（`scripts/integrate.sh`）：

```bash
git clone https://github.com/maxsteeel/nomount.git NoMount
git -C NoMount checkout --detach 0824fe86a1c105cdf4a120b9263e00ef619a14a1
bash NoMount/kernel/setup.sh 0824fe86...
```

setup.sh 会做三件事：
`fs/nomount` 软链 → `fs/Makefile` 加 `obj-$(CONFIG_NOMOUNT) += nomount/` →
`fs/Kconfig` 加 `source "fs/nomount/Kconfig"`。

**已实测**：
* `fs/nomount/nomount.o` 在 4.19 上零错误编译通过（496 KB）；
* KSUN 内核侧 **42 个对象文件全部编译通过**；
* 完整 `make Image` 成功，产物 54 MB，`vmlinux` 里可见 `ksu_syscall_table_hook_init`、
  `anon_ksu_ioctl`、`__ksu_is_allow_uid` 等 484 个 KSU 相关符号；
* Image 内嵌自报版本串 `KernelSU: welcome to KernelSU version 33327`，
  以及 `NoMount: Loaded successfully`。

用户态模块：`NoMount-v2.3.1-release-785.zip`（0.56 MB），CI 会作为产物一起下载。
装法：内核刷好、KSUN 管理器装好后，把这个 zip 丢给 KSU 管理器安装。

### 为什么 4.19 不需要（也不能）加载 .ko

NoMount 的用户态模块里带了 `lkm/nomount-android{12..17}-{5.10..6.18}.ko` 一堆预编译模块，
**但没有任何一个匹配 4.19**。这不但不是问题，反而是**必须如此**：

模块脚本 `common.sh` 的探测逻辑是「先问内核，再决定要不要加载 .ko」：

```sh
ensure_lkm_loaded() {
    ...
    if "$LOADER" version >/dev/null 2>&1; then
        _lock_release; return 0        # 内核已内建 -> 直接用，什么都不加载
    fi
    klog "Loading LKM..."
    if ! load_ko "$MODDIR/lkm/nomount.ko"; then    # 内核没内建 -> 才去加载 .ko
        disable_module "❌ Kernel not patched or module failed to load"
```

而 `nm version` 的成功与否，**完全取决于内核有没有注册 `nomount` 这个 key type**：

```c
// userspace/src/nm.h
static noinline int nm_send_payload(struct nm_payload *payload) {
    payload->status = INT_MIN;
    unsigned long ptr = (unsigned long)payload;
    long ret = syscall(SYS_add_key, "nomount", "trigger", &ptr, sizeof(ptr), -1);
    return payload->status == INT_MIN ? (ret < 0 ? -errno : -EIO) : payload->status;
}
```

内核没内建 NoMount → `add_key` 返回 `-ENOKEY` → `status` 仍是 `INT_MIN` → 返回负 errno
→ `nm version` 失败 → 脚本转去加载 `.ko` → 4.19 无匹配 `.ko` → 模块自禁。

反过来说，只要内核内建了（我们 `CONFIG_NOMOUNT=y`），`nm version` 一定成功，
`.ko` 那条路径根本不会被走到。

CI 里那行 `NoMount: Loaded successfully` 就是最强的证据 —— 它是在
`register_key_type()` **成功之后**才打印的：

```c
static int __init nomount_init(void) {
    int ret = register_key_type(&nm_key_type);
    if (ret) nm_err("Failed to register key type (err: %d)\n", ret);
    else      nm_info("Loaded successfully\n");
}
```

所以 Image 里只要能搜到这行字符串，就等于「key type 已注册」，等于「设备上 `nm version` 可用」。

### 内核侧用 master、用户态用 v2.3.1 发布版，为什么安全

CI 的内核侧拉的是 nomount master（`0824fe86`，2026-12-02），
而用户态模块是发布版 v2.3.1（`dcd77d03e9`，2026-11-19），中间差 18 个 commit。
逐项核对过，**协议层没有任何变化**：

| 检查项 | 结论 |
|---|---|
| `userspace/src/nm.c` | 两版**逐字节相同** |
| `userspace/src/nm.h` | 只差 3 处 symlink-loop 处理（用户态自身 bug 修复），无协议改动 |
| `struct nm_payload` 布局 | 不变（`magic/cmd/target_uid/status/arg1/data_size/buffer[4068]`，`sizeof == 4096`）|
| `enum nm_cmd` 命令集 | 不变（13 个命令，含 `NM_CMD_GET_VERSION`）|
| `key_type` 结构（name/preparse/instantiate）| 不变，`.name = "nomount"` |
| `nm_key_preparse()` | 两版完全相同 |
| `nm_process_payload()` | 语义完全相同（`NM_CMD_GET_LIST` 只是重构成 helper）|
| `NM_MAGIC_SIG` | 不变（`0x4E4F4D4F554E54` = "NOMOUNT"）|

而且 `ACTION_VERSION` **只把内核返回的版本串打印出来，没有任何版本比对**：

```c
case ACTION_VERSION: {
    payload->cmd = NM_CMD_GET_VERSION;
    if (nm_send_payload(payload) == 0) {
        payload->buffer[payload->data_size++] = '\n';
        print_strn(payload->buffer, payload->data_size);
        exit_code = 0;
    }
```

所以内核报 `v2.3.1 (803)`、用户态是 v2.3.1，都无所谓。

### 4.19 的 statx backport 适配（master 已处理）

nomount master 的 `d0b73f0e` 提交处理了「pre-4.11 但 backport 了 statx 的内核」：

```c
// kernel/src/Makefile
ifeq ($(shell grep -qE 'vfs_getattr_nosec([^;]*,){3}' $(srctree)/include/linux/fs.h 2>/dev/null && echo 1 || echo 0),1)
ccflags-y += -DNM_HAS_GETATTR_REQUEST_MASK
endif
```

LineageOS 的 4.19 树正好属于这一类 —— `include/linux/fs.h:3275`：

```c
extern int vfs_getattr_nosec(const struct path *, struct kstat *, u32, unsigned int);
```

所以 `NM_HAS_GETATTR_REQUEST_MASK` 会被定义，nomount 走 4 参的 `nm_getattr` /
`vfs_getattr_nosec()`，与内核原型一致。**这一点是 master 独有的**
（v2.3.1 只按 `LINUX_VERSION_CODE` 判断），所以内核侧留在 master 是对的。

### 管理器 APK 从哪来

**KernelSU-Next 的 legacy 分支只有 `kernel/` 与 `uapi/`，没有 manager 源码、也没有 CI。**
所以 CI 从 dev 分支的 GitHub Release 取官方 manager APK。

版本号是刻意对齐过的：

| | 版本号 |
|---|---|
| 本工程编出的 legacy 内核 | **33327**（= 30000 + commit_count 3038 + 289）|
| v3.4.2 官方 manager | **33355** |

legacy 分支的版本公式 `30000 + count + 289` 就是为了让 legacy 内核报出的版本号
**贴近**当前正式 manager 的版本号，从而通过 manager 的「内核版本过旧，请更新」检查
（manager 的 `MINIMAL_SUPPORTED_KERNEL = 33188`，我们的 33327 通过）。

### uapi 版本必须严格相等（**另一个隐蔽的坑**）

manager 除了内核版本号，还有第二个版本号 —— uapi：

```kotlin
// manager/app/src/main/java/com/rifsxd/ksunext/Natives.kt
val isFullFeatured: Boolean
    get() = isManager && kernelUAPIVersion == managerUAPIVersion && com.rifsxd.ksunext.ui.util.rootAvailable()
```

**是严格相等，不是「向下兼容」。** 各处的 uapi 实际是：

| 来源 | `KERNEL_SU_UAPI_VERSION` |
|---|---|
| **legacy 分支（本工程的内核）** | **6** |
| dev @ v3.4.2 tag（官方 release 的 manager） | **5** |
| dev @ HEAD（当前） | 7 |

也就是说，**官方 v3.4.2 release 的 manager 与本工程的内核对不上**，
`isFullFeatured()` 会是 false，manager 底部导航里「需要 root 的入口」会被隐藏
（Metamodule / Module 页面本身仍能进，但体验是降级的）。

两边的常量都能从源码/二进制里直接读出来核对：

```c
// legacy 分支 uapi/supercall.h
#define KERNEL_SU_UAPI_VERSION 6
// dev 分支 uapi/supercall.h
static const __u32 KERNEL_SU_UAPI_VERSION = 5;
```

manager 那边则在 `lib/<abi>/libkernelsu.so` 里，是个返回常量的 JNI 函数：

```
$ llvm-objdump -d libkernelsu.so | grep -A2 getManagerUAPIVersion
00000000000014af <Java_com_rifsxd_ksunext_Natives_getManagerUAPIVersion>:
    14af: 6a 05          pushq $0x5     ← 官方 v3.4.2 是 5
    14b1: 58            popq  %rax
    14b2: c3            retq
```

**解决办法**：用 uapi=6 的 manager 构建 —— 即 KSUN 官方 CI 在 commit `b810f4c6e78b`
（2026-12-06，那一刻 dev 的 uapi 还是 6）上编出来的
`KernelSU_Next_v3.4.2-405-gb810f4c6_33760-release.apk`。
它的签名证书与内核期望也完全一致（size=998 / `79e59011…821bf7`）。

这个 APK 已经托管在本仓库的 `ksun-manager-uapi6` Release 里（Release 不过期，
CI 用自己的 `github.token` 就能取），CI 优先从那里下载。

流水线里两道硬校验：

* `scripts/apk_cert_hash.py` —— 证书 (size, sha256) 必须等于内核 `kernel/Kbuild`
  里的 `KSU_NEXT_MANAGER_SIZE` / `KSU_NEXT_MANAGER_HASH`（期望值直接从源码读）；
* `scripts/check_manager_uapi.py` —— 解析 APK 里的 `libkernelsu.so`，
  解出 `getManagerUAPIVersion` 的立即数，必须等于内核 `uapi/supercall.h` 里的
  `KERNEL_SU_UAPI_VERSION`。

---

## 六、SUSFS 状态（暂未启用）

SUSFS 在 kernel-4.19 分支上的版本是 **v1.5.5**，其
`10_enable_susfs_for_ksu.patch` 是按**官方 KernelSU 的目录结构**写的：

```
kernel/sucompat.c        → KSUN 里是 feature/sucompat.c
kernel/throne_tracker.c  → KSUN 里是 manager/throne_tracker.c
```

而 KSUN 重组了目录结构，导致该补丁大面积失败（selinux / sucompat /
throne_tracker / core_hook 全部 hunk 失配）。

社区现成的 `WildKernels/kernel_patches` 只提供 v1.5.8 ~ v1.5.12 的 fix 补丁集
（面向旧版 KSUN 的 `ksu_handle_*` 手动 hook API），而 KSUN legacy 分支的 hook 体系是
dispatcher/functable hook，不再暴露那套源码内调用点 API。

**因此当前版本先交付「KSUN + NoMount」主线**，SUSFS 适配单独进行，
完成后作为可选开关打开（`scripts/integrate.sh` 已预留 susfs4ksu 参数入口）。

> 功能上 NoMount 与 SUSFS 有重叠（都在做路径隐藏/重定向），
> 且 NoMount 正是为了替代 MagicMount 而生。缺 SUSFS 不影响 root 与模块管理。

---

## 七、用法

1. GitHub Actions → `Build thyme kernel (KernelSU-Next + NoMount)` → **Run workflow**
2. 产物（在 **Release** 页下载，四个都在）：
   * `AK3_thyme_KSUN_NoMount.zip` —— AnyKernel3 直刷包（recovery 刷，只动 boot）
   * `Image` —— 裸内核
   * `manager.apk` —— KernelSU-Next 管理器
   * `NoMount-v2.3.1-release-785.zip` —— NoMount 用户态 metamodule
3. 刷入（二选一，见下）

### 路径 A：`fastboot flash boot`（推荐，不依赖 TWRP）

需要原厂 `boot.img` 作为模板。本机已有：

```
F:\小米10s刷lineageos\02-LineageOS24\los-boot-img\boot.img
```

打包脚本（WSL 里跑）：

```bash
bash scripts/get-magiskboot.sh          # 首次：下载 magiskboot
export MAGISKBOOT=~/kernel/thyme-ksu/tools/magiskboot

bash scripts/pack-boot.sh \
  <CI 产出的 Image> \
  '/mnt/f/小米10s刷lineageos/02-LineageOS24/los-boot-img/boot.img' \
  ~/kernel/thyme-ksu/bootimg/boot_ksun.img
```

脚本用 `magiskboot unpack -h` → 替换 `kernel` → `magiskboot repack`，
**boot 头（header v3 / pagesize 4096 / os_version 17.0.0 / 内嵌 vbmeta）全部沿用原厂**。

**已实测**：
* 回读新 boot.img 里的 kernel，sha256 与源 Image **完全一致**；
* ramdisk.cpio 解压后 sha256 **与原厂完全一致**（`1b895c03…`），只有 gzip 压缩率微差；
* 新 boot.img 里的内核 version 串为
  `4.19.325-cip136-st20-perf-g6b34d2476532`，与设备当前一致。

刷入：

```bash
adb reboot bootloader
fastboot flash boot boot_ksun.img
fastboot reboot
```

### 路径 B：recovery 刷 AK3 包

```bash
fastboot flash boot AK3_thyme_KSUN_NoMount.zip
```

需要 TWRP 等支持 AnyKernel3 的第三方 recovery。**只动 boot 分区，不碰 dtbo/vendor_boot。**

> AK3 打包流程也已在本地复刻验证（`scripts/local-check-ak3.sh`）：
> 产出的 zip 里 `Image.gz` 解压后与内核 sha256 一致，`BLOCK=boot;`、`device.name1=thyme`。

### 刷机前必读

* **不要刷 dtbo.img**。本工程虽然会产出 dtbo，但设备上现有的 LineageOS dtbo 是已验证可用的；
  部分第三方构建的 dtbo 会造成屏幕手势失效。
* 本机是 4.19 传统 boot，**没有 init_boot 分区**，无需处理。
* 刷之前先备份：`fastboot flash boot backup_boot.img`
* **别忘 vbmeta**：原厂 `vbmeta.img` 也在同一目录（`los-boot-img/vbmeta.img`）。
  若设备处于 AVB verification 状态且刷入后卡在开机logo，用它一并刷：
  `fastboot flash vbmeta vbmeta.img`（注意这会关闭验证，仅在必要时使用）。
* 刷完立刻验证：
  ```
  adb shell cat /proc/version    # 必须仍是 4.19.325-cip136-st20-perf-g6b34d2476532
  adb shell lsmod | grep -E "rmnet|gspca"   # vendor 模块必须正常加载
  ```

### 刷完后的 root 验证

```bash
adb shell dmesg | grep -iE "KernelSU|NoMount"     # 应看到 "KernelSU: welcome to KernelSU version 33327"
                                                  # 与 "NoMount: Loaded successfully"
adb shell su -c id                                # 装好 manager 并授权后应返回 uid=0
```

> 注意：KSUN legacy 走的是 **supercall** 机制 —— 内核用 `anon_inode_getfile()` 建一个
> 匿名 inode，把 fd 通过一个魔法 syscall 交给用户态，**没有 `/dev/ksu` 这样的设备节点**。
> 所以别去 `ls /dev/ksu`，那是找不到的。

把 `manager.apk` 装到手机上，打开后如果显示「内核版本」为 **33327**，
说明 manager 与内核握手成功（这正是 legacy 版本公式要对齐到 33355 附近的原因）。
随后在 manager 里安装 `NoMount-v2.3.1-release-785.zip` 即可启用 NoMount。

> manager 装不上/提示未授权，八成是签名证书对不上。
> 内核只认 `KSU_NEXT_MANAGER_HASH` 指定的那张证书。本工程用的官方 v3.4.2 release APK
> 证书是 size=998、sha256=`79e59011…821bf7`，与内核期望逐字一致；
> 本地可随时用 `scripts/apk_cert_hash.py manager.apk --kbuild <kernel/Kbuild>` 复核。

NoMount 装好后可以这样确认它是**内建**模式而不是在硬加载 .ko：

```bash
adb shell dmesg | grep -i nomount      # 应有 "NoMount: Loaded successfully"
adb shell su -c /data/adb/modules/nomount/bin/nm version
                                        # 应打印内核侧的版本串，且不报错
```

`nm version` 成功即证明内核的 `nomount` key type 已注册，
用户态不需要（也无法）加载任何 `.ko`。

---

## 八、目录结构

```
.github/workflows/build-kernel.yml   编译流水线
scripts/integrate.sh                 KSUN(legacy) + NoMount 集成
scripts/fix-ksun-4.19.sh             KSUN legacy 在 4.19 上的三处兼容性修补
                                     （copy_to_kernel_nofault 宏 / path_umount 导出 /
                                      补上 table hook 缺失的 setresuid+reboot 钩子）
scripts/fix-rejects.sh               手工适配 SUSFS 4.19 补丁的 3 个 .rej（SUSFS 阶段用）
scripts/fix-ksun-rejects.sh          SUSFS ↔ KSUN 适配占位（SUSFS 阶段用）
scripts/pack-boot.sh                 用 magiskboot 把 Image 塞进原厂 boot.img（WSL 里跑）
scripts/get-magiskboot.sh            下载 magiskboot（Magisk v31+ 从 APK 里取）
scripts/check-boot-pack.sh           校验打包后的 boot.img（内核 sha256 / ramdisk 等价性）
scripts/local-check-ak3.sh           本地复刻 CI 的 AK3 打包并校验 zip 内容
scripts/full-ci-check.sh             本地完整复刻 CI 全流程（干净 out + 同款 clang）
scripts/local-check-config.sh        本地复刻 CI 的配置生成流程并与设备 config 对比
scripts/local-check-legacy.sh        本地完整编译验证（KSUN + NoMount）
scripts/local-iter.sh                增量编译快速迭代
scripts/trigger-ci.sh                用本机 PAT 触发 / 查询 GitHub Actions
scripts/watch-ci.sh                  轮询 CI 各步骤状态
scripts/cancel-ci.sh                 取消指定的 CI run
scripts/apk_cert_hash.py             按内核 apk_sign.c 的算法算 APK 签名证书 (size, sha256)
scripts/apk_cert_probe.py            诊断工具：穷举证书位置读法，用来校准 apk_cert_hash.py
scripts/check_manager_uapi.py        校验 manager 的 uapi 版本与内核是否一致（解析 libkernelsu.so）
scripts/pick_manager_asset.py        从 release 元信息里挑该用的 manager APK
scripts/get-ksun-manager.sh          从 nightly.link 下载 uapi=6 的 KSUN manager
configs/ksun-nomount.config          KSUN / NoMount 配置片段（CI 实际使用）
configs/thyme-los24.config           设备实测内核配置（存档，用于核对配置漂移）
docs/SUSFS-KSUN-适配.md               SUSFS × KernelSU-Next 的适配可行性分析
```

### 流水线自检点（任一不过直接失败）

| 阶段 | 检查 |
|---|---|
| 拉 clang | `--version` 必须含 `r596125` |
| 集成 | 残留 `.rej` 必须为 0；`drivers/kernelsu` 与 `fs/nomount` 软链必须在；`fs/Makefile`/`fs/Kconfig` 已接入 NoMount；KSUN 必须含 `KSU_SYSCALL_TABLE_HOOK` 与 `sys_call_table` 实现 |
| 配置 | `CONFIG_KSU=y` / `CONFIG_KSU_SYSCALL_TABLE_HOOK=y` / `CONFIG_NOMOUNT=y` / `CONFIG_KPROBES=y` |
| 版本串 | `make kernelrelease` == `4.19.325-cip136-st20-perf-g6b34d2476532` |
| 编译器 | `CONFIG_CC_VERSION_TEXT` 含 `r596125` |
| 产物 | `out/include/config/kernel.release` == 期望值 |
| 编入校验 | Image 里必须能找到 `KernelSU: welcome to KernelSU version <n>` 与 `NoMount: Loaded successfully` |
| hook 完整性 | `vmlinux` 里必须有 `ksu_sth_setresuid` / `ksu_sth_reboot` / `ksu_handle_sys_reboot` / `ksu_handle_setresuid` / `__arm64_sys_reboot` / `__arm64_sys_setresuid`（缺任何一个 manager 都拿不到 fd，root 不成立）|
| manager 签名 | `manager.apk` 的证书 (size, sha256) 必须等于内核 `kernel/Kbuild` 里的 `KSU_NEXT_MANAGER_SIZE` / `KSU_NEXT_MANAGER_HASH`（期望值直接从源码读，上游改常量也会被挡住）|
| manager uapi | `manager.apk` 的 `managerUAPIVersion` 必须等于内核 `uapi/supercall.h` 里的 `KERNEL_SU_UAPI_VERSION`（legacy = 6），否则 manager 降级 |
| Release 资产 | `AK3_thyme_KSUN_NoMount.zip` + `Image` + `manager.apk` + `NoMount-*-release-*.zip` 四个都要在 Release 里 |
