#!/usr/bin/env python3
"""从 KernelSU-Next 的 release 元信息里挑出该用的 manager APK 下载地址。

用法: pick_manager_asset.py <rel.json>

规则：
  1. 优先正式版（文件名形如 KernelSU_Next_v3.4.2_33355-release.apk），
     排除 -spoofed- 版本；
  2. 没有正式版就退而取任意 *-release.apk；
  3. 同名多个时取文件名排序最大的（版本号最高的）。
"""
import json
import re
import sys

OFFICIAL = re.compile(r'^KernelSU_Next_v[0-9][0-9.]*_[0-9]+-release\.apk$')


def main():
    if len(sys.argv) < 2:
        print('用法: pick_manager_asset.py <rel.json>', file=sys.stderr)
        return 1
    with open(sys.argv[1], encoding='utf-8') as f:
        d = json.load(f)

    assets = d.get('assets', [])
    hits = [a for a in assets if OFFICIAL.match(a['name'])]
    if not hits:
        hits = [a for a in assets if a['name'].endswith('-release.apk')]
    hits.sort(key=lambda a: a['name'])
    if not hits:
        print('')
        return 0
    print(hits[-1]['browser_download_url'])
    return 0


if __name__ == '__main__':
    sys.exit(main())
