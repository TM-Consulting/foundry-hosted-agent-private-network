#!/usr/bin/env bash
# Regenerate verification/*.txt. Subscription, tenant, object IDs and public IPs are redacted.
set -u
cd "$(dirname "$0")/.."
source scripts/env.sh
ID=$(az cognitiveservices account show -g $RG -n $ACCOUNT --query id -o tsv); API=api-version=2025-04-01-preview
AKSID=$(az aks show -g $RG -n $AKS --query id -o tsv); NRG=$(az aks show -g $RG -n $AKS --query nodeResourceGroup -o tsv)
SUB=$(az account show --query id -o tsv); TENANT=$(az account show --query tenantId -o tsv); IP=$(curl -s https://api.ipify.org)

redact() { sed -E -e "s/$SUB/<subscription-id>/g" -e "s/$TENANT/<tenant-id>/g" -e "s/$IP/<my-ip>/g" \
  -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<guid>/g' \
  -e "s/$(whoami)/<user>/g" -e '/pkg_resources|UserWarning|^WARNING/d'; }
run() { echo; echo "\$ $1" | redact; eval "$1" 2>&1 | redact; }
kube() { run "az aks command invoke -g $RG -n $AKS --query logs -o tsv --command \"$1\""; }
sec() { exec > verification/$1.txt; }

sec 01-resources
run "az resource list -g $RG --query \"[?type!='Microsoft.Network/networkInterfaces'].{name:name,type:type}\" -o table"
sec 02-network
run "az network vnet subnet list -g $RG --vnet-name vnet-agent-aks --query '[].{name:name,prefix:addressPrefix,delegation:delegations[0].serviceName,nsg:networkSecurityGroup.id}' -o table"
run "az network private-endpoint list -g $RG --query '[].{name:name,group:privateLinkServiceConnections[0].groupIds[0],status:privateLinkServiceConnections[0].privateLinkServiceConnectionState.status}' -o table"
run "az network nsg list -g $NRG --query '[].{name:name,customRules:length(securityRules)}' -o table"
sec 03-dns
for z in $(az network private-dns zone list -g $RG --query '[].name' -o tsv); do
  run "az network private-dns record-set a list -g $RG -z $z --query '[].{record:name,ip:aRecords[0].ipv4Address}' -o table"
done
sec 04-aks
run "az aks show -g $RG -n $AKS --query '{version:currentKubernetesVersion,oidc:oidcIssuerProfile.enabled,workloadIdentity:securityProfile.workloadIdentity.enabled,azureRbac:aadProfile.enableAzureRbac,plugin:networkProfile.networkPlugin,mode:networkProfile.networkPluginMode,policy:networkProfile.networkPolicy}' -o json"
run "az aks nodepool list -g $RG --cluster-name $AKS --query '[].{name:name,mode:mode,size:vmSize,count:count,os:osSku,runtime:workloadRuntime,image:nodeImageVersion}' -o table"
run "az rest -m get --url 'https://management.azure.com$AKSID/providers/Microsoft.KubernetesConfiguration/extensions?api-version=2023-05-01' --query 'value[].{name:name,type:properties.extensionType,state:properties.provisioningState}' -o table"
sec 05-cluster
kube "kubectl get nodes -L agents.ai.azure.com/sandbox-node"
kube "kubectl get pods,svc -n foundry-system"
kube "kubectl get pods -A -o custom-columns=NAMESPACE:.metadata.namespace,POD:.metadata.name,NODE:.spec.nodeName,RUNTIME:.spec.runtimeClassName | grep -E 'NAMESPACE|foundry-proj'"
sec 06-foundry
run "az rest -m get --url '$ID?api-version=2026-11-15-preview' --query 'properties.{publicNetworkAccess:publicNetworkAccess,localAuthDisabled:disableLocalAuth,networkInjections:networkInjections,agentHosting:agentHostingConfigurations}' -o json"
run "az rest -m get --url '$ID/projects/$PROJECT/connections?$API' --query 'value[].{name:name,category:properties.category,auth:properties.authType}' -o table"
run "az cognitiveservices account deployment list -g $RG -n $ACCOUNT --query '[].{name:name,version:properties.model.version,sku:sku.name}' -o table"
sec 07-storage
run "az storage account list -g $RG --query '[].{name:name,publicAccess:publicNetworkAccess,defaultAction:networkRuleSet.defaultAction,sharedKey:allowSharedKeyAccess}' -o table"
run "az storage blob list --account-name $STORAGE -c agent-files --auth-mode login --query '[].{name:name,bytes:properties.contentLength}' -o table"
sec 08-roles
run "az role assignment list --all --query \"[?contains(scope,'$RG')].{role:roleDefinitionName,principalType:principalType,scope:scope}\" -o table | sed -E 's#/subscriptions/[^ ]*/providers/##'"
sec 09-end-to-end
for q in "Write a file verification.txt containing: verification run on AKS" "Read verification.txt and quote it" "List the files and tell me the storage IP"; do
  echo; echo "> $q"; ask "$q" | redact
done
