#!/usr/bin/env bash
# Show the agent requests that went through the AKS cluster. Usage: scripts/monitor.sh [since, default 15m]
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
SINCE=${1:-15m}
CMD=$(cat <<KUBE
echo "== requests through foundry-router"
kubectl logs -n foundry-system -l app.kubernetes.io/component=router -c envoy --since=$SINCE --tail=-1 |
  grep '"method":"POST"' | grep '"path":"/responses"' || true
echo; echo "== agent pods"
NS=\$(kubectl get ns -o name | grep foundry-proj | cut -d/ -f2)
kubectl get pods -n \$NS -o wide | cut -c1-160
echo; echo "== what the agent containers logged"
for p in \$(kubectl get pods -n \$NS -o name | grep sbx); do
  echo "--- \$p"; kubectl logs -n \$NS \$p -c agent --since=$SINCE | grep -E 'Inbound|HTTP Request|completed' | cut -c1-220
done
KUBE
)
az aks command invoke -g "$RG" -n "$AKS" --query logs -o tsv --command "$CMD" | python3 -c '
import sys, json
for line in sys.stdin:
    if line.startswith("{"):
        r = json.loads(line)
        print(r["timestamp"][:19], r["method"], r["path"], r["response_code"], str(r["duration_ms"]) + "ms", r["request_id"], r["sandbox_id"][:16])
    else:
        print(line, end="")
'
