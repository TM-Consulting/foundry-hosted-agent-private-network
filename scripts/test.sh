#!/usr/bin/env bash
# Write, read and list through the agent, then show its pods on the cluster.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

for q in "Write a file from-aks.txt containing: written by an agent running on AKS" \
         "Read from-aks.txt and quote it" \
         "List the files and tell me the storage IP"; do
  echo; echo "> $q"; ask "$q"
done

echo; echo "== pods"
az aks command invoke -g "$RG" -n "$AKS" --query logs -o tsv --command \
  "kubectl get pods -A -o custom-columns=NAMESPACE:.metadata.namespace,POD:.metadata.name,NODE:.spec.nodeName,RUNTIME:.spec.runtimeClassName | grep -E 'NAMESPACE|foundry-proj'"
