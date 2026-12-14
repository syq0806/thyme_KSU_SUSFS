#!/usr/bin/env bash
# 下载 uapi=6 的 KSUN manager（与 legacy 内核 uapi 6 完全匹配）
set -uo pipefail
REPO=KernelSU-Next/KernelSU-Next
RUN=47655699097
OUT=/home/sunkist/kernel/thyme-ksu/mgr
mkdir -p "$OUT" && cd "$OUT"

echo "=== 从 nightly.link 取 manager.zip ==="
if curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors \
     "https://nightly.link/$REPO/actions/runs/$RUN/manager.zip" -o manager.zip; then
  echo "  下载成功: $(ls -lh manager.zip | awk '{print $5}')"
else
  echo "  !! nightly.link 下载失败，改用 API 拉 artifact"
  exit 1
fi

echo
echo "=== zip 内容 ==="
unzip -l manager.zip | head -20

echo
echo "=== 解包 ==="
rm -rf ex && mkdir ex && unzip -oq manager.zip -d ex
find ex -type f | head -20

echo
echo "=== APK 基本信息 ==="
apk=$(find ex -name '*.apk' | head -1)
echo "  apk = $apk"
[ -n "$apk" ] && ls -lh "$apk"
echo
echo "=== APK 里的版本信息（aapt/反编译不可用时看 strings）==="
if command -v aapt2 >/dev/null 2>&1; then
  aapt2 dump badging "$apk" | head -5
else
  echo "  (无 aapt2，改用 unzip + strings)"
  unzip -p "$apk" AndroidManifest.xml 2>/dev/null | strings | grep -iE 'versionName|versionCode' | head -5
  echo "  --- APK 内 uapi 痕迹 ---"
  unzip -l "$apk" | grep -iE 'lib/arm64|\.so' | head -10
fi
