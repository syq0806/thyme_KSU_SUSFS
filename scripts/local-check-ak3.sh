#!/usr/bin/env bash
# 本地复刻 CI 的 AK3 打包步骤，验证产出的 zip 结构正确
set -uo pipefail

WORK=/tmp/ak3-test
IMAGE=${1:-/home/sunkist/kernel/thyme-ksu/out-ci4/arch/arm64/boot/Image}
[ -f "$IMAGE" ] || { echo "!! 找不到 Image: $IMAGE"; exit 1; }

rm -rf "$WORK" && mkdir -p "$WORK" && cd "$WORK"

echo "== clone AnyKernel3 =="
git clone --depth 1 https://github.com/osm0sis/AnyKernel3 ak3 2>&1 | tail -2

echo
echo "== 清理无用内容 =="
rm -rf ak3/.git ak3/modules ak3/patch ak3/ramdisk ak3/README.md

echo
echo "== 改写 anykernel.sh =="
sed -i \
  -e "s|^kernel.string=.*|kernel.string=thyme LineageOS 24 KSUN + NoMount|" \
  -e 's/^do.devicecheck=.*/do.devicecheck=1/' \
  -e 's/^device.name1=.*/device.name1=thyme/' \
  -e 's/^device.name2=.*/device.name2=/' -e 's/^device.name3=.*/device.name3=/' \
  -e 's/^device.name4=.*/device.name4=/' -e 's/^device.name5=.*/device.name5=/' \
  -e 's/^supported.versions=.*/supported.versions=/' \
  -e 's|^BLOCK=.*|BLOCK=boot;|' -e 's/^IS_SLOT_DEVICE=.*/IS_SLOT_DEVICE=1;/' \
  ak3/anykernel.sh

echo "--- 关键配置确认 ---"
grep -E '^(kernel.string|do.devicecheck|device.name1|supported.versions|BLOCK|IS_SLOT_DEVICE)=' ak3/anykernel.sh

echo
echo "== 放入内核 =="
gzip -9 -c "$IMAGE" > ak3/Image.gz
ls -lh ak3/Image.gz

echo
echo "== 打包 =="
(cd ak3 && zip -q -r9 "$WORK/AK3_thyme_KSUN_NoMount.zip" .)
ls -lh "$WORK/AK3_thyme_KSUN_NoMount.zip"

echo
echo "== zip 内容 =="
unzip -l "$WORK/AK3_thyme_KSUN_NoMount.zip"

echo
echo "== 校验 zip 里的 Image.gz 与源内核一致 =="
rm -rf verify && mkdir verify && cd verify
unzip -q "$WORK/AK3_thyme_KSUN_NoMount.zip" Image.gz
gzip -dc Image.gz > kernel.bin
a=$(sha256sum "$IMAGE" | cut -d' ' -f1)
b=$(sha256sum kernel.bin | cut -d' ' -f1)
echo "  源 Image   sha256 = $a"
echo "  zip 内解压 sha256 = $b"
[ "$a" = "$b" ] && echo "  ✅ 一致" || { echo "  ❌ 不一致！"; exit 1; }
