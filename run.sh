#!/usr/bin/env bash
# Run after main.bicep: capability host, image, AKS app, hosted agent, invoke.
set -euo pipefail
cd "$(dirname "$0")"
RG=rg-agent-aks-lab; PROJECT=proj-aks
ACCOUNT=$(az deployment group show -g $RG -n lab --query properties.outputs.accountName.value -o tsv)
ACR=$(az deployment group show -g $RG -n lab --query properties.outputs.acrName.value -o tsv)
PPID_=$(az deployment group show -g $RG -n lab --query properties.outputs.projectPrincipalId.value -o tsv)
ACR_ID=$(az acr show -n $ACR --query id -o tsv)
ARM=https://management.azure.com/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$RG/providers/Microsoft.CognitiveServices/accounts/$ACCOUNT
API=api-version=2025-04-01-preview

az rest -m put --url "$ARM/projects/$PROJECT/capabilityHosts/caphostproj?$API" --body '{"properties":{"capabilityHostKind":"Agents"}}' -o none
for i in $(seq 1 60); do
  S=$(az rest -m get --url "$ARM/projects/$PROJECT/capabilityHosts/caphostproj?$API" --query properties.provisioningState -o tsv)
  echo "capability host: $S"; [ "$S" = Succeeded ] && break; [ "$S" = Failed ] && exit 1; sleep 15; done

az rest -m put --url "$ARM/projects/$PROJECT/connections/acr-connection?$API" -o none --body "{\"properties\":{\"category\":\"ContainerRegistry\",\"target\":\"$ACR.azurecr.io\",\"authType\":\"ManagedIdentity\",\"isSharedToAll\":true,\"metadata\":{\"ResourceId\":\"$ACR_ID\"},\"credentials\":{\"clientId\":\"$PPID_\",\"resourceId\":\"$ACR_ID\"}}}"

az acr build -r $ACR -t netprobe:v1 --platform linux/amd64 ./agent --no-logs -o none
az aks command invoke -g $RG -n aks-agent-lab --command "kubectl apply -f app.yaml && kubectl rollout status deploy/hello --timeout=180s && sleep 60 && kubectl get svc hello-internal" --file k8s/app.yaml

BASE="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
TOKEN=$(az account get-access-token --resource https://ai.azure.com --query accessToken -o tsv)
AUTH="Authorization: Bearer $TOKEN"
CREATE=$(curl -sS -X POST "$BASE/agents?api-version=v1" -H "$AUTH" -H "Content-Type: application/json" -d "{\"name\":\"net-probe\",\"definition\":{\"kind\":\"hosted\",\"container_configuration\":{\"image\":\"$ACR.azurecr.io/netprobe:v1\"},\"cpu\":\"0.5\",\"memory\":\"1Gi\",\"protocol_versions\":[{\"protocol\":\"responses\",\"version\":\"2.0.0\"}],\"environment_variables\":{\"PYTHONNOUSERSITE\":\"1\",\"TARGETS\":\"http://172.16.7.200,http://hello.lab.internal\"}}}")
echo "$CREATE" | head -c 1500; echo
AGENT_PID=$(echo "$CREATE" | python3 -c 'import sys,json;d=json.load(sys.stdin);print((d.get("instance_identity") or d["versions"]["latest"]["instance_identity"])["principal_id"])')
az role assignment create --assignee-object-id "$AGENT_PID" --assignee-principal-type ServicePrincipal --role AcrPull --scope "$ACR_ID" -o none
for i in $(seq 1 60); do
  V=$(curl -sS "$BASE/agents/net-probe/versions/1?api-version=v1" -H "$AUTH")
  S=$(echo "$V" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("status"))')
  echo "agent: $S"; [ "$S" = active ] && break; [ "$S" = failed ] && { echo "$V"; exit 1; }; sleep 15; done

curl -sS -X POST "$BASE/agents/net-probe/endpoint/protocols/openai/responses?api-version=v1" -H "$AUTH" -H "Content-Type: application/json" -d '{"input":"probe"}'; echo
az aks command invoke -g $RG -n aks-agent-lab --command "kubectl logs deploy/hello --tail=20"
