#!/system/bin/sh
# 小米10S (thyme) — KSUN + NoMount 内核刷入后的验证脚本
#
# 用法：
#   adb push verify-ksun.sh /data/local/tmp/
#   adb shell sh /data/local/tmp/verify-ksun.sh
#
# 不需要 root 也能跑大部分检查（只有 dmesg / NoMount 的 nm version 需要 root）。

PASS=0
FAIL=0

ok()   { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad()  { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
info() { echo "  ·  $1"; }

echo "=============================================="
echo " 小米10S (thyme) KSUN + NoMount 验证"
echo "=============================================="

echo
echo "[1] 内核版本串（必须与刷入前的官方内核完全一致）"
VER=$(cat /proc/version 2>/dev/null)
echo "  $VER"
case "$VER" in
  *"4.19.325-cip136-st20-perf-g6b34d2476532"*) ok "版本串正确" ;;
  *) bad "版本串不是 4.19.325-cip136-st20-perf-g6b34d2476532" ;;
esac
case "$VER" in
  *"r596125"*) ok "编译器正确（r596125）" ;;
  *) bad "编译器不是 r596125 —— CONFIG_MODVERSIONS 的符号 CRC 会变，vendor 模块会加载失败" ;;
esac

echo
echo "[2] vendor 模块（WiFi / 移动数据）"
if lsmod 2>/dev/null | grep -q rmnet; then
  lsmod | grep -E "rmnet|gspca" | sed 's/^/    /'
  ok "rmnet 已加载"
else
  bad "rmnet 未加载 —— 移动数据不可用"
fi

echo
echo "[3] KernelSU-Next"
if [ -e /dev/ksu ]; then
  info "发现 /dev/ksu"
else
  info "没有 /dev/ksu（正常：legacy 分支走 supercall 机制，不暴露设备节点）"
fi

echo
echo "[4] NoMount（内核内建）"
if [ -d /sys/module/nomount ]; then
  ok "nomount 已作为内核模块注册"
else
  info "nomount 是内建子系统（不是可加载模块），/sys/module 下不会有它"
fi
if [ -d /data/adb/modules/nomount ]; then
  ok "NoMount 用户态模块已安装"
else
  info "NoMount 用户态模块还没装（在 manager 里装 NoMount-*-release-*.zip）"
fi

echo
echo "[5] 需要 root 的检查"
if [ "$(id -u)" = "0" ]; then
  echo "  · dmesg 里的内核自报："
  dmesg 2>/dev/null | grep -iE "KernelSU: welcome|NoMount: Loaded|Crowning manager|sth:|install fd|handle_setresuid|packages.list detected" | sed 's/^/    /'

  echo
  echo "  -- KernelSU 内核侧 --"
  if dmesg 2>/dev/null | grep -q "KernelSU: welcome to KernelSU version"; then
    ok "KernelSU 内核侧已就绪"
  else
    bad "dmesg 里没有 KernelSU 的版本串"
  fi

  echo
  echo "  -- syscall-table 钩子完整性（本工程的关键修复点）--"
  # 上游 legacy 分支的 syscall-table 模式原本只接管 4 个系统调用，
  # 漏掉了 manager 必需的 setresuid 与 reboot。补齐后应为 6/6。
  if dmesg 2>/dev/null | grep -q "sth: 6/6 syscalls hooked"; then
    ok "syscall-table 钩子 6/6（含 setresuid + reboot）"
  elif dmesg 2>/dev/null | grep -q "sth: [0-9]*/[0-9]* syscalls hooked"; then
    dmesg 2>/dev/null | grep -o "sth: [0-9]*/[0-9]* syscalls hooked" | head -1 | sed 's/^/    /'
    bad "钩子数量不足 6 —— setresuid/reboot 没接管，manager 一定连不上"
  else
    bad "dmesg 里没有 'sth: N/M syscalls hooked' —— syscall-table 钩子根本没生效"
  fi

  echo
  echo "  -- ksud 初始化探测（本工程的第二个修复点）--"
  # syscall-table 模式原本从不调用 ksu_handle_execveat_ksud()，
  # 于是 init second_stage 与 zygote 的两个探测点一次都不会触发：
  #   init second_stage -> apply_kernelsu_rules()  （不应用 SELinux 规则就读不到 packages.list）
  #   zygote exec        -> on_post_fs_data()       （不注册 fsnotify 就没有识别触发器）
  if dmesg 2>/dev/null | grep -q "sth: init second_stage executed"; then
    ok "init second_stage 探测命中 —— SELinux 规则已应用（内核能读 packages.list）"
  else
    bad "没有 'sth: init second_stage executed' —— SELinux 规则没应用，内核读不到 packages.list"
  fi
  if dmesg 2>/dev/null | grep -q "sth: exec zygote"; then
    ok "zygote 探测命中 —— fsnotify 观察器已注册（manager 识别的触发器就位）"
  else
    bad "没有 'sth: exec zygote' —— fsnotify 观察器没注册，manager 永远识别不出来"
  fi

  echo
  echo "  -- manager 身份识别与 fd 安装 --"
  if dmesg 2>/dev/null | grep -q "packages.list detected"; then
    ok "fsnotify 收到了 packages.list 事件（识别链路被触发）"
  else
    info "还没有 'packages.list detected' —— 本次开机 PMS 尚未重写 packages.list（正常，靠主动识别兜底）"
  fi
  if dmesg 2>/dev/null | grep -q "Crowning manager"; then
    dmesg 2>/dev/null | grep "Crowning manager" | head -1 | sed 's/^/    /'
    ok "内核已认出 manager（throne_tracker 记录了它的 uid）"
  else
    info "还没有 'Crowning manager' —— manager 还没被启动过，启动后再跑一次"
  fi
  if dmesg 2>/dev/null | grep -q "install fd for manager"; then
    ok "setresuid 钩子命中 manager 并装了 driver fd"
  else
    info "还没有 'install fd for manager' —— 启动 manager 后再跑一次"
  fi

  echo
  echo "  -- NoMount --"
  if dmesg 2>/dev/null | grep -q "NoMount: Loaded successfully"; then
    ok "NoMount 内核侧已就绪（key type 注册成功）"
  else
    bad "dmesg 里没有 NoMount: Loaded successfully"
  fi
  if [ -x /data/adb/modules/nomount/bin/nm ]; then
    echo "  · nm version 输出："
    /data/adb/modules/nomount/bin/nm version 2>&1 | sed 's/^/    /'
    if /data/adb/modules/nomount/bin/nm version >/dev/null 2>&1; then
      ok "nm version 成功 —— 内核已内建 NoMount，不需要加载任何 .ko"
    else
      bad "nm version 失败 —— 内核没有内建 NoMount"
    fi
  fi
else
  info "当前不是 root，只跑了非特权检查"
  info "装好 manager 并授权后重跑本脚本即可看到第 [5] 步"
fi

echo
echo "=============================================="
echo " 通过 $PASS 项，失败 $FAIL 项"
echo "=============================================="
[ "$FAIL" = "0" ]
