# SUSFS × KernelSU-Next × 4.19 适配分析

> 结论先行：**SUSFS 在 KSUN legacy 分支上暂时无法启用**，本文记录已核实的事实与可行的后续路线。
> 主线交付的是 **KernelSU-Next(legacy) + NoMount**，功能上 NoMount 已能替代 MagicMount。

---

## 1. 问题定义

`simonpunk/susfs4ksu` 的 `kernel-4.19` 分支（SUSFS **v1.5.5**）提供两个补丁：

| 文件 | 作用 | 目标 |
|---|---|---|
| `50_add_susfs_in_kernel-4.19.patch` | 把 SUSFS 移植进**内核树**（`fs/susfs.c`、`include/linux/susfs*.h` 等） | 4.19 内核树 |
| `10_enable_susfs_for_ksu.patch` | 让 **KernelSU** 调用 SUSFS 的接口 | KernelSU 仓库 |

第 2 个补丁是本问题的根源。

---

## 2. 已核实的事实

### 2.1 补丁是按官方 KernelSU 的目录结构写的

`10_enable_susfs_for_ksu.patch` 涉及的文件：

```
kernel/core_hook.c          kernel/sucompat.c
kernel/throne_tracker.c     kernel/throne_tracker.h
kernel/selinux/rules.c      kernel/selinux/selinux.c
kernel/selinux/selinux.h    kernel/apk_sign.c
kernel/ksud.c
```

而 KernelSU-Next（无论 dev 主线还是 legacy 分支）的 `kernel/` 目录都是**重组过的**：

```
kernel/core/init.c              kernel/feature/sucompat.c
kernel/feature/kernel_umount.c  kernel/manager/throne_tracker.c
kernel/manager/apk_sign.c       kernel/selinux/selinux.c
kernel/hook/syscall_hook.c      kernel/runtime/ksud_integration.c
```

实测打补丁结果（`patch -p1`）：

```
kernel/selinux/rules.c    3 hunks FAILED
kernel/selinux/selinux.c  6/7 hunks FAILED
kernel/selinux/selinux.h  1 hunk FAILED
kernel/sucompat.c          文件不存在 → 4 hunks ignored
kernel/throne_tracker.c   文件不存在 → 2 hunks ignored
kernel/throne_tracker.h   文件不存在 → 1 hunk ignored
```

### 2.2 社区现成的 fix 补丁集也用不了

`WildKernels/kernel_patches` 提供 `next/susfs_fix_patches/v1.5.8` ~ `v1.5.12`，
但它们的适用对象是**旧版 KernelSU-Next（next 分支时代，v1.5.x 目录结构）**：

```
next/susfs_fix_patches/v1.5.8/fix_core_hook.c.patch   -> kernel/core_hook.c
next/susfs_fix_patches/v1.5.8/fix_ksud.c.patch         -> kernel/ksud.c
next/susfs_fix_patches/v1.5.8/fix_selinux.c.patch      -> kernel/selinux/selinux.c
next/susfs_fix_patches/v1.5.8/fix_apk_sign.c.patch     -> kernel/apk_sign.c
next/susfs_fix_patches/v1.5.12/fix_sucompat.c.patch    -> kernel/sucompat.c
```

KSUN legacy 分支也没有 `kernel/core_hook.c` / `kernel/ksud.c` 这些平铺文件了。

### 2.3 更深一层：hook API 范式已经变了

`fix_core_hook.c.patch` 和 WildKernels 的 `next/scope_min_manual_hooks_v1.4.patch`
都在给**源码内调用点**打补丁，依赖这组符号：

```c
ksu_execveat_hook
ksu_handle_execve_sucompat()
ksu_handle_execve_ksud()
ksu_handle_faccessat()
ksu_handle_stat()
ksu_handle_input_handle_event()
ksu_handle_sys_read()
```

而 KSUN legacy 分支把这套 API 换成了 syscall-table hook：

```c
// hook/syscall_hook.h
int  ksu_register_syscall_hook(int nr, ksu_syscall_hook_fn fn);
void ksu_syscall_table_hook(int nr, syscall_fn_t fn, syscall_fn_t *old);
```

grep KSUN legacy 分支全树，**没有任何 `ksu_handle_*` 符号**。

### 2.4 但 KSUN 有 `legacy` 分支，保留了手动 hook

KSUN 仓库有 `legacy` 分支与 `v3.x.y-legacy` tag，其 `kernel/Kconfig`：

```kconfig
config KSU_MANUAL_HOOK
	default y if !KPROBES
config KSU_KPROBES_HOOK
	depends on KRETPROBES && KPROBES && HAVE_SYSCALL_TRACEPOINTS
config KSU_SYSCALL_TABLE_HOOK
```

`KSU_MANUAL_HOOK` 正是「由内核源码提供 hook 调用点」的模式 ——
与 WildKernels 的 `scope_min_manual_hooks_v1.4.patch` 是同一套思路。

不过 `legacy` 分支的目录结构同样是 `feature/`、`manager/` 分层的，
**SUSFS v1.5.5 的补丁仍然不匹配**。

### 2.5 4.19 arm64 的 syscall 基础设施

| 符号 | 4.19 arm64 | KSUN legacy 用法 | 结论 |
|---|---|---|---|
| `sys_call_table` | ✅ `arch/arm64/include/asm/syscall.h:25` | `ksu_syscall_table = resolve("sys_call_table")` | ✅ 可用 |
| `syscall_fn_t` | ✅ 内核自带 typedef | KSUN 在 arm64 下不重复定义，直接复用 | ✅ 类型一致 |
| `__arm64_sys_ni_syscall` | ❌ 不存在（5.x 才引入 syscall wrapper） | 仅用于 dispatcher 路径 | ❌ 该路径不可用 |
| `__arm64_sys_prctl` 等 | ❌ 不存在 | kprobe 路径 | ❌ 该路径不可用 |

**好消息**：KSUN 的**直接 patch syscall 表**路径在 4.19 上完全可用，
ksud 的 execve hook、sucompat 都走这条。

---

## 3. 候选路线对比

| 路线 | 组合 | 可行性 | 工作量 | 备注 |
|---|---|---|---|---|
| A | KSUN legacy + NoMount | ✅ **已实测通过** | 0 | **当前主线** |
| B | KSUN legacy + SUSFS | ❌ 需重写 SUSFS↔KSUN 接口层 | 高 | SUSFS v1.5.5 的接口与 KSUN 差异过大 |
| C | KSUN `legacy` 分支 + SUSFS + `scope_min_manual_hooks` | ⚠️ 理论可行，未实测 | 中高 | 需找到 legacy 与 SUSFS v1.5.5 匹配的版本，并适配 4.19 上下文 |
| D | KSUN v1.0.x（平铺目录时代）+ SUSFS v1.5.5 + WildKernels fix | ⚠️ 理论可行 | 中 | 需要 legacy 版 manager，且需验证 metamodule |

### 路线 C 的具体待办

1. 确定 `legacy` 分支上与 SUSFS v1.5.5（2025 年初）时间匹配的 commit
2. 把 `scope_min_manual_hooks_v1.4.patch` 的上下文适配到 4.19
   （它改 `fs/exec.c`、`fs/open.c`、`fs/stat.c`、`drivers/input/input.c`、`fs/read_write.c`，
   4.19 都有这些文件，但行号与上下文不同）
3. 把 `10_enable_susfs_for_ksu.patch` 的目标文件路径重映射到 `legacy` 的目录结构
4. 用 `WildKernels/kernel_patches` 的 fix 集处理剩余 hunk
5. 完整编译 + 开机验证

---

## 4. 为什么 SUSFS 不是必须项

NoMount 本身就是为「**不挂载任何东西**」而设计的 VFS 层方案：

* 内核侧在 VFS 层做路径重定向与虚拟文件注入，不使用 overlayfs / magic mount
* 用户态与内核之间通过 Linux keyring（`add_key`）通信，不走 `/dev` 节点与 IOCTL
* 提供 UID 过滤（银行类 App、反作弊 App 可以被隔离，看到原始文件系统）
* 与只读分区（erofs）、可写分区（ext4）都兼容，因为底层分区从不被修改

也就是说，**NoMount 覆盖了 SUSFS 最主要的「路径隐藏 / 不挂载」诉求**。
SUSFS 额外提供的是更细粒度的 sus_path/sus_kstat 伪装，锦上添花。

---

## 5. 相关文件

* `scripts/integrate.sh` —— 已预留 susfs4ksu 参数入口；传第三个参数即进入 SUSFS 分支
* `scripts/fix-ksun-rejects.sh` —— SUSFS↔KSUN 的 .rej 适配入口（当前为占位，会报错退出）
* `scripts/fix-rejects.sh` —— SUSFS 4.19 内核树侧 3 个 .rej 的适配（已验证可用）
