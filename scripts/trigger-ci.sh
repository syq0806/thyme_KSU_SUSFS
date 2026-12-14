#!/usr/bin/env bash
# 用本机 Git Credential Manager 里的 PAT 触发 / 查询 GitHub Actions
# 用法: trigger-ci.sh [status]
set -uo pipefail

TOKEN=$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')
[ -n "$TOKEN" ] || { echo "!! 拿不到 PAT"; exit 1; }
REPO="syq0806/thyme_KSU_SUSFS"
API="https://api.github.com/repos/$REPO"

if [ "${1:-trigger}" = "status" ]; then
  curl -sS -H "Authorization: Bearer $TOKEN" \
    "$API/actions/workflows/build-kernel.yml/runs?per_page=6" \
    | python3 -c "
import json,sys
d=json.load(sys.stdin)
for r in d.get('workflow_runs',[]):
    print(f\"  {r['id']}  {r['status']:<12} {str(r.get('conclusion')):<10} {r['head_sha'][:8]}  {r['created_at']}\")
"
  exit 0
fi

echo "=== 触发新 run ==="
code=$(curl -sS -o /tmp/disp.json -w '%{http_code}' -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "$API/actions/workflows/build-kernel.yml/dispatches" \
  -d '{"ref":"main","inputs":{"release":"true"}}')
echo "HTTP $code"
if [ "$code" != "204" ]; then
  echo "响应:"; cat /tmp/disp.json; echo; exit 1
fi
echo "✅ 已触发"

echo
echo "=== 等待 run 出现 ==="
for i in $(seq 1 20); do
  sleep 6
  line=$(curl -sS -H "Authorization: Bearer $TOKEN" \
    "$API/actions/workflows/build-kernel.yml/runs?per_page=1" \
    | python3 -c "
import json,sys
d=json.load(sys.stdin)
r=d.get('workflow_runs',[])
print(f\"{r[0]['id']} {r[0]['status']} {r[0]['head_sha'][:8]}\" if r else '')
")
  if [ -n "$line" ]; then echo "  最新 run: $line"; break; fi
done
