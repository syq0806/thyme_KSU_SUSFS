#!/usr/bin/env bash
# 取消指定的 CI run
set -uo pipefail
TOKEN=$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')
RUN="${1:?用法: cancel-ci.sh <run_id>}"
code=$(curl -sS -o /tmp/c.json -w '%{http_code}' -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/syq0806/thyme_KSU_SUSFS/actions/runs/$RUN/cancel")
echo "HTTP $code"
cat /tmp/c.json; echo
