#!/usr/bin/env bash
# 轮询 CI run 状态并打印各步骤
# 用法: watch-ci.sh <run_id> [轮询间隔秒]
set -uo pipefail

TOKEN=$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')
REPO="syq0806/thyme_KSU_SUSFS"
RUN="${1:?用法: watch-ci.sh <run_id>}"
GAP="${2:-30}"
API="https://api.github.com/repos/$REPO"

last=""
for i in $(seq 1 200); do
  j=$(curl -sS -H "Authorization: Bearer $TOKEN" \
      "$API/actions/runs/$RUN/jobs?per_page=10" 2>/dev/null)
  out=$(echo "$j" | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print('parse error'); raise SystemExit
for job in d.get('jobs',[]):
    print(f\"JOB {job['name']}: {job['status']} / {job.get('conclusion')}\")
    for s in job.get('steps',[]):
        mark = '✅' if s.get('conclusion')=='success' else ('❌' if s.get('conclusion')=='failure' else ('⏳' if s.get('status')=='in_progress' else '·'))
        print(f\"   {mark} {s['name']}\")
" 2>/dev/null)
  if [ "$out" != "$last" ]; then
    echo "----- $(date '+%H:%M:%S') -----"
    echo "$out"
    last="$out"
  fi
  st=$(echo "$j" | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print('running'); raise SystemExit
print('done' if all(j.get('status')=='completed' for j in d.get('jobs',[])) and d.get('jobs') else 'running')
" 2>/dev/null)
  [ "$st" = "done" ] && { echo "=== 全部完成 ==="; break; }
  sleep "$GAP"
done
