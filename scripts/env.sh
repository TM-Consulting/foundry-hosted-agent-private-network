# Shared by the other scripts: finds the resources by name in the resource group.
RG=${RG:-rg-agent-aks-lab}
AKS=aks-agent-lab
PROJECT=proj-aks
ACCOUNT=$(az cognitiveservices account list -g $RG --query "[?starts_with(name,'foundryk8s')].name | [0]" -o tsv)
ACR=$(az acr list -g $RG --query "[0].name" -o tsv)
STORAGE=$(az storage account list -g $RG --query "[?starts_with(name,'stagent')].name | [0]" -o tsv)
BASE="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
AUTH="Authorization: Bearer $(az account get-access-token --resource https://ai.azure.com --query accessToken -o tsv)"

ask() { # ask "<question>"
  curl -sS --max-time 300 -X POST "$BASE/agents/files-agent/endpoint/protocols/openai/responses?api-version=v1" \
    -H "$AUTH" -H "Content-Type: application/json" -d "{\"input\":\"$1\"}" |
    python3 -c 'import sys,json;d=json.load(sys.stdin);print(d["output"][0]["content"][0]["text"] if d.get("output") else d)'
}
