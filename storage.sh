#!/usr/bin/env bash
# Run after run.sh: private storage, storage agent version, write/read test.
set -euo pipefail
cd "$(dirname "$0")"
RG=rg-agent-aks-lab; PROJECT=proj-aks
ACCOUNT=$(az deployment group show -g $RG -n lab --query properties.outputs.accountName.value -o tsv)
ACR=$(az deployment group show -g $RG -n lab --query properties.outputs.acrName.value -o tsv)
az deployment group create -g $RG -n storage -f storage.bicep -p accountName=$ACCOUNT -o none
out() { az deployment group show -g $RG -n storage --query properties.outputs.$1.value -o tsv; }
URL=$(out containerUrl); SCOPE=$(out containerId); MODEL=$(out modelName)

az acr build -r $ACR -t filesagent:v1 --platform linux/amd64 ./agent-storage --no-logs -o none

BASE="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
AUTH="Authorization: Bearer $(az account get-access-token --resource https://ai.azure.com --query accessToken -o tsv)"
CREATE=$(curl -sS -X POST "$BASE/agents?api-version=v1" -H "$AUTH" -H "Content-Type: application/json" -d "{\"name\":\"files-agent\",\"definition\":{\"kind\":\"hosted\",\"container_configuration\":{\"image\":\"$ACR.azurecr.io/filesagent:v1\"},\"cpu\":\"0.5\",\"memory\":\"1Gi\",\"protocol_versions\":[{\"protocol\":\"responses\",\"version\":\"2.0.0\"}],\"environment_variables\":{\"PYTHONNOUSERSITE\":\"1\",\"AZURE_AI_MODEL_DEPLOYMENT_NAME\":\"$MODEL\",\"CONTAINER_URL\":\"$URL\"}}}")
echo "$CREATE" | head -c 1500; echo
AGENT_PID=$(echo "$CREATE" | python3 -c 'import sys,json;d=json.load(sys.stdin);print((d.get("instance_identity") or d["versions"]["latest"]["instance_identity"])["principal_id"])')
az role assignment create --assignee-object-id "$AGENT_PID" --assignee-principal-type ServicePrincipal --role "Storage Blob Data Contributor" --scope "$SCOPE" -o none
az role assignment create --assignee-object-id "$AGENT_PID" --assignee-principal-type ServicePrincipal --role AcrPull --scope "$(az acr show -n $ACR --query id -o tsv)" -o none
for i in $(seq 1 60); do
  V=$(curl -sS "$BASE/agents/files-agent/versions/1?api-version=v1" -H "$AUTH")
  S=$(echo "$V" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("status"))')
  echo "agent: $S"; [ "$S" = active ] && break; [ "$S" = failed ] && { echo "$V"; exit 1; }; sleep 15; done
sleep 90  # role propagation
for Q in "Write a file hello.txt containing: written by the hosted agent" "Read hello.txt and quote it" "List the files and tell me the storage IP"; do
  echo "== $Q"
  curl -sS -X POST "$BASE/agents/files-agent/endpoint/protocols/openai/responses?api-version=v1" -H "$AUTH" -H "Content-Type: application/json" -d "{\"input\":\"$Q\"}"; echo
done
