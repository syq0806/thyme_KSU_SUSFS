#!/usr/bin/env bash
# 校验打包出来的 boot.img：ramdisk 等价性 + 内核 version 串 + 头部信息
# 用法: check-boot-pack.sh [打包后的 boot.img]
set -uo pipefail
MB="${MAGISKBOOT:-/home/sunkist/kernel/thyme-ksu/tools/magiskboot}"
ORIG="/mnt/f/小米10s刷lineageos/02-LineageOS24/los-boot-img/boot.img"
NEW="${1:-/home/sunkist/kernel/thyme-ksu/bootimg/boot_ksun.img}"
W=/tmp/ramcmp
echo "原 boot.img : $ORIG"
echo "新 boot.img : $NEW"
rm -rf "$W" && mkdir -p "$W"/orig "$W"/new

cd "$W/orig" && "$MB" unpack "$ORIG" >/dev/null 2>&1
cd "$W/new"  && "$MB" unpack "$NEW"  >/dev/null 2>&1

echo "=== ramdisk.cpio 大小 ==="
ls -l "$W/orig/ramdisk.cpio" "$W/new/ramdisk.cpio" | awk '{print "  " $5, $9}'

echo
echo "=== ramdisk 文件清单比对 ==="
( cd "$W/orig" && find ramdisk.cpio -type f | sort ) > "$W/o.list" 2>/dev/null
( cd "$W/new"  && find ramdisk.cpio -type f | sort ) > "$W/n.list" 2>/dev/null
if [ -s "$W/o.list" ]; then
  diff "$W/o.list" "$W/n.list" > "$W/d.list" 2>/dev/null
  echo "  原 $(wc -l < "$W/o.list") 个条目 / 新 $(wc -l < "$W/n.list") 个条目"
  if [ -s "$W/d.list" ]; then echo "  ⚠ 有差异："; head -20 "$W/d.list"; else echo "  ✅ 清单完全一致"; fi
else
  echo "  (ramdisk 是压缩态，改用内容哈希比对)"
fi

echo
echo "=== ramdisk 内容哈希（解压后）==="
for d in orig new; do
  if [ -f "$W/$d/ramdisk.cpio" ]; then
    h=$(sha256sum "$W/$d/ramdisk.cpio" | cut -d' ' -f1)
    echo "  $d ramdisk.cpio sha256 = $h"
  fi
done

echo
echo "=== 新 boot.img 的内核 version 串 ==="
strings "$W/new/kernel" | grep -m1 -E '^Linux version [0-9]'

echo
echo "=== 新 boot.img 头信息 ==="
"$MB" unpack -h "$NEW" 2>&1 | head -12
