# Microsoft Foundry hosted agent running on your own AKS, with subnet injection

A hosted agent that writes, reads and lists files in a private storage account. Foundry manages the agent; the agent's container runs **on your own AKS cluster**. Hosted agents on your own AKS is a **preview** feature.

Built and tested on 2026-12-28 in `swedencentral`.

## Contents

1. [Result](#1-result)
2. [What Foundry does and what AKS does](#2-what-foundry-does-and-what-aks-does)
3. [Architecture and request flow](#3-architecture-and-request-flow)
4. [Azure resources](#4-azure-resources)
5. [Network, DNS, NSG and network policies](#5-network-dns-nsg-and-network-policies)
6. [AKS configuration](#6-aks-configuration)
7. [Identities and role assignments](#7-identities-and-role-assignments)
8. [Foundry configuration](#8-foundry-configuration)
9. [Agent code](#9-agent-code)
10. [Deployment](#10-deployment)
11. [Tests and results](#11-tests-and-results)
12. [Monitoring: how to see that requests run on AKS](#12-monitoring-how-to-see-that-requests-run-on-aks)
13. [Traces](#13-traces)
14. [Problems met and fixes](#14-problems-met-and-fixes)
15. [Limits, not tested, cost and cleanup](#15-limits-not-tested-cost-and-cleanup)
16. [References](#16-references)

| Folder | Content |
|---|---|
| [docs/](docs/) | **Every pod explained, and a step-by-step test** |
| [infra/](infra/) | Bicep templates |
| [agent/](agent/) | Agent source and Dockerfile |
| [scripts/](scripts/) | Deploy, test, monitor, verify |
| [images/](images/) | Screenshots |
| [verification/](verification/) | Sanitized command outputs |

## 1. Result

| Check | Result |
|---|---|
| Foundry installed its components on the AKS cluster | Pass |
| Agent container runs in a Kata-isolated pod on the AKS sandbox node | Pass |
| Write, read and list files through the agent | Pass |
| Storage reached on its private IP (`172.16.1.7`) | Pass |
| Requests visible in the cluster logs | Pass |
| Traces visible in Foundry | Pass |

**Figure: Foundry components and agent sandboxes as deployments on AKS**

![Foundry components and agent sandboxes as deployments on AKS](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/03-foundry-workloads-on-aks.png)

## 2. What Foundry does and what AKS does

| Foundry | Your AKS | You |
|---|---|---|
| Agent definitions and versions | Runs the agent containers | Node pools, upgrades, quota |
| Endpoint and caller authentication | Provides CPU and memory | Network rules |
| Agent identity | Runs the Foundry components | Pays for nodes, also when idle |
| Traces and playground | Isolates each session in a Kata VM | |

The caller sees no difference: the request goes to the Foundry endpoint and the answer comes back from it. The agent code is the same as for Microsoft-managed hosting. What changes is where the container runs.

**The choice is made when the Foundry resource is created.** The property `agentHostingConfigurations` cannot be added to an existing account, and cannot be changed or removed afterwards. That is why this lab has a new Foundry resource.

## 3. Architecture and request flow

```
you / playground
   | HTTPS
   v
Foundry resource (foundryk8s...)          manages agents, checks the caller
   | HTTPS 443 through the delegated subnet (agent-subnet2)
   v
VNet vnet-agent-aks
   +-- AKS aks-agent-lab
   |     system pool     cluster system pods
   |     sandbox pool    foundry-system: router (172.16.7.201), controller, proxies
   |                     foundry-proj-...: one sandbox pod per agent session
   |                                       containers: foundry-sandbox-agent,
   |                                       foundry-sandbox-ingress, agent (your image)
   +-- pe-subnet   private endpoints: Foundry, file storage, session snapshot storage
```

1. The caller sends a request to the Foundry project endpoint.
2. Foundry authenticates it and calls `foundry-router`, an internal load balancer in the cluster.
3. The controller creates a sandbox pod for the session if none exists.
4. The router forwards `POST /responses` to the `agent` container.
5. The agent calls the model through the Foundry project endpoint, and storage with its own identity.
6. The answer returns the same way.

## 4. Azure resources

| Resource | Purpose |
|---|---|
| `foundryk8saj3so` / `proj-aks` | Foundry resource and project, bound to AKS |
| `aks-agent-lab` | Cluster that runs the agents |
| `acragentaksaj3so` | Agent image `filesagent:v1` |
| `stagentaksaj3so` | Files written by the agent, container `agent-files` |
| `stsnapaksaj3so` | Session snapshots used by Foundry |
| `id-foundry-hosting`, `id-foundry-workload` | Identities Foundry uses with the cluster and the snapshot storage |
| `vnet-agent-aks` | Network |
| `appi-agent-lab`, `law-agent-lab` | Traces |

**Figure: Resource group**

![Resource group](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/01-resource-group.png)

## 5. Network, DNS, NSG and network policies

| Subnet | Range | Use |
|---|---|---|
| `agent-subnet2` | 172.16.2.0/24 | Delegated to `Microsoft.App/environments`; Foundry subnet injection |
| `pe-subnet` | 172.16.1.0/24 | Private endpoints |
| `aks-subnet` | 172.16.4.0/22 | AKS nodes and internal load balancer |

**Figure: Subnets: only agent-subnet2 is delegated**

![Subnets: only agent-subnet2 is delegated](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/04-subnets.png)

AKS uses Azure CNI Overlay: pods `10.244.0.0/16`, services `10.0.0.0/16`, DNS service `10.0.0.10`.

**DNS.** No custom DNS server. Private DNS zones linked to the VNet: `privatelink.cognitiveservices.azure.com`, `privatelink.openai.azure.com`, `privatelink.services.ai.azure.com`, `privatelink.blob.core.windows.net`. Records are created by the private endpoints.

Output ([`verification/03-dns.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/03-dns.txt)):

```text
$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.blob.core.windows.net --query '[].{record:name,ip:aRecords[0].ipv4Address}' -o table
Record           Ip
---------------  ----------
stagentaksaj3so  172.16.1.7
stsnapaksaj3so   172.16.1.8

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.cognitiveservices.azure.com --query '[].{record:name,ip:aRecords[0].ipv4Address}' -o table
Record           Ip
---------------  ----------
foundryk8saj3so  172.16.1.9

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.openai.azure.com --query '[].{record:name,ip:aRecords[0].ipv4Address}' -o table
Record           Ip
---------------  -----------
foundryk8saj3so  172.16.1.10

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.services.ai.azure.com --query '[].{record:name,ip:aRecords[0].ipv4Address}' -o table
Record           Ip
---------------  -----------
foundryk8saj3so  172.16.1.11
```

**NSG.** None was written for this lab. The only NSG is the one AKS creates on its nodes, with no custom rules.

**Network policies.** The cluster uses the Azure network policy engine, which the preview requires. Foundry adds its own policies in the agent namespace, including a default deny for sandboxes.

Output ([`verification/02-network.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/02-network.txt)):

```text
$ az network vnet subnet list -g rg-agent-aks-lab --vnet-name vnet-agent-aks --query '[].{name:name,prefix:addressPrefix,delegation:delegations[0].serviceName,nsg:networkSecurityGroup.id}' -o table
Name           Prefix         Delegation
-------------  -------------  --------------------------
pe-subnet      172.16.1.0/24
aks-subnet     172.16.4.0/22
agent-subnet2  172.16.2.0/24  Microsoft.App/environments

$ az network private-endpoint list -g rg-agent-aks-lab --query '[].{name:name,group:privateLinkServiceConnections[0].groupIds[0],status:privateLinkServiceConnections[0].privateLinkServiceConnectionState.status}' -o table
Name                Group    Status
------------------  -------  --------
pe-foundryk8saj3so  account  Approved
pe-stagentaksaj3so  blob     Approved
pe-stsnapaksaj3so   blob     Approved

$ az network nsg list -g MC_rg-agent-aks-lab_aks-agent-lab_swedencentral --query '[].{name:name,customRules:length(securityRules)}' -o table
Name                        CustomRules
--------------------------  -------------
aks-agentpool-27898768-nsg  0
```

## 6. AKS configuration

| Setting | Value | Required by the preview |
|---|---|---|
| SKU | Standard AKS (not Automatic) | yes |
| Kubernetes | 1.36 | 1.31 or later |
| OIDC issuer and workload identity | enabled | yes |
| Network | Azure CNI Overlay with network policy | yes |
| Cluster identity | managed identity | yes |
| Entra sign-in with Azure RBAC | enabled | used by this lab |
| `system` pool | 1 x Standard_D4ds_v5, Azure Linux | |
| `sandbox` pool | 1 x Standard_D8as_v5, Azure Linux, `KataVmIsolation`, label `agents.ai.azure.com/sandbox-node=true` | yes |

**Figure: AKS overview**

![AKS overview](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/05-aks-overview.png)

**Figure: Node pools**

![Node pools](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/02-aks-node-pools.png)

Output ([`verification/04-aks.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/04-aks.txt)):

```text
$ az aks show -g rg-agent-aks-lab -n aks-agent-lab --query '{version:currentKubernetesVersion,oidc:oidcIssuerProfile.enabled,workloadIdentity:securityProfile.workloadIdentity.enabled,azureRbac:aadProfile.enableAzureRbac,plugin:networkProfile.networkPlugin,mode:networkProfile.networkPluginMode,policy:networkProfile.networkPolicy}' -o json
{
  "azureRbac": true,
  "mode": "overlay",
  "oidc": true,
  "plugin": "azure",
  "policy": "azure",
  "version": "1.36.6",
  "workloadIdentity": true
}

$ az aks nodepool list -g rg-agent-aks-lab --cluster-name aks-agent-lab --query '[].{name:name,mode:mode,size:vmSize,count:count,os:osSku,runtime:workloadRuntime,image:nodeImageVersion}' -o table
Name     Mode    Size              Count    Os          Image                                 Runtime
-------  ------  ----------------  -------  ----------  ------------------------------------  ---------------
system   System  Standard_D4ds_v5  1        AzureLinux  AKSAzureLinux-V3gen2-202612.17.0
sandbox  User    Standard_D8as_v5  1        AzureLinux  AKSAzureLinux-V3katagen2-202612.17.0  KataVmIsolation

$ az rest -m get --url 'https://management.azure.com/subscriptions/<subscription-id>/resourcegroups/rg-agent-aks-lab/providers/Microsoft.ContainerService/managedClusters/aks-agent-lab/providers/Microsoft.KubernetesConfiguration/extensions?api-version=2023-05-01' --query 'value[].{name:name,type:properties.extensionType,state:properties.provisioningState}' -o table
Name                                State
----------------------------------  ---------
foundry-hosted-agents-168625b8dc5a  Succeeded
```

What Foundry installed (cluster extension `Microsoft.Foundry.HostedAgents`):

Output ([`verification/05-cluster.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/05-cluster.txt)):

```text
$ az aks command invoke -g rg-agent-aks-lab -n aks-agent-lab --query logs -o tsv --command "kubectl get nodes -L agents.ai.azure.com/sandbox-node"
NAME                              STATUS   ROLES    AGE   VERSION   SANDBOX-NODE
aks-sandbox-37453140-vmss000000   Ready    <none>   94m   v1.36.6   true
aks-system-25624058-vmss000000    Ready    <none>   99m   v1.36.6   


$ az aks command invoke -g rg-agent-aks-lab -n aks-agent-lab --query logs -o tsv --command "kubectl get pods,svc -n foundry-system"
NAME                                                READY   STATUS    RESTARTS   AGE
pod/foundry-activity-service-57d484b7db-v5psr       1/1     Running   0          61m
pod/foundry-certificate-manager-56d6d89645-776dv    1/1     Running   0          61m
pod/foundry-certificate-manager-56d6d89645-8q99w    1/1     Running   0          61m
pod/foundry-controller-5b88bbfcb7-5nkkx             1/1     Running   0          61m
pod/foundry-controller-5b88bbfcb7-jmw4l             1/1     Running   0          61m
pod/foundry-egress-proxy-5bvfg                      1/1     Running   0          61m
pod/foundry-identity-proxy-5689f9d65b-qfm2w         1/1     Running   0          61m
pod/foundry-identity-proxy-5689f9d65b-xpvl5         1/1     Running   0          61m
pod/foundry-node-agent-rrwh5                        2/2     Running   0          61m
pod/foundry-router-6b99df55d9-4wdfc                 1/1     Running   0          61m
pod/foundry-router-6b99df55d9-5tn96                 1/1     Running   0          61m
pod/foundry-router-6b99df55d9-98djr                 1/1     Running   0          61m
pod/foundry-telemetry-controller-7b4486b9f9-kgjrh   1/1     Running   0          61m
pod/foundry-telemetry-controller-7b4486b9f9-pcpsd   1/1     Running   0          61m
pod/foundry-user-telemetry-jxdkl                    0/1     Running   0          3s

NAME                                          TYPE           CLUSTER-IP    EXTERNAL-IP    PORT(S)                                   AGE
service/foundry-activity-service              ClusterIP      10.0.42.83    <none>         8443/TCP                                  61m
service/foundry-certificate-manager           ClusterIP      10.0.202.94   <none>         443/TCP                                   61m
service/foundry-controller                    ClusterIP      10.0.158.54   <none>         8443/TCP                                  61m
service/foundry-egress-proxy                  ClusterIP      10.0.121.38   <none>         23203/TCP,23201/TCP,23200/TCP,23202/TCP   61m
service/foundry-identity-proxy                ClusterIP      10.0.158.43   <none>         8443/TCP                                  61m
service/foundry-p-267f6b9d26ced59a23ee-otlp   ClusterIP      10.0.89.149   <none>         4317/TCP,4318/TCP                         31m
service/foundry-router                        LoadBalancer   10.0.222.66   172.16.7.201   443:32385/TCP                             61m
service/foundry-user-telemetry-egress-otlp    ClusterIP      10.0.152.67   <none>         4318/TCP                                  61m


$ az aks command invoke -g rg-agent-aks-lab -n aks-agent-lab --query logs -o tsv --command "kubectl get pods -A -o custom-columns=NAMESPACE:.metadata.namespace,POD:.metadata.name,NODE:.spec.nodeName,RUNTIME:.spec.runtimeClassName | grep -E 'NAMESPACE|foundry-proj'"
NAMESPACE                     POD                                                               NODE                              RUNTIME
foundry-proj-aks-1091fc401e   foundry-project-c5c8b97635015e166d254990-7dd56180dcdc-5c45wgsx5   aks-sandbox-37453140-vmss000000   <none>
foundry-proj-aks-1091fc401e   sbx-0537f6b1d6f04e42a2f3b3054d-d84c551ff660bfded19a3e4bf63wl95r   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-229709b22071474894ea728bc9-e71e412e2ffbafecd1fcf965d28zp8sm   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-4bc73b6c4cd3485781bcecd335-f1d4aa04277264aa086795c96059ddvb   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-6e033fccc3ac47d7b042e9a2aa-263a7244f73da7aac074aa181455v5qv   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-815aac37159e48a2b3c8d6694f-e1521535e06ebd31d787ec659d32xnbm   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-9d3ca6a98edc42b9af0909246d-ddb21d3368101c2f58ce2811851c69x2   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-b00bd6e9f1bc4a7b919f45aa59-9a7048e600f0f55a16a6fd9723aqdtbt   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-b6b864e61b0d45c6b94b701d58-2538261a61867451fb7b5aadba3wgmsg   aks-sandbox-37453140-vmss000000   kata-vm-isolation
foundry-proj-aks-1091fc401e   sbx-fe9dfa8331644c1294d057df22-e184c4f0f7e81baeccd17e7edebpz4t7   aks-sandbox-37453140-vmss000000   kata-vm-isolation
```

| Component | Role (from its name and the Microsoft documentation) |
|---|---|
| `foundry-router` | Entry point for requests, internal load balancer |
| `foundry-controller` | Creates and manages sandbox pods |
| `foundry-identity-proxy` | Tokens for agents |
| `foundry-egress-proxy` | Outbound traffic of sandboxes |
| `foundry-certificate-manager` | Certificates inside the cluster |
| telemetry, log and node agents | Logs and traces |

## 7. Identities and role assignments

| Identity | Role | Scope | Why |
|---|---|---|---|
| `id-foundry-hosting` | Reader, Kubernetes Extension Contributor | AKS cluster | Foundry installs its extension |
| `id-foundry-hosting` | Managed Identity Federated Identity Credential Contributor | `id-foundry-workload` | Federation with cluster service accounts |
| `id-foundry-workload` | Storage Blob Data Contributor | `stsnapaksaj3so` | Session snapshots |
| AKS kubelet identity | AcrPull | Registry | Nodes pull the agent image |
| Project identity | AcrPull | Registry | Foundry reads the image |
| `files-agent` identity | Storage Blob Data Contributor | container `agent-files` only | The agent reads and writes files |
| AKS identity | Network Contributor | VNet | Internal load balancer |
| Operator | Foundry User; AKS RBAC Cluster Admin | Foundry resource; cluster | Call the agent; run kubectl. In the live lab there is no Foundry User assignment on the resource: access comes from a role above the resource group |

Output ([`verification/08-roles.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/08-roles.txt)):

```text
$ az role assignment list --all --query "[?contains(scope,'rg-agent-aks-lab')].{role:roleDefinitionName,principalType:principalType,scope:scope}" -o table | sed -E 's#/subscriptions/[^ ]*/providers/##'
Role                                                        PrincipalType     Scope
----------------------------------------------------------  ----------------  -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
Contributor                                                 ServicePrincipal  /subscriptions/<subscription-id>/resourceGroups/MC_rg-agent-aks-lab_aks-agent-lab_swedencentral
Network Contributor                                         ServicePrincipal  Microsoft.Network/virtualNetworks/vnet-agent-aks
Storage Blob Data Contributor                               User              Microsoft.Storage/storageAccounts/stagentaksaj3so
Azure Kubernetes Service RBAC Cluster Admin                 User              Microsoft.ContainerService/managedClusters/aks-agent-lab
AcrPull                                                     ServicePrincipal  Microsoft.ContainerRegistry/registries/acragentaksaj3so
Kubernetes Extension Contributor                            ServicePrincipal  Microsoft.ContainerService/managedClusters/aks-agent-lab
Managed Identity Federated Identity Credential Contributor  ServicePrincipal  Microsoft.ManagedIdentity/userAssignedIdentities/id-foundry-workload
Reader                                                      ServicePrincipal  Microsoft.ContainerService/managedClusters/aks-agent-lab
Storage Blob Data Contributor                               ServicePrincipal  Microsoft.Storage/storageAccounts/stsnapaksaj3so
AcrPull                                                     ServicePrincipal  Microsoft.ContainerRegistry/registries/acragentaksaj3so
Storage Blob Data Contributor                               ServicePrincipal  Microsoft.Storage/storageAccounts/stagentaksaj3so/blobServices/default/containers/agent-files
```

## 8. Foundry configuration

- Local authentication (keys) disabled; public access limited to the operator IP; private endpoint in `pe-subnet`.
- `networkInjections`: scenario `agent`, subnet `agent-subnet2`.
- `agentHostingConfigurations`: `ManagedCluster`, with the cluster, the two identities and the snapshot storage.
- API version used for the account: `2026-11-15-preview`.

Microsoft documents AKS hosting and subnet injection separately. The pages read for this lab do not describe them together; this lab deployed both on one account and it worked.

Output ([`verification/06-foundry.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/06-foundry.txt)):

```text
$ az rest -m get --url '/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryk8saj3so?api-version=2026-11-15-preview' --query 'properties.{publicNetworkAccess:publicNetworkAccess,localAuthDisabled:disableLocalAuth,networkInjections:networkInjections,agentHosting:agentHostingConfigurations}' -o json
{
  "agentHosting": [
    {
      "clusterResourceId": "/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.ContainerService/managedClusters/aks-agent-lab",
      "hostingManagementIdentityResourceId": "/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-foundry-hosting",
      "hostingType": "ManagedCluster",
      "name": "aks",
      "storageAccountResourceId": "/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.Storage/storageAccounts/stsnapaksaj3so",
      "workloadIdentityResourceId": "/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-foundry-workload"
    }
  ],
  "localAuthDisabled": true,
  "networkInjections": [
    {
      "scenario": "agent",
      "subnetArmId": "/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.Network/virtualNetworks/vnet-agent-aks/subnets/agent-subnet2",
      "useMicrosoftManagedNetwork": false
    }
  ],
  "publicNetworkAccess": "Enabled"
}

$ az rest -m get --url '/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryk8saj3so/projects/proj-aks/connections?api-version=2025-04-01-preview' --query 'value[].{name:name,category:properties.category,auth:properties.authType}' -o table
Name            Category           Auth
--------------  -----------------  ---------------
appinsights     AppInsights        ApiKey
acr-connection  ContainerRegistry  ManagedIdentity

$ az cognitiveservices account deployment list -g rg-agent-aks-lab -n foundryk8saj3so --query '[].{name:name,version:properties.model.version,sku:sku.name}' -o table
Name        Version     Sku
----------  ----------  --------------
gpt-6-luna  2026-09-22  GlobalStandard
```

## 9. Agent code

The agent gives the model three tools: `write_file`, `read_file`, `list_files`. The loop runs the requested tool with the agent's own identity and returns the result to the model, at most 6 rounds. `list_files` also reports the storage IP, which shows that the private endpoint is used.

### agent/main.py

Source: [`agent/main.py`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent/main.py)

````python
"""Hosted agent that writes, reads and lists blobs in a private storage account with its own identity."""
import asyncio
import json
import os
import socket
from urllib.parse import urlparse

from azure.ai.agentserver.responses import (
    CreateResponse, ResponseContext, ResponsesAgentServerHost, ResponsesServerOptions, TextResponse,
)
from azure.ai.projects import AIProjectClient
from azure.identity import DefaultAzureCredential
from azure.storage.blob import ContainerClient

_model = os.environ["AZURE_AI_MODEL_DEPLOYMENT_NAME"]
_container_url = os.environ["CONTAINER_URL"]
_credential = DefaultAzureCredential()
_responses = AIProjectClient(
    endpoint=os.environ["FOUNDRY_PROJECT_ENDPOINT"], credential=_credential
).get_openai_client().responses
_container = ContainerClient.from_container_url(_container_url, credential=_credential)


def write_file(name: str, content: str) -> dict:
    _container.upload_blob(name, content.encode(), overwrite=True)
    return {"written": name, "bytes": len(content.encode())}


def read_file(name: str) -> dict:
    return {"name": name, "content": _container.download_blob(name).readall().decode("utf-8", "replace")[:20000]}


def list_files() -> dict:
    host = urlparse(_container_url).hostname
    # storage_ip shows whether the private endpoint was used
    return {"files": [b.name for b in _container.list_blobs()], "storage_ip": socket.gethostbyname(host)}


FUNCS = {"write_file": write_file, "read_file": read_file, "list_files": list_files}


def _tool(name: str, description: str, *params: str) -> dict:
    return {"type": "function", "name": name, "description": description, "strict": True,
            "parameters": {"type": "object", "properties": {p: {"type": "string"} for p in params},
                           "required": list(params), "additionalProperties": False}}


TOOLS = [
    _tool("write_file", "Create or overwrite a text file in storage.", "name", "content"),
    _tool("read_file", "Read a text file from storage.", "name"),
    _tool("list_files", "List the files in storage and show the storage IP address."),
]


def _run(user_input: str) -> str:
    items = [{"role": "user", "content": user_input}]
    trace = []
    for _ in range(6):
        r = _responses.create(model=_model, input=items, tools=TOOLS, store=False,
                              include=["reasoning.encrypted_content"],
                              instructions="You manage files in storage using the tools. Report tool errors verbatim.")
        calls = [o for o in r.output if o.type == "function_call"]
        if not calls:
            return r.output_text + "\n\ntool results: " + json.dumps(trace)
        items += [o.model_dump(exclude_none=True) for o in r.output]
        for c in calls:
            try:
                result = FUNCS[c.name](**json.loads(c.arguments))
            except Exception as exc:  # the error is part of the test result
                result = {"error": f"{type(exc).__name__}: {exc}"}
            trace.append({c.name: result})
            items.append({"type": "function_call_output", "call_id": c.call_id, "output": json.dumps(result)})
    return "stopped after 6 tool rounds: " + json.dumps(trace)


app = ResponsesAgentServerHost(options=ResponsesServerOptions())


@app.response_handler
async def handler(request: CreateResponse, context: ResponseContext, _cancel: asyncio.Event):
    text = await context.get_input_text() or "List the files."
    out = await asyncio.get_running_loop().run_in_executor(None, _run, text)
    return TextResponse(context, request, text=out)


app.run()
````

### agent/Dockerfile

Source: [`agent/Dockerfile`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent/Dockerfile)

````dockerfile
FROM ghcr.io/astral-sh/uv:0.11.7 AS uv
FROM python:3.12-slim

ENV PYTHONNOUSERSITE=1

COPY --from=uv /uv /uvx /bin/

WORKDIR /app/user_agent
COPY pyproject.toml uv.lock uv.toml ./
RUN uv sync --frozen --no-dev --no-install-project
RUN uv pip install --python .venv/bin/python "azure-storage-blob>=12.19,<13"

COPY . .

EXPOSE 8088

# Precompile Python bytecode at build time so cold starts don't pay for it.
# These base images ship almost none of the standard library precompiled
# (~2% of stdlib .py files, on both Debian-slim and Azure Linux), so without
# this every new container recompiles hundreds of stdlib modules on first
# import. Dependencies are best-effort (`|| true`) so a stray unparsable file
# vendored by a third-party package can't fail the build; application code is
# compiled strictly so a syntax error surfaces at build time rather than at
# container start.
# PYTHONDONTWRITEBYTECODE is cleared for these commands only: it blocks
# bytecode *writes*, not *reads*, so images that set it still benefit.
RUN PYTHONDONTWRITEBYTECODE= .venv/bin/python -m compileall -q $(.venv/bin/python -c "import sysconfig as s; print(s.get_paths()['stdlib'], s.get_paths()['purelib'])") || true; \
    PYTHONDONTWRITEBYTECODE= .venv/bin/python -m compileall -q -x '[.]venv' .

CMD ["/app/user_agent/.venv/bin/python", "main.py"]
````

### agent/pyproject.toml

Source: [`agent/pyproject.toml`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent/pyproject.toml)

````toml
[project]
name = "hello-world-python-responses"
version = "0.1.0"
description = "A Microsoft Foundry hosted agent using the Responses protocol."
requires-python = ">=3.12"
dependencies = [
    "azure-ai-agentserver-responses==2.1.0",
    "azure-ai-projects==2.0.1",
    "azure-identity==1.25.3",
    "debugpy",
    # azure-ai-projects imports httpx directly, while OpenAI 3 uses httpx2.
    "httpx<1",
    "openai<3",
]
````

## 10. Deployment

Prerequisites: Azure CLI, Owner (or Contributor plus RBAC Administrator) on the subscription, and at least 14 free vCPUs in the region for the two nodes (more during upgrades).

```bash
RG=rg-agent-aks-lab
az group create -n $RG -l swedencentral
az provider register -n Microsoft.KubernetesConfiguration --wait
MYIP=$(curl -s https://api.ipify.org); ME=$(az ad signed-in-user show --query id -o tsv)
az deployment group create -g $RG -f infra/base.bicep    -p myIp=$MYIP myObjectId=$ME
az deployment group create -g $RG -f infra/foundry.bicep -p myIp=$MYIP myObjectId=$ME
scripts/deploy.sh
scripts/test.sh
```

**How far these files are tested.** The live environment was first built for Microsoft-managed hosting, then the cluster was upgraded in place and the AKS-bound Foundry resource added. `base.bicep` describes the resulting state. Both templates were compared with the live resources using `az deployment group what-if`, but they have **not** been deployed into an empty resource group. `deploy.sh` runs the same commands that created the live agent, but was not run again in this form.

### infra/base.bicep

Source: [`infra/base.bicep`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/infra/base.bicep)

````bicep
// Everything the Foundry resource needs before it is created: network, AKS, registry,
// file storage, private DNS zones and monitoring. Deploy this first, then foundry.bicep.
param location string = resourceGroup().location
param suffix string = substring(uniqueString(resourceGroup().id), 0, 5)
@description('Object ID of the person who runs kubectl against the cluster.')
param myObjectId string
param myIp string

var storageName = 'stagentaks${suffix}'
var zoneNames = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
  'privatelink.blob.${environment().suffixes.storage}'
]

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-agent-aks'
  location: location
  properties: {
    addressSpace: { addressPrefixes: [ '172.16.0.0/16' ] }
    subnets: [
      { name: 'agent-subnet2', properties: { addressPrefix: '172.16.2.0/24', delegations: [ { name: 'apps', properties: { serviceName: 'Microsoft.App/environments' } } ] } }
      { name: 'pe-subnet', properties: { addressPrefix: '172.16.1.0/24' } }
      { name: 'aks-subnet', properties: { addressPrefix: '172.16.4.0/22' } }
    ]
  }
}

resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [for z in zoneNames: { name: z, location: 'global' }]
resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [for (z, i) in zoneNames: {
  parent: zones[i]
  name: 'link'
  location: 'global'
  properties: { virtualNetwork: { id: vnet.id }, registrationEnabled: false }
}]

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: 'acragentaks${suffix}'
  location: location
  sku: { name: 'Basic' }
}

resource aks 'Microsoft.ContainerService/managedClusters@2025-10-01' = {
  name: 'aks-agent-lab'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    dnsPrefix: 'aks-agent-${suffix}'
    enableRBAC: true
    aadProfile: { managed: true, enableAzureRBAC: true }
    oidcIssuerProfile: { enabled: true }
    securityProfile: { workloadIdentity: { enabled: true } }
    networkProfile: { networkPlugin: 'azure', networkPluginMode: 'overlay', networkPolicy: 'azure', podCidr: '10.244.0.0/16', serviceCidr: '10.0.0.0/16', dnsServiceIP: '10.0.0.10' }
    agentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        count: 1
        vmSize: 'Standard_D4ds_v5'
        osType: 'Linux'
        osSKU: 'AzureLinux'
        vnetSubnetID: vnet.properties.subnets[2].id
      }
      {
        // agent sessions run here, each in its own Kata VM
        name: 'sandbox'
        mode: 'User'
        count: 1
        vmSize: 'Standard_D8as_v5'
        osType: 'Linux'
        osSKU: 'AzureLinux'
        workloadRuntime: 'KataVmIsolation'
        nodeLabels: { 'agents.ai.azure.com/sandbox-node': 'true' }
        vnetSubnetID: vnet.properties.subnets[2].id
      }
    ]
  }
}

resource st 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Deny', ipRules: [ { value: myIp, action: 'Allow' } ] }
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
  }
}
resource blob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = { parent: st, name: 'default' }
resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = { parent: blob, name: 'agent-files' }

resource stPe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${storageName}'
  location: location
  properties: {
    subnet: { id: vnet.properties.subnets[1].id }
    privateLinkServiceConnections: [ { name: 'blob', properties: { privateLinkServiceId: st.id, groupIds: [ 'blob' ] } } ]
  }
}
resource stDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: stPe
  name: 'default'
  properties: { privateDnsZoneConfigs: [ { name: 'blob', properties: { privateDnsZoneId: zones[3].id } } ] }
  dependsOn: [ links ]
}

resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'law-agent-lab'
  location: location
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: 30 }
}
resource appi 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-agent-lab'
  location: location
  kind: 'web'
  properties: { Application_Type: 'web', WorkspaceResourceId: law.id }
}

var netContributor = '4d97b98b-1d4f-4787-a291-c67834d212e7'
var aksClusterAdmin = 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b'
// lets AKS create the internal load balancer in the VNet
resource aksNet 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vnet
  name: guid(vnet.id, aks.id, netContributor)
  properties: { principalId: aks.identity.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', netContributor) }
}
resource meAks 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: aks
  name: guid(aks.id, myObjectId, aksClusterAdmin)
  properties: { principalId: myObjectId, principalType: 'User', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', aksClusterAdmin) }
}
````

### infra/foundry.bicep

Source: [`infra/foundry.bicep`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/infra/foundry.bicep)

````bicep
// Foundry resource whose hosted agents run on your own AKS cluster, with subnet injection.
// Needs base.bicep first. The AKS binding can only be set when the account is created.
param location string = resourceGroup().location
param suffix string = substring(uniqueString(resourceGroup().id), 0, 5)
param myIp string
@description('Object ID of the person who calls the agent.')
param myObjectId string

var accountName = 'foundryk8s${suffix}'
var vnetId = resourceId('Microsoft.Network/virtualNetworks', 'vnet-agent-aks')
var peSubnetId = '${vnetId}/subnets/pe-subnet'
var roles = {
  reader: 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
  extensionContributor: '85cb6faf-e071-4c9b-8136-154b5a04f717'
  ficContributor: '7e559ce2-48d7-4b27-9128-fa1b247f1308'
  blobContributor: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
  acrPull: '7f951dda-4ed3-4680-a7ca-43fe172d538d'
  foundryUser: '53ca6127-db72-4b80-b1b0-d745d6d5456d'
}

resource aks 'Microsoft.ContainerService/managedClusters@2024-09-01' existing = { name: 'aks-agent-lab' }
resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = { name: 'acragentaks${suffix}' }

resource hostingId 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = { name: 'id-foundry-hosting', location: location }
resource workloadId 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = { name: 'id-foundry-workload', location: location }

// Dedicated account for agent session snapshots, private endpoint only
resource snap 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: 'stsnapaks${suffix}'
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: { accessTier: 'Hot', publicNetworkAccess: 'Disabled', allowSharedKeyAccess: false, allowBlobPublicAccess: false, supportsHttpsTrafficOnly: true, minimumTlsVersion: 'TLS1_2', isHnsEnabled: false }
}
resource snapPe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${snap.name}'
  location: location
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [ { name: 'blob', properties: { privateLinkServiceId: snap.id, groupIds: [ 'blob' ] } } ]
  }
}
resource snapDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: snapPe
  name: 'default'
  properties: { privateDnsZoneConfigs: [ { name: 'blob', properties: { privateDnsZoneId: resourceId('Microsoft.Network/privateDnsZones', 'privatelink.blob.${environment().suffixes.storage}') } } ] }
}

resource r1 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: aks
  name: guid(aks.id, hostingId.id, roles.reader)
  properties: { principalId: hostingId.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.reader) }
}
resource r2 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: aks
  name: guid(aks.id, hostingId.id, roles.extensionContributor)
  properties: { principalId: hostingId.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.extensionContributor) }
}
resource r3 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: workloadId
  name: guid(workloadId.id, hostingId.id, roles.ficContributor)
  properties: { principalId: hostingId.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.ficContributor) }
}
resource r4 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: snap
  name: guid(snap.id, workloadId.id, roles.blobContributor)
  properties: { principalId: workloadId.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.blobContributor) }
}
resource r5 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, aks.id, 'kubelet', roles.acrPull)
  properties: { principalId: aks.properties.identityProfile.kubeletidentity.objectId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPull) }
}

#disable-next-line BCP081
resource account 'Microsoft.CognitiveServices/accounts@2026-11-15-preview' = {
  name: accountName
  location: location
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned, UserAssigned', userAssignedIdentities: { '${hostingId.id}': {} } }
  properties: {
    allowProjectManagement: true
    customSubDomainName: accountName
    disableLocalAuth: true
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Deny', ipRules: [ { value: myIp } ], bypass: 'AzureServices' }
    networkInjections: [ { scenario: 'agent', subnetArmId: '${vnetId}/subnets/agent-subnet2', useMicrosoftManagedNetwork: false } ]
    agentHostingConfigurations: [ {
      name: 'aks'
      hostingType: 'ManagedCluster'
      clusterResourceId: aks.id
      hostingManagementIdentityResourceId: hostingId.id
      storageAccountResourceId: snap.id
      workloadIdentityResourceId: workloadId.id
    } ]
  }
  dependsOn: [ r1, r2, r3, r4, r5 ]
}

#disable-next-line BCP081
resource project 'Microsoft.CognitiveServices/accounts/projects@2025-04-01-preview' = {
  parent: account
  name: 'proj-aks'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: { displayName: 'proj-aks' }
}
resource projPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, account.id, 'proj', roles.acrPull)
  properties: { principalId: project.identity.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPull) }
}


resource me 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: account
  name: guid(account.id, myObjectId, roles.foundryUser)
  properties: { principalId: myObjectId, principalType: 'User', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.foundryUser) }
}

#disable-next-line BCP081
resource model 'Microsoft.CognitiveServices/accounts/deployments@2025-04-01-preview' = {
  parent: account
  name: 'gpt-6-luna'
  sku: { name: 'GlobalStandard', capacity: 30 }
  properties: { model: { name: 'gpt-6-luna', format: 'OpenAI', version: '2026-09-22' } }
  dependsOn: [ project ]
}

resource appi 'Microsoft.Insights/components@2020-02-02' existing = { name: 'appi-agent-lab' }
// traces in the Foundry portal
#disable-next-line BCP081
resource tracing 'Microsoft.CognitiveServices/accounts/projects/connections@2025-04-01-preview' = {
  parent: project
  name: 'appinsights'
  properties: {
    category: 'AppInsights'
    target: appi.id
    authType: 'ApiKey'
    credentials: { key: appi.properties.ConnectionString }
    isSharedToAll: true
    metadata: { ApiType: 'Azure', ResourceId: appi.id }
  }
}
#disable-next-line BCP081
resource registry 'Microsoft.CognitiveServices/accounts/projects/connections@2025-04-01-preview' = {
  parent: project
  name: 'acr-connection'
  properties: {
    category: 'ContainerRegistry'
    target: acr.properties.loginServer
    authType: 'ManagedIdentity'
    isSharedToAll: true
    metadata: { ResourceId: acr.id }
    credentials: { clientId: project.identity.principalId, resourceId: acr.id }
  }
}

var zoneNames = [ 'privatelink.cognitiveservices.azure.com', 'privatelink.openai.azure.com', 'privatelink.services.ai.azure.com' ]
resource pe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${accountName}'
  location: location
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [ { name: 'account', properties: { privateLinkServiceId: account.id, groupIds: [ 'account' ] } } ]
  }
  dependsOn: [ project ]
}
resource peDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: pe
  name: 'default'
  properties: { privateDnsZoneConfigs: [for z in zoneNames: { name: replace(z, '.', '-'), properties: { privateDnsZoneId: resourceId('Microsoft.Network/privateDnsZones', z) } }] }
}

output accountName string = accountName
output projectPrincipalId string = project.identity.principalId
````

### scripts/env.sh

Source: [`scripts/env.sh`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/scripts/env.sh)

````bash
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
````

### scripts/deploy.sh

Source: [`scripts/deploy.sh`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/scripts/deploy.sh)

````bash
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
````

## 11. Tests and results

### scripts/test.sh

Source: [`scripts/test.sh`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/scripts/test.sh)

````bash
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
````

Output ([`verification/09-end-to-end.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/09-end-to-end.txt)):

```text
> Write a file verification.txt containing: verification run on AKS
Created `verification.txt` containing: `verification run on AKS`

tool results: [{"write_file": {"written": "verification.txt", "bytes": 23}}]

> Read verification.txt and quote it
> verification run on AKS

tool results: [{"read_file": {"name": "verification.txt", "content": "verification run on AKS"}}]

> List the files and tell me the storage IP
Files: after-lockdown.txt, aks-proof.txt, from-aks.txt, hello.txt, <user>.txt, notes.txt, playground-aks.txt, playground.txt, test-7781.txt, verification.txt

Storage IP: 172.16.1.7

tool results: [{"list_files": {"files": ["after-lockdown.txt", "aks-proof.txt", "from-aks.txt", "hello.txt", "<user>.txt", "notes.txt", "playground-aks.txt", "playground.txt", "test-7781.txt", "verification.txt"], "storage_ip": "172.16.1.7"}}]
```

Output ([`verification/07-storage.txt`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/verification/07-storage.txt)):

```text
$ az storage account list -g rg-agent-aks-lab --query '[].{name:name,publicAccess:publicNetworkAccess,defaultAction:networkRuleSet.defaultAction,sharedKey:allowSharedKeyAccess}' -o table
Name             PublicAccess    DefaultAction    SharedKey
---------------  --------------  ---------------  -----------
stagentaksaj3so  Enabled         Deny             False
stsnapaksaj3so   Disabled        Allow            False

$ az storage blob list --account-name stagentaksaj3so -c agent-files --auth-mode login --query '[].{name:name,bytes:properties.contentLength}' -o table
Name                Bytes
------------------  -------
after-lockdown.txt  34
aks-proof.txt       5
from-aks.txt        34
hello.txt           27
notes.txt           11
playground-aks.txt  24
playground.txt      35
verification.txt    23
```

**Figure: Playground: write and list, with the log stream of the AKS pod on the right**

![Playground: write and list, with the log stream of the AKS pod on the right](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/06-playground.png)

## 12. Monitoring: how to see that requests run on AKS

The **Code asset** field in Foundry only names the container image; it looks the same wherever the agent runs. These show the actual execution:

| Where | What you see |
|---|---|
| `scripts/monitor.sh` | Requests in `foundry-router`, agent pods, agent container logs |
| AKS portal, Workloads, namespace `foundry-proj-...` | One `sbx-...` deployment per session |
| Foundry playground, Log stream | Live log of the sandbox pod |
| Foundry Traces tab | Each agent invocation |

Example from 2026-12-28. The same request ID appears in the router and in the agent container:

```text
router  2026-12-28T17:23:09 POST /responses 200 5390ms d03b0dd1-be47-46c6-be64-b2109e989652 sbx-fe9dfa833164
agent   17:23:14 Inbound POST /responses completed with status 200 in 5386.5ms (x-request-id: d03b0dd1-be47-46c6-be64-b2109e989652)
```

Observed behaviour:

- A request without a conversation starts a new session, so a new sandbox pod. The first request waits while the pod starts (the router logs `503` readiness probes during that time).
- One sandbox node holds about 10 sessions. A full node returns `aks_insufficient_capacity`. Sending the same `agent_session_id` reuses a pod. See [docs/](docs/).
- Idle sandboxes are scaled to `0/0`. Their `kubectl` logs are gone then. To keep logs, send them to Log Analytics (for example Container insights); this was not set up here.

### scripts/monitor.sh

Source: [`scripts/monitor.sh`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/scripts/monitor.sh)

````bash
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
````

## 13. Traces

**Figure: Traces of files-agent**

![Traces of files-agent](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/07-traces.png)

**Figure: One invoke_agent trace**

![One invoke_agent trace](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/08-trace-detail.png)

Model calls appear as separate traces from `invoke_agent`. A likely cause is that the agent runs its tool loop with `run_in_executor`, which does not carry the trace context; this was not verified.

The agent log shows a few `Connection refused` warnings from the trace exporter. They happened while the telemetry pod on the node was restarting; the exporter retried and no `Failed to export` message was logged.

## 14. Problems met and fixes

| Problem | Fix |
|---|---|
| Existing Foundry resource cannot be bound to AKS | Created a new one, then deleted the old one |
| `KataVmIsolation` rejected with API version 2025-05-01 | Use `2025-10-01` |
| Enabling network policy failed with `InsufficientVCPUQuota` (20 vCPU) | Removed the sandbox pool, applied the policy, created the pool again |
| A request failed with `aks_insufficient_capacity` | Too many sessions on one node; reuse `agent_session_id` or add nodes |
| Capability host request returned a conflict | None needed: Foundry had already created it |
| Deleting the old account failed while its project existed | Waited for the project deletion to finish |
| Old delegated subnet `InUseSubnetCannotBeDeleted` | Waited; Azure released it about 20 minutes after the purge was requested |

## 15. Limits, not tested, cost and cleanup

Not supported on your own AKS (per Microsoft, preview): deploy from source code, session compute exec, session ports, Azure Policy egress governance, memory snapshots, private skill catalog.

Not tested: deployment into an empty resource group, custom NSG or firewall rules, private registry, private AKS API server, access to storage from a non-allowed network, whether model calls from the pod use the private endpoint, contents of the snapshot storage, scaling and load.

Cost: the two nodes and private endpoints bill all the time. Roughly 15 USD per day for the nodes; check the Azure pricing calculator.

```bash
az aks stop -g rg-agent-aks-lab -n aks-agent-lab     # stop paying for nodes between tests
az group delete -n rg-agent-aks-lab                  # remove everything
az cognitiveservices account purge -g rg-agent-aks-lab -n <foundry-name> -l swedencentral
```

Stopping the cluster stops the agents. Restart behaviour was not tested.

## 16. References

- <https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agent-own-aks>
- <https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agent-own-aks-architecture-resources>
- <https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/hosted-agent-own-aks-prerequisites>
- <https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/manually-prepare-hosted-agent-own-aks-resources>
- <https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/byo-aks-network-and-firewall-rules>
- <https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/deploy-hosted-agent>
- <https://learn.microsoft.com/en-us/azure/templates/microsoft.cognitiveservices/accounts>
- <https://github.com/Azure-Samples/foundry-hosted-agents-on-your-aks>
