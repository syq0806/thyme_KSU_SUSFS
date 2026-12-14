#!/usr/bin/env bash
# 小米10S (thyme) — 手工适配 SUSFS 4.19 补丁的 3 个 .rej
#
# 背景：SUSFS kernel-4.19 分支的补丁是按上游 4.19 写的，
#       本机内核（Xiaomi cip136/st20, commit 6b34d2476532）代码上下文有细微差异，
#       导致 3 处 hunk 上下文不匹配。其余补丁由 patch 命令成功应用。
#
# 用法: fix-rejects.sh [内核源码目录]   (默认当前目录)
set -euo pipefail

KTREE="${1:-$(pwd)}"
cd "$KTREE"

info() { echo "  [fix] $*"; }

# ---------- rej 1: include/linux/mount.h ----------
if [ -f include/linux/mount.h.rej ]; then
python3 - <<'PYEOF'
p = 'include/linux/mount.h'
s = open(p).read()
old = """	ANDROID_KABI_RESERVE(1);
	ANDROID_KABI_RESERVE(2);
	ANDROID_KABI_RESERVE(3);
	ANDROID_KABI_RESERVE(4);
} __randomize_layout;"""
new = """	ANDROID_KABI_RESERVE(1);
	ANDROID_KABI_RESERVE(2);
	ANDROID_KABI_RESERVE(3);
	ANDROID_KABI_RESERVE(4);
#ifdef CONFIG_KSU_SUSFS
	ANDROID_KABI_USE(4, u64 susfs_mnt_id_backup);
#else
	ANDROID_KABI_RESERVE(4);
#endif
#if defined(CONFIG_KSU_SUSFS) && !defined(ANDROID_KABI_RESERVE)
	u64 susfs_mnt_id_backup;
#endif
} __randomize_layout;"""
if old not in s:
    print("  [fix] mount.h 已适配过，跳过")
else:
    open(p,'w').write(s.replace(old, new, 1))
    print("  [fix] ✅ mount.h 已适配")
PYEOF
rm -f include/linux/mount.h.rej
fi

# ---------- rej 2: fs/proc/task_mmu.c ----------
# 差异仅是本机多一行 #include <linux/ctype.h> 导致上下文偏移。
if [ -f fs/proc/task_mmu.c.rej ]; then
python3 - <<'PYEOF'
p = 'fs/proc/task_mmu.c'
s = open(p).read()
anchor = "#include <linux/mm_inline.h>\n"
add = """#include <linux/mm_inline.h>
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
#include <linux/susfs_def.h>
#endif
"""
if 'susfs_def.h' in s:
    print("  [fix] task_mmu.c 已适配过，跳过")
elif anchor in s:
    open(p,'w').write(s.replace(anchor, add, 1))
    print("  [fix] ✅ task_mmu.c 已适配")
else:
    print("  [fix] ❌ task_mmu.c 锚点未找到")
    raise SystemExit(1)
PYEOF
rm -f fs/proc/task_mmu.c.rej
fi

# ---------- rej 3: fs/namespace.c ----------
# 差异：补丁头的 include 段与 extern 声明块未落地（其余 hunk 已应用）。
if [ -f fs/namespace.c.rej ]; then
python3 - <<'PYEOF'
p = 'fs/namespace.c'
s = open(p).read()

anchor = """#include <linux/task_work.h>
#include <linux/sched/task.h>
"""
add = """#include <linux/task_work.h>
#include <linux/sched/task.h>
#if defined(CONFIG_KSU_SUSFS_SUS_MOUNT) || defined(CONFIG_KSU_SUSFS_TRY_UMOUNT)
#include <linux/susfs_def.h>
#endif
"""

decl_anchor = """#include "pnode.h"
#include "internal.h"
"""
decl_add = """#include "pnode.h"
#include "internal.h"

#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
extern bool susfs_is_current_ksu_domain(void);
extern bool susfs_is_current_zygote_domain(void);

static DEFINE_IDA(susfs_mnt_id_ida);
static DEFINE_IDA(susfs_mnt_group_ida);

#define CL_ZYGOTE_COPY_MNT_NS BIT(24) /* used by copy_mnt_ns() */
#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */
#endif

#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT
extern void susfs_auto_add_sus_ksu_default_mount(const char __user *to_pathname);
bool susfs_is_auto_add_sus_ksu_default_mount_enabled = true;
#endif
#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT
extern int susfs_auto_add_sus_bind_mount(const char *pathname, struct path *path_target);
bool susfs_is_auto_add_sus_bind_mount_enabled = true;
#endif
#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT
extern void susfs_auto_add_try_umount_for_bind_mount(struct path *path);
bool susfs_is_auto_add_try_umount_for_bind_mount_enabled = true;
#endif
"""

if 'susfs_is_auto_add_sus_ksu_default_mount_enabled' in s:
    print("  [fix] namespace.c 已适配过，跳过")
else:
    if anchor not in s or decl_anchor not in s:
        print("  [fix] ❌ namespace.c 锚点未找到，需人工处理")
        raise SystemExit(1)
    s = s.replace(anchor, add, 1).replace(decl_anchor, decl_add, 1)
    open(p,'w').write(s)
    print("  [fix] ✅ namespace.c 头部 include + extern 声明已补齐")
PYEOF
rm -f fs/namespace.c.rej
fi

echo ""
echo "=== 剩余 .rej ==="
REMAIN=$(find . -name '*.rej' -print)
if [ -z "$REMAIN" ]; then
  echo "  ✅ 无残留 .rej"
else
  echo "$REMAIN" | sed 's/^/      /'
  exit 1
fi
