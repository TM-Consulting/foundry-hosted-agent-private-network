#!/usr/bin/env bash
# Build the agent image, create the hosted agent and give its identity access to the container.
# Needs infra/base.bicep and infra/foundry.bicep already deployed.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

az acr build -r "$ACR" -t filesagent:v1 ./agent

CREATE=$(curl -sS --max-time 120 -X POST "$BASE/agents?api-version=v1" -H "$AUTH" -H "Content-Type: application/json" -d "{\"name\":\"files-agent\",\"definition\":{\"kind\":\"hosted\",\"container_configuration\":{\"image\":\"$ACR.azurecr.io/filesagent:v1\"},\"cpu\":\"0.5\",\"memory\":\"1Gi\",\"protocol_versions\":[{\"protocol\":\"responses\",\"version\":\"2.0.0\"}],\"environment_variables\":{\"PYTHONNOUSERSITE\":\"1\",\"AZURE_AI_MODEL_DEPLOYMENT_NAME\":\"gpt-6-luna\",\"CONTAINER_URL\":\"https://$STORAGE.blob.core.windows.net/agent-files\"}}}")
AGENT_ID=$(echo "$CREATE" | python3 -c 'import sys,json;d=json.load(sys.stdin);print((d.get("instance_identity") or d["versions"]["latest"]["instance_identity"])["principal_id"])')

SCOPE=$(az storage account show -g "$RG" -n "$STORAGE" --query id -o tsv)/blobServices/default/containers/agent-files
az role assignment create --assignee-object-id "$AGENT_ID" --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" --scope "$SCOPE" -o none

for i in $(seq 1 60); do
  STATUS=$(curl -sS "$BASE/agents/files-agent/versions/1?api-version=v1" -H "$AUTH" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("status"))')
  echo "agent: $STATUS"
  [ "$STATUS" = active ] && break
  [ "$STATUS" = failed ] && exit 1
  sleep 15
done
echo "Wait a few minutes for the role assignment, then run scripts/test.sh"
