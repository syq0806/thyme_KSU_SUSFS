# 小米10S (thyme) LineageOS 24 — KernelSU + SUSFS 内核

用 GitHub Actions 编译小米10S（thyme）的 LineageOS 24 内核，内置
**官方 KernelSU v1.0.5 + SUSFS**。

---

## 一、为什么必须自己编译内核

小米10S 是 4.19 非 GKI 内核，**LKM（内核模块方式）这条路是死的**：

| 阻断点 | 事实 |
|---|---|
| 官方不支持 | KernelSU v0.9.0 更新日志明文：「LKM 不支持非 GKI 内核，以后也不会支持」 |
| 内核没开 kprobe | 设备 `/proc/config.gz` 里 `# CONFIG_KPROBES is not set`，`register_kprobe()` 在内核里只是个返回 `-ENOSYS` 的空壳。KSU 的 LKM 模块正是靠 kprobe 挂钩系统调用，模块就算加载成功也**挂不上任何东西** |
| 没有 KMI | 4.19 非 GKI 无 KMI，管理器根本找不到能用的 `kernelsu.ko` |
| SUSFS 也没有 | susfs4ksu 提供的 LKM 预编译包全是 GKI-KMI 版，没有 4.19 非 GKI 的 |

所以只剩一条路：**把 KSU 编进内核（built-in）**。

---

## 二、关键设计（三条铁律，缺一条就变砖）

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

做法：写 `.scmversion` 文件钉死 `-g6b34d2476532`。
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

## 三、配置基底：复现 LineageOS 官方构建流程

不用自己拼 defconfig，而是**完整复现 LineageOS 编译内核时的合并过程**：

```
vendor/kona-perf_defconfig          (基线)
+ vendor/debugfs.config
+ vendor/xiaomi/sm8250-common.config
+ vendor/xiaomi/thyme.config
+ configs/ksu-susfs.config           (本工程新增：KSU / SUSFS)
```

这四个官方片段都直接来自内核仓库本身（`arch/arm64/configs/vendor/`），
所以 CI 永远跟着上游走，不会和 LineageOS 的更新脱节。

**已本地逐行 diff 验证**：合并结果与设备实测 `/proc/config.gz`（6538 行）
相比，**只有 44 行差异**，全部属于：

* 编译器版本项（`CONFIG_CC_VERSION_TEXT` / `CLANG_VERSION` / `AS_VERSION` /
  `LLD_VERSION` / `CC_HAS_AUTO_VAR_INIT_ZERO_*`）—— CI 用同款 r596125 即自动对齐；
* 我们主动添加的 `CONFIG_KSU*` / `CONFIG_KSU_SUSFS*` 条目。

其余 6494 行**完全一致**。

> `configs/thyme-los24.config` 一并留在仓库里，作为「设备实测 ground truth」的存档，
> 方便日后核对配置漂移；CI 实际使用的是上面的 defconfig 复现流程。

叠加后跑 `make olddefconfig`，CI 里会强制校验
`CONFIG_KSU=y`、`CONFIG_KSU_SUSFS=y`、`CONFIG_KPROBES=y` 三项落地。

---

## 四、KSU 走 kprobe 钩子路径（零内核源码改动）

KernelSU v1.0 起官方放弃 non-GKI，commit `898e9d4f`（"Drop Non-GKI Support"）
删掉了相关代码。SUSFS 的 non-GKI 方案要把它恢复回来 —— `scripts/integrate.sh`
里用**反向应用**该 commit 的 diff 来还原（不能用 `git revert`，v1.0.5 的历史里
父子关系不适用）。

### 为什么不走 non-kprobe / LSM 路线

若沿用 non-kprobe 路线，KernelSU 的 `ksu_handle_prctl` / `ksu_handle_rename` /
`ksu_handle_setuid` 在内核源码里**一个调用点都没有**（只定义未调用），必须手工往
`fs/exec.c`、`kernel/cred.c`、`fs/namei.c`、`kernel/sys.c` 插调用代码 —— 这是
非 GKI 手工集成最容易翻车的地方。

改开 `CONFIG_KPROBES=y` 后，KernelSU v1.0.5 内置的 kprobe 钩子路径直接生效
（`__arm64_sys_prctl` / `__arm64_sys_execve` / `__arm64_sys_faccessat` /
`__arm64_sys_newfstatat`，arm64 符号齐全），**一行内核源码都不用改**。

LSM 路径也保留着（`security_task_prctl` 返回 `-ENOSYS` 是内核特意保留的哨兵值，
4.19 的 `sys_prctl` 里有 `if (error != -ENOSYS) return error;` 兜底，不会打断系统调用）。

### SUSFS 为什么不会破坏结构体布局

SUSFS 4.19 补丁通过 `ANDROID_KABI_USE(4, u64 susfs_mnt_id_backup)` 之类的写法
**复用内核里的 KABI 保留槽**，而不是追加字段。这棵 4.19 树带了
`include/linux/android_kabi.h` 兼容层（`sched.h` / `mount.h` 都 include 了它），
所以 `struct task_struct` / `struct vfsmount` 的大小和布局**完全不变**
→ **modversions CRC 不变** → vendor 模块照常加载。

---

## 五、用法

1. GitHub Actions → `Build thyme kernel (KernelSU + SUSFS)` → **Run workflow**
2. 产物：
   * `AK3_thyme_KSU_SUSFS.zip` —— AnyKernel3 直刷包（recovery 刷，只动 boot）
   * `Image` —— 裸内核
3. 刷入（二选一）：
   * recovery 刷 `AK3_thyme_KSU_SUSFS.zip`
   * 或用 `magiskboot` 把 `Image` 塞进现有 LineageOS `boot.img` 后 `fastboot flash boot`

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

## 六、目录结构

```
.github/workflows/build-kernel.yml   编译流水线
scripts/integrate.sh                 KernelSU v1.0.5 + SUSFS 集成（含 non-GKI 还原）
scripts/fix-rejects.sh               手工适配 SUSFS 4.19 补丁的 3 个 .rej
configs/ksu-susfs.config             KSU/SUSFS 配置片段（CI 实际使用）
configs/thyme-los24.config           设备实测内核配置（存档，用于核对配置漂移）
```

### 流水线自检点（任一不过直接失败）

| 阶段 | 检查 |
|---|---|
| 拉 clang | `--version` 必须含 `r596125` |
| 集成 | 残留 `.rej` 必须为 0；`fs/susfs.c`、`include/linux/susfs.h` 必须存在；`drivers/kernelsu` 软链必须在；`arch.h` 必须含 4 个 `__arm64_sys_*` 符号 |
| 配置 | `CONFIG_KSU=y` / `CONFIG_KSU_SUSFS=y` / `CONFIG_KPROBES=y` |
| 版本串 | `make kernelrelease` == `4.19.325-cip136-st20-perf-g6b34d2476532` |
| 编译器 | `CONFIG_CC_VERSION_TEXT` 含 `r596125` |
| 产物 | `out/include/config/kernel.release` == 期望值；Image 内含 `ksu_kprobe_init` / `susfs_sus_path` 等特征串 |
