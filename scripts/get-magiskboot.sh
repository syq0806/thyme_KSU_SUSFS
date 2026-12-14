#!/usr/bin/env bash
# 下载 magiskboot（用于把 Image 塞回原厂 boot.img）
set -euo pipefail
DEST="${1:-/home/sunkist/kernel/thyme-ksu/tools/magiskboot}"
mkdir -p "$(dirname "$DEST")"
cd /tmp

rel=$(curl -sS https://api.github.com/repos/topjohnwu/Magisk/releases/latest \
      | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['tag_name'])")
echo "Magisk latest = $rel"

# Magisk v31+ 只发布 APK，magiskboot 以 lib/x86_64/libmagiskboot.so 形式打包在里面。
# 老版本发布 Magisk-<ver>.zip，同样用 lib/x86_64/libmagiskboot.so。
rm -rf /tmp/mb-extract && mkdir -p /tmp/mb-extract
ok=0
for asset in "Magisk-${rel}.apk" "magisk-${rel}.zip"; do
  url="https://github.com/topjohnwu/Magisk/releases/download/${rel}/${asset}"
  echo "尝试 $url"
  if curl -fsSL --retry 3 -o /tmp/mb-asset "$url"; then
    unzip -oq /tmp/mb-asset -d /tmp/mb-extract 2>/dev/null || true
    if [ -f /tmp/mb-extract/lib/x86_64/libmagiskboot.so ]; then
      ok=1
      echo "  ✅ 从 $asset 取到 magiskboot"
      break
    fi
  fi
done
[ "$ok" -eq 1 ] || { echo "!! 没能取得 magiskboot"; exit 1; }

mv -f /tmp/mb-extract/lib/x86_64/libmagiskboot.so "$DEST"
chmod +x "$DEST"
echo "已安装: $DEST"
"$DEST" --version || true
