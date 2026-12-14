# 小米10S (thyme) LineageOS 24 — KernelSU-Next + NoMount 内核

用 GitHub Actions 编译小米10S（thyme）的 LineageOS 24 内核，内置
**KernelSU-Next（KSUN）v3.4.2 + NoMount**。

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

| | 官方 KernelSU v1.0.5 | KernelSU-Next v3.4.2 |
|---|---|---|
| metamodule | ❌ 无 | ✅ 有 |
| 4.19 可用 | ✅（SUSFS 补丁匹配） | ✅（见下） |
| NoMount 用户态 | ❌ 装不上 | ✅ |

官方 KSU + SUSFS 4.19 确实能编译（0 rej），但那样就**用不了 NoMount**。
既然要「参考一加11」上 NoMount，就必须走 KSUN。

### KSUN 在 4.19 上的可行性（已实测）

KSUN v3.4.2 的 syscall hook 机制不是 kprobe，而是**直接 patch 系统调用表**：

```c
// KernelSU-Next/kernel/hook/arm64/syscall_hook.c:209
ksu_syscall_table = (syscall_fn_t *)ksu_resolve_symbol_for_functable_hook("sys_call_table");
```

* 4.19 arm64 **有** `sys_call_table`（`arch/arm64/include/asm/syscall.h:25`）✓
* 4.19 arm64 **自带** `typedef long (*syscall_fn_t)(const struct pt_regs *regs);` ✓
  —— KSUN 在 arm64 下不重新定义该类型，直接复用内核的，类型完全对得上 ✓
* 派发器（dispatcher）路径依赖 `__arm64_sys_ni_syscall`（5.x 才有），4.19 上不可用；
  但**直接 patch 表项**的路径完全可用，KSUN 的 ksud/execve/sucompat 走的就是这条 ✓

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

**已本地逐行 diff 验证**：合并结果与设备实测 `/proc/config.gz`（6538 行）
相比，**只有 44 行差异**，全部属于：

* 编译器版本项（`CONFIG_CC_VERSION_TEXT` / `CLANG_VERSION` / `AS_VERSION` /
  `LLD_VERSION` / `CC_HAS_AUTO_VAR_INIT_ZERO_*`）—— CI 用同款 r596125 即自动对齐；
* 我们主动添加的 `CONFIG_KSU*` / `CONFIG_NOMOUNT` 条目。

其余 6494 行**完全一致**。

`configs/thyme-los24.config` 一并留在仓库里，作为「设备实测 ground truth」的存档。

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

**已实测：`fs/nomount/nomount.o` 在 4.19 上零错误编译通过**（496 KB），
KSUN 内核侧对象也全部编译通过。

用户态模块：`NoMount-v2.3.1-release-785.zip`（0.56 MB），CI 会作为产物一起下载。
装法：内核刷好、KSUN 管理器装好后，把这个 zip 丢给 KSU 管理器安装。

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
（面向旧版 KSUN 的 `ksu_handle_*` 手动 hook API），而 KSUN v3.4.2 已经改成
dispatcher/functable hook，不再暴露那套源码内调用点 API。

**因此当前版本先交付「KSUN + NoMount」主线**，SUSFS 适配单独进行，
完成后作为可选开关打开（`scripts/integrate.sh` 已预留 susfs4ksu 参数入口）。

> 功能上 NoMount 与 SUSFS 有重叠（都在做路径隐藏/重定向），
> 且 NoMount 正是为了替代 MagicMount 而生。缺 SUSFS 不影响 root 与模块管理。

---

## 七、用法

1. GitHub Actions → `Build thyme kernel (KernelSU-Next + NoMount)` → **Run workflow**
2. 产物：
   * `AK3_thyme_KSUN_NoMount.zip` —— AnyKernel3 直刷包（recovery 刷，只动 boot）
   * `Image` —— 裸内核
   * `manager/` —— 对应版本的 KernelSU-Next 管理器 APK
   * `nomount/` —— NoMount 用户态 metamodule
3. 刷入（二选一）：
   * recovery 刷 `AK3_thyme_KSUN_NoMount.zip`
   * 或用 `magiskboot` 把 `Image` 塞进现有 LineageOS `boot.img` 后 `fastboot flash boot`
     （`scripts/pack-boot.sh` 已写好）

### 刷机前必读

* **不要刷 dtbo.img**。本工程虽然会产出 dtbo，但设备上现有的 LineageOS dtbo 是已验证可用的；
  部分第三方构建的 dtbo 会造成屏幕手势失效。
* 本机是 4.19 传统 boot，**没有 init_boot 分区**，无需处理。
* 刷之前先备份：`fastboot flash boot backup_boot.img`
* 刷完立刻验证：
  ```
  adb shell cat /proc/version    # 必须仍是 4.19.325-cip136-st20-perf-g6b34d2476532
  adb shell lsmod | grep -E "rmnet|gspca"   # vendor 模块必须正常加载
  ```

---

## 八、目录结构

```
.github/workflows/build-kernel.yml   编译流水线
scripts/integrate.sh                 KSUN + NoMount 集成
scripts/fix-rejects.sh               手工适配 SUSFS 4.19 补丁的 3 个 .rej（SUSFS 阶段用）
scripts/pack-boot.sh                 用 magiskboot 把 Image 塞进 boot.img（WSL 里跑）
configs/ksun-nomount.config          KSUN / NoMount 配置片段（CI 实际使用）
configs/thyme-los24.config           设备实测内核配置（存档，用于核对配置漂移）
```

### 流水线自检点（任一不过直接失败）

| 阶段 | 检查 |
|---|---|
| 拉 clang | `--version` 必须含 `r596125` |
| 集成 | 残留 `.rej` 必须为 0；`drivers/kernelsu` 与 `fs/nomount` 软链必须在；`fs/Makefile`/`fs/Kconfig` 已接入 NoMount |
| 配置 | `CONFIG_KSU=y` / `CONFIG_NOMOUNT=y` / `CONFIG_KPROBES=y` / `CONFIG_EXT4_FS=y` |
| 版本串 | `make kernelrelease` == `4.19.325-cip136-st20-perf-g6b34d2476532` |
| 编译器 | `CONFIG_CC_VERSION_TEXT` 含 `r596125` |
| 产物 | `out/include/config/kernel.release` == 期望值 |
