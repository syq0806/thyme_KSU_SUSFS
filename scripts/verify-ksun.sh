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

# Android 16/17 上 shell 域被 SELinux 挡住了 klogctl（dmesg 报 Permission denied），
# 但 kernel log 缓冲区对 shell 域是开放的（logcat 有 READ_LOGS）。
# 所以优先 dmesg，失败则回退到 logcat -b kernel —— 这样不解锁 adb root 也能验证。
#
# 只做一次快照，落到设备本地文件：
#   KernelSU 每次 setresuid 都会打一条 "handle_setresuid from 0 to X"，
#   环形缓冲区因此很大；如果每个检查都重新 dump 一遍再经 adb 传回主机，
#   会非常慢。快照之后所有 grep 都在设备侧完成，只回传匹配到的少量行。
KLOG_TMP="${TMPDIR:-/data/local/tmp}/ksu-klog.txt"
rm -f "$KLOG_TMP" 2>/dev/null

klog() {
  if [ ! -s "$KLOG_TMP" ]; then
    if dmesg >/dev/null 2>&1; then
      dmesg > "$KLOG_TMP" 2>/dev/null
    else
      logcat -b kernel -d > "$KLOG_TMP" 2>/dev/null
    fi
  fi
  cat "$KLOG_TMP" 2>/dev/null
}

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
# 注意：Android 16/17 上 /proc/modules 对 shell 域返回空内容（不是没加载），
# 用 lsmod 判断会得到假阴性。改用 /sys/module 观察。
if [ -d /sys/module/cnss2 ] || [ -d /sys/module/wlan ]; then
  ok "WLAN 驱动栈已加载（cnss2 + wlan）—— WiFi 可用"
else
  bad "cnss2 / wlan 不在 /sys/module —— WiFi 会不可用（vendor 模块 CRC 失配）"
fi
# rmnet_shs / rmnet_perf 是骁龙 rmnet 的「性能整形」辅助模块，
# 官方 LineageOS 内核下同样会报 disagrees about version of symbol module_layout，
# 不影响数据通路（核心收发包在内核内建）。
if klog | grep -q "rmnet_shs: disagrees about version of symbol module_layout"; then
  info "rmnet_shs / rmnet_perf 因 module_layout CRC 未加载（已知无害，只影响数据整形性能）"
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
  # 注意：ksud 在运行时装模块会先解压到 /data/adb/modules_update/<id>，
  # 要到下一次 post-fs-data 才合并进 /data/adb/modules/<id>。
  # 所以刚装完（没重启）时这里会显示还没装完，重启一次即可。
  if [ -x /data/adb/modules/nomount/bin/nm ]; then
    NMV=$(/data/adb/modules/nomount/bin/nm version 2>&1 | head -1)
    if [ -n "$NMV" ]; then
      ok "nm CLI 可用（nm version = $NMV）—— 内核 NoMount 接口在响应"
    else
      bad "nm version 无输出 —— 内核 NoMount 接口没响应"
    fi
  else
    info "bin/nm 还没合并（装完模块后需要重启一次）"
  fi
else
  info "NoMount 用户态模块还没装（在 manager 里装 NoMount-*-release-*.zip）"
fi

echo
echo "[5] 内核日志与 root 状态检查"
if [ "$(id -u)" = "0" ] || [ -n "$(klog 2>/dev/null | head -1)" ]; then
  echo "  · 内核日志摘录："
  klog | grep -iE "KernelSU: welcome|NoMount: Loaded|Crowning manager|sth:|install fd|packages.list detected" | tail -40 | sed 's/^/    /'

  echo
  echo "  -- KernelSU 内核侧 --"
  if klog | grep -q "KernelSU: welcome to KernelSU version"; then
    ok "KernelSU 内核侧已就绪"
  else
    bad "dmesg 里没有 KernelSU 的版本串"
  fi

  echo
  echo "  -- syscall-table 钩子完整性（本工程的关键修复点）--"
  # 上游 legacy 分支的 syscall-table 模式原本只接管 4 个系统调用，
  # 漏掉了 manager 必需的 setresuid 与 reboot（-> 6/6），
  # 又漏了 read（-> 7/7）：没有 read 钩子 init.rc 注入不会发生，
  # 再漏了 fstat（-> 8/8）：没有 fstat 钩子 st_size 不篡改，init 读到
  # 原文件末尾就停，read_proxy 永远触发不到 EOF 追加，rc 注入仍不闭环。
  if klog | grep -q "sth: 8/8 syscalls hooked"; then
    ok "syscall-table 钩子 8/8（含 setresuid + reboot + read + fstat）"
  elif klog | grep -q "sth: 7/7 syscalls hooked"; then
    bad "只有 7/7 —— fstat 钩子缺失，st_size 不篡改，ksud 开机阶段仍不执行"
  elif klog | grep -q "sth: 6/6 syscalls hooked"; then
    bad "只有 6/6 —— read/fstat 钩子都缺失，ksud 开机阶段不会执行，Zygisk/模块全部不可用"
  elif klog | grep -q "sth: [0-9]*/[0-9]* syscalls hooked"; then
    klog | grep -o "sth: [0-9]*/[0-9]* syscalls hooked" | head -1 | sed 's/^/    /'
    bad "钩子数量不足 8 —— 缺 setresuid/reboot/read/fstat 中至少一个"
  else
    bad "dmesg 里没有 'sth: N/M syscalls hooked' —— syscall-table 钩子根本没生效"
  fi

  # 这个错误串是本工程第三个修复点（patch_memory 物理地址解析）的直接症状：
  #   上游用 pmd_leaf()/pud_leaf()/p4d_leaf() 判断大页，这三个宏在 4.19 上不存在，
  #   而内核镜像是 2MB block 映射，于是 pmd_bad() 恒为真 -> 每个 patch 都失败。
  if klog | grep -q "failed to find phy addr for patch"; then
    bad "内核报 'failed to find phy addr for patch' —— patch_memory 物理地址解析失败，钩子一个都没装上"
  fi

  echo
  echo "  -- ksud 初始化探测（本工程的第二个修复点）--"
  # syscall-table 模式原本从不调用 ksu_handle_execveat_ksud()，
  # 于是 init second_stage 与 zygote 的两个探测点一次都不会触发：
  #   init second_stage -> apply_kernelsu_rules()  （不应用 SELinux 规则就读不到 packages.list）
  #   zygote exec        -> on_post_fs_data()       （不注册 fsnotify 就没有识别触发器）
  if klog | grep -q "sth: init second_stage executed"; then
    ok "init second_stage 探测命中 —— SELinux 规则已应用（内核能读 packages.list）"
  else
    bad "没有 'sth: init second_stage executed' —— SELinux 规则没应用，内核读不到 packages.list"
  fi
  if klog | grep -q "sth: exec zygote"; then
    ok "zygote 探测命中 —— fsnotify 观察器已注册（manager 识别的触发器就位）"
  else
    bad "没有 'sth: exec zygote' —— fsnotify 观察器没注册，manager 永远识别不出来"
  fi

  echo
  echo "  -- rc 注入闭环（本工程的第五个修复点：read + fstat 协同）--"
  # read 钩子替换 f_op 为代理，fstat 钩子篡改 st_size；两者缺一，init 都
  # 读不到注入的 rc。闭环成功的标志是 init 读到 EOF 后触发 read_proxy 追加：
  #   [x.xxx] KernelSU: read init.rc, comm: init, rc_count: 355, module_rc: 0
  #   [x.xxx] KernelSU: read_proxy: append ...（或 read_iter_proxy: append）
  #   [x.xxx] KernelSU: sys_newfstat: adding ksu_rc_len: 58412 -> 58767
  if klog | grep -q "read init.rc"; then
    ok "read 钩子命中 init 读 init.rc（rc 注入起点）"
  else
    bad "没有 'read init.rc' —— read 钩子没命中，rc 注入从未开始"
  fi
  if klog | grep -qE "read_proxy: append|read_iter_proxy: append"; then
    klog | grep -E "read_proxy: append|read_iter_proxy: append" | head -2 | sed 's/^/    /'
    ok "read_proxy 追加了 rc 内容 —— init 会执行 ksud post-fs-data"
  else
    info "没有 'read_proxy: append' —— 若同机有 'read init.rc' 却无此条，说明 fstat 的 st_size 篡改没生效"
  fi
  if klog | grep -q "adding ksu_rc_len"; then
    klog | grep "adding ksu_rc_len" | head -1 | sed 's/^/    /'
    ok "fstat 钩子篡改了 init.rc 的 st_size（rc 注入闭环）"
  else
    info "没有 'adding ksu_rc_len' —— fstat 钩子没命中 init.rc 的 fstat"
  fi

  echo
  echo "  -- manager 身份识别与 fd 安装 --"
  if klog | grep -q "packages.list detected"; then
    ok "fsnotify 收到了 packages.list 事件（识别链路被触发）"
  else
    info "还没有 'packages.list detected' —— 本次开机 PMS 尚未重写 packages.list（正常，靠主动识别兜底）"
  fi
  if klog | grep -q "Crowning manager"; then
    klog | grep "Crowning manager" | head -1 | sed 's/^/    /'
    ok "内核已认出 manager（throne_tracker 记录了它的 uid）"
  else
    info "还没有 'Crowning manager' —— manager 还没被启动过，启动后再跑一次"
  fi
  if klog | grep -q "install fd for manager"; then
    ok "setresuid 钩子命中 manager 并装了 driver fd"
  else
    info "还没有 'install fd for manager' —— 启动 manager 后再跑一次"
  fi

  echo
  echo "  -- NoMount --"
  if klog | grep -q "NoMount: Loaded successfully"; then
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
  echo
  echo "  -- ksud 开机阶段 / 模块脚本（第九个修复点：read 钩子）--"
  # 没有 read 钩子时 init.rc 注入不发生 -> ksud post-fs-data 从不执行 ->
  # 所有模块脚本不跑、sepolicy.rule 不应用。下面这两项就是它的直接判据。
  if [ -d /data/adb/ksu/log ]; then
    now=$(date +%s)
    newest=0
    for f in /data/adb/ksu/log/dmesg.log /data/adb/ksu/log/logcat.log; do
      [ -f "$f" ] || continue
      t=$(stat -c %Y "$f" 2>/dev/null || echo 0)
      [ "$t" -gt "$newest" ] && newest=$t
    done
    up=$(cut -d. -f1 /proc/uptime)
    if [ "$newest" -gt 0 ] && [ $((now - newest)) -lt $((up + 120)) ]; then
      ok "ksud post-fs-data 本次开机执行过（/data/adb/ksu/log 是新的）"
    else
      bad "ksud post-fs-data 本次开机没有执行 —— 模块脚本全部不会跑（缺 read 钩子）"
    fi
  else
    info "没有 /data/adb/ksu/log，跳过 ksud 阶段检查"
  fi
  if [ -x /data/adb/modules/zygisksu/bin/zygiskd ]; then
    znstatus=$( cd /data/adb/modules/zygisksu && ./bin/zygiskd status 2>&1 )
    if echo "$znstatus" | grep -q "Could not connect"; then
      bad "Zygisk Next 的 zygiskd 没在运行（'Could not connect to service'）—— 模块脚本没执行"
    elif echo "$znstatus" | grep -q "abi:"; then
      ok "Zygisk Next 守护进程在运行（Zygisk 已注入 zygote）"
    else
      bad "Zygisk Next 状态未知"
      echo "$znstatus" | head -6 | sed 's/^/    /'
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
