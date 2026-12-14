#!/usr/bin/env bash
# 把 CI 产出的裸内核 Image 塞进现有 LineageOS boot.img，产出可 fastboot 刷入的 boot.img
#
# 用法（在 WSL 里跑）:
#   bash pack-boot.sh <Image 路径> <原始 boot.img 路径> <输出 boot.img 路径>
#
# 原理: magiskboot unpack -h -> 用新 Image 替换 kernel -> magiskboot repack
#       boot 头(kernel_base / page_size / cmdline 等)全部沿用原厂，安全性最高。
set -euo pipefail

IMAGE="${1:?用法: pack-boot.sh <Image> <原始 boot.img> <输出 boot.img>}"
BOOTIMG="${2:?用法: pack-boot.sh <Image> <原始 boot.img> <输出 boot.img>}"
OUTPUT="${3:?用法: pack-boot.sh <Image> <原始 boot.img> <输出 boot.img>}"

MAGISKBOOT="${MAGISKBOOT:-/tmp/mb/magiskboot}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

[ -x "$MAGISKBOOT" ] || { echo "magiskboot 不可执行: $MAGISKBOOT"; exit 1; }
[ -f "$IMAGE" ]    || { echo "找不到 Image: $IMAGE"; exit 1; }
[ -f "$BOOTIMG" ]  || { echo "找不到 boot.img: $BOOTIMG"; exit 1; }

echo "== 解包原 boot.img（-h 同时导出 header）=="
cd "$WORK"
"$MAGISKBOOT" unpack -h "$BOOTIMG"

echo
echo "== 原 boot 头信息 =="
head -c 64 "$WORK/header" | xxd | head -4
echo "-- 原 kernel 文件类型 --"
file "$WORK/kernel" 2>/dev/null || ls -lh "$WORK/kernel"
echo "-- 原 kernel sha256 --"
sha256sum "$WORK/kernel"

echo
echo "== 替换为新内核 =="
cp -f "$IMAGE" "$WORK/kernel"
sha256sum "$WORK/kernel"

echo
echo "== 重新打包 =="
# magiskboot 的用法是：repack [-n] <origbootimg> [outbootimg]
#   —— 模板取自 <origbootimg>，组件文件取自「当前目录」。
# 所以必须先 cd 进解包目录，再把原 boot.img 作为第一个参数。
# （不带 -n：保留原 boot.img 内嵌的 vbmeta，AVB 链不动）
cd "$WORK"
"$MAGISKBOOT" repack "$BOOTIMG" "$OUTPUT"

echo
echo "== 结果 =="
ls -lh "$OUTPUT"

echo
echo "== 回读校验（解包新 boot.img 比对 kernel）=="
mkdir -p "$WORK/verify"
cd "$WORK/verify"
"$MAGISKBOOT" unpack "$OUTPUT"
a=$(sha256sum "$IMAGE"          | cut -d' ' -f1)
b=$(sha256sum "$WORK/verify/kernel" | cut -d' ' -f1)
echo "  源 Image        sha256 = $a"
echo "  打包后 kernel   sha256 = $b"
[ "$a" = "$b" ] && echo "  ✅ 内核已正确写入 boot.img" || { echo "  ❌ 内核不一致！"; exit 1; }

echo
echo "刷入（注意 slot）："
echo "  adb reboot bootloader"
echo "  fastboot flash boot $OUTPUT"
echo "  fastboot reboot"
