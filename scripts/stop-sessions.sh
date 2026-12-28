#!/usr/bin/env bash
# Stop all running agent sessions to free the sandbox node. Sessions are kept and can resume.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
URL="$BASE/agents/files-agent/endpoint/sessions"
AFTER=""
while true; do
  PAGE=$(curl -sS --max-time 120 "$URL?api-version=v1&limit=100${AFTER:+&after=$AFTER}" -H "$AUTH")
  for id in $(echo "$PAGE" | python3 -c 'import sys,json;print(*[s["agent_session_id"] for s in json.load(sys.stdin)["data"] if s["status"] in ("active","creating")])'); do
    curl -sS --fail --max-time 120 -X POST "$URL/$id:stop?api-version=v1" -H "$AUTH" -o /dev/null && echo "stopped ${id:0:16}"
  done
  AFTER=$(echo "$PAGE" | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("last_id") if d.get("has_more") else "")')
  [ -n "$AFTER" ] || break
done
