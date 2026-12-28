# Foundry hosted agent with subnet injection: private Storage and AKS access

| | |
|---|---|
| Status | Lab / proof of concept. Not production ready (see section 23) |
| Tested on | 2026-12-28 |
| Region | Sweden Central (`swedencentral`) |
| Resource group | `rg-agent-aks-lab` |
| Repository | <https://github.com/TM-Consulting/foundry-hosted-agent-private-network> |

## Contents

1. [Summary](#1-summary)
2. [Concepts](#2-concepts)
3. [Architecture](#3-architecture)
4. [Foundry and AKS: the difference and how they communicate](#4-foundry-and-aks-the-difference-and-how-they-communicate)
5. [Hosted agent running on your own AKS (preview, not tested)](#5-hosted-agent-running-on-your-own-aks-preview-not-tested)
6. [Azure resources](#6-azure-resources)
7. [Network configuration](#7-network-configuration)
8. [DNS configuration](#8-dns-configuration)
9. [NSG, routing and firewall](#9-nsg-routing-and-firewall)
10. [AKS configuration](#10-aks-configuration)
11. [Storage configuration](#11-storage-configuration)
12. [Identities and role assignments](#12-identities-and-role-assignments)
13. [Foundry, registry and agents configuration](#13-foundry-registry-and-agents-configuration)
14. [The files agent](#14-the-files-agent)
15. [The network probe agent and the AKS app](#15-the-network-probe-agent-and-the-aks-app)
16. [Deployment from scratch](#16-deployment-from-scratch)
17. [How to test](#17-how-to-test)
18. [Playground examples](#18-playground-examples)
19. [Traces](#19-traces)
20. [Verification](#20-verification)
21. [Troubleshooting](#21-troubleshooting)
22. [Cost and cleanup](#22-cost-and-cleanup)
23. [Limits and next steps](#23-limits-and-next-steps)
24. [Source code](#24-source-code)
25. [References](#25-references)

## 1. Summary

The goal was to run a **Microsoft Foundry hosted agent** inside our own virtual network and have it **write and read files in a storage account** over a private path. A second test checked that the same kind of agent can call a service running on **AKS** behind an internal load balancer.

| Test | Result |
|---|---|
| Hosted agent becomes `active` in the injected subnet | Passed |
| Agent writes a file to Blob Storage | Passed (27 bytes) |
| Agent reads the file back | Passed |
| Agent lists files; storage host resolves to a private IP | Passed (`172.16.1.7`) |
| Agent calls AKS internal load balancer by IP | Passed (HTTP 200) |
| Agent calls AKS internal load balancer by private DNS name | Passed (HTTP 200) |
| AKS sees the request coming from the agent subnet | Passed (source `172.16.0.122`) |

No Azure Firewall, NSG or route table was needed for any of these.

All code, screenshots and command outputs are in the public repository: <https://github.com/TM-Consulting/foundry-hosted-agent-private-network>

Screenshots were taken from the Azure and Foundry portals on 2026-12-28. Grey boxes hide account details, IP addresses and IDs.

## 2. Concepts

| Term | Meaning |
|---|---|
| Hosted agent | Your own code, packaged as a container image, run by Foundry Agent Service. Each session runs in its own isolated sandbox |
| Subnet injection (network injection) | The agent's outbound traffic leaves from a subnet in your VNet, delegated to `Microsoft.App/environments` |
| Capability host | Resource that enables Agent Service on the account and project |
| Agent identity | Microsoft Entra identity created for each agent. The code signs in with it; no keys are stored |
| Private endpoint | A private IP in your VNet for an Azure service |

Important rules:

- Network injection **must be set when the Foundry account is created**. It cannot be added later, removed, or moved to another subnet.
- The delegated subnet is dedicated to **one** Foundry account. AKS cannot be placed in it.
- The Foundry account and the VNet must be in the same region.
- The subnet must be `/27` or larger (`/24` recommended for production) and use RFC 1918 addresses.

## 3. Architecture

```
  Operator laptop
        |  HTTPS + Entra ID token (Foundry public endpoint, limited to one IP)
        v
  +---------------------------- Foundry account / project ----------------------------+
  |                                                                                   |
  +----------------------------------------+------------------------------------------+
                                           | runs the agent in
                                           v
  +------------------------------ vnet-agent-aks 172.16.0.0/16 -----------------------+
  |                                                                                   |
  |  agent-subnet 172.16.0.0/24  (delegated to Microsoft.App/environments)            |
  |    hosted agent sandbox                                                           |
  |        |                                   |                                      |
  |        v                                   v                                      |
  |  pe-subnet 172.16.1.0/24             aks-subnet 172.16.4.0/22                     |
  |    Storage blob   172.16.1.7           internal load balancer 172.16.7.200        |
  |    Foundry        172.16.1.4-6           -> pod (sample web page)                 |
  |                                                                                   |
  +-----------------------------------------------------------------------------------+
```

### Request flow for "write a file"

1. The caller sends a request to the agent endpoint of the project, with an Entra ID token.
2. Foundry routes it to the hosted agent sandbox in `agent-subnet`.
3. The agent code sends the text and the tool definitions to the model (`gpt-6-luna`).
4. The model asks for the `write_file` tool.
5. The code uploads the blob. `stagentaksaj3so.blob.core.windows.net` resolves through the private DNS zone to `172.16.1.7`.
6. The code returns the tool result to the model, which writes the final answer.

### How a name becomes a private IP

```
agent code asks for  stagentaksaj3so.blob.core.windows.net
  -> public DNS returns an alias  stagentaksaj3so.privatelink.blob.core.windows.net
  -> the private DNS zone linked to the VNet answers  172.16.1.7
  -> traffic goes agent-subnet -> private endpoint in pe-subnet -> Storage
```

## 4. Foundry and AKS: the difference and how they communicate

**Foundry and AKS do different jobs in this lab.**

| | Microsoft Foundry | AKS (`aks-agent-lab`) |
|---|---|---|
| What it is here | The service that **runs the agent** | A separate application the agent **calls** |
| What runs on it | `files-agent` and `net-probe` containers | One sample web page (`hello`) |
| Who manages the servers | Microsoft | You (the node pool) |
| Visible in `kubectl get pods`? | The agents are **not** there | Only the `hello` pod |
| Needed for the storage goal? | Yes | **No.** It can be deleted |

### How the agent talks to AKS

It is a plain HTTP call over your virtual network. There is no connector, plug-in or registration between Foundry and AKS.

```
1. You            -> Foundry endpoint        HTTPS + Entra ID token
2. Foundry        -> agent sandbox           Microsoft runs your container
3. agent code     -> asks DNS for hello.lab.internal        -> 172.16.7.200
4. agent sandbox  -> leaves through agent-subnet (e.g. 172.16.0.100)
5.                -> AKS internal load balancer 172.16.7.200:80   (aks-subnet)
6.                -> pod 10.244.0.177:80, and the answer goes back the same way
```

The connection is **started by the agent**. AKS never calls Foundry. These four things make it work:

1. Network injection, so the agent's traffic leaves from your VNet.
2. An AKS service of type `LoadBalancer` marked internal, with a fixed private IP.
3. A private DNS record (optional; calling the IP also works).
4. No NSG blocking the path (the default `AllowVnetInBound` rule allows it).

**Azure roles play no part in this call.** The sample page has no authentication: anything in the VNet can call it. A real API on AKS should require a token and check it.

The whole call is this code (from `agent/main.py`):

```python
with urllib.request.urlopen("http://hello.lab.internal", timeout=10) as r:
    print(r.status, r.read(200))
```

## 5. Hosted agent running on your own AKS (preview, not tested)

Microsoft also has a **preview** option where the hosted agent itself runs on **your** AKS cluster. **This lab does not use it, and it was not tested.** The information below is from Microsoft Learn.

| | This lab (tested) | Hosted agent on your own AKS (preview, not tested) |
|---|---|---|
| Where agent code runs | Microsoft-managed sandbox | A dedicated node pool in your cluster |
| Chosen when | n/a | When the Foundry resource is created |
| How Foundry reaches it | n/a | Foundry calls a `foundry-router` load balancer in your cluster on TCP 443 (internal with private networking) |
| What gets installed | Nothing | An AKS cluster extension installed by Foundry |
| You manage | VNet, DNS, endpoints | Also the cluster, node pools and egress rules |

Requirements listed by Microsoft:

- AKS Standard, Kubernetes 1.31 or later (not AKS Automatic or Arc)
- Azure CNI Overlay or Pod Subnet, with network policy enabled
- OIDC issuer and Workload Identity enabled
- A user node pool on Azure Linux with `KataVmIsolation` (recommended `Standard_D8as_v5`), labelled `agents.ai.azure.com/sandbox-node=true`
- Foundry account, AKS and storage account in the same subscription; AKS in the Foundry region
- `Owner`, or `Contributor` plus `Role Based Access Control Administrator`

Some regions send this traffic over the public network (Japan West, Poland Central, Switzerland West, UK West, West Central US). Sweden Central is not in that list.

How to create it (Microsoft sample, not run here):

```bash
az extension add --name aks-preview --upgrade
az extension add --name application-insights --upgrade
azd extension install microsoft.foundry --source azd
az provider register --namespace Microsoft.KubernetesConfiguration
git clone https://github.com/Azure-Samples/foundry-hosted-agents-on-your-aks
# set AZURE_SUBSCRIPTION_ID, AZURE_LOCATION, RESOURCE_GROUP, AKS_NAME, KUBERNETES_VERSION
# run the provision_aks script once to preview, then again with --apply
```

Sources: [overview](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agent-own-aks), [prerequisites](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/hosted-agent-own-aks-prerequisites), [network rules](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/byo-aks-network-and-firewall-rules), [feature availability](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agent-own-aks-feature-availability).

## 6. Azure resources

| Name | Type | Purpose |
|---|---|---|
| `vnet-agent-aks` | Virtual network | All private traffic |
| `foundryaksaj3so` | Foundry account (`AIServices`, S0) | Network-injected account |
| `proj-aks` | Foundry project | Hosts the agents |
| `gpt-6-luna` (`2026-09-22`) | Model deployment, GlobalStandard, capacity 30 | Used by the files agent |
| `acragentaksaj3so` | Container registry (Basic) | Agent images `filesagent:v1`, `netprobe:v1` |
| `stagentaksaj3so` | Storage account (Standard_LRS) | Container `agent-files` |
| `aks-agent-lab` | AKS 1.36.6, 1 node `Standard_B2s_v2`, Azure CNI Overlay | Target for the network test |
| `pe-foundryaksaj3so`, `pe-stagentaksaj3so` | Private endpoints | Private access to Foundry and Blob |
| 5 private DNS zones | See section 8 | Name resolution |
| `MC_rg-agent-aks-lab_aks-agent-lab_swedencentral` | Resource group | Managed by AKS (nodes, load balancer) |

**Figure: Resource group rg-agent-aks-lab**

![Resource group rg-agent-aks-lab](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/01-resource-group.png)


Added for tracing: `law-agent-lab` (Log Analytics workspace) and `appi-agent-lab` (Application Insights), connected to the project as `appinsights`.

## 7. Network configuration

### Subnets

| Subnet | Prefix | Delegation | Content |
|---|---|---|---|
| `agent-subnet` | `172.16.0.0/24` | `Microsoft.App/environments` | Agent sandboxes. The platform adds the `legionservicelink` service association link |
| `pe-subnet` | `172.16.1.0/24` | none | Private endpoints |
| `aks-subnet` | `172.16.4.0/22` | none | AKS node and internal load balancer |

AKS internal ranges: pods `10.244.0.0/16`, services `10.0.0.0/16`, cluster DNS `10.0.0.10`.

Address ranges to avoid for the agent VNet: `169.254.0.0/16`, `172.30.0.0/16`, `172.31.0.0/16`, `192.0.2.0/24`, `0.0.0.0/8`, `127.0.0.0/8`, `100.100.0.0/17`, `100.100.192.0/19`, `100.100.224.0/19`. Microsoft also says not to put private endpoints in `192.168.0.0/24`.

**Figure: Subnets: only agent-subnet is delegated; no NSG or route table**

![Subnets: only agent-subnet is delegated; no NSG or route table](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/02-subnets.png)


### Foundry account networking

Public access is limited to one IP. The agent leaves through the delegated subnet.

**Figure: Foundry firewall: selected networks and private endpoints**

![Foundry firewall: selected networks and private endpoints](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/03-foundry-firewall.png)


**Figure: Network injection with the delegated subnet**

![Network injection with the delegated subnet](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/04-foundry-network-injection.png)


### Private endpoints

**Figure: Private endpoint of the Foundry account (sub-resource account)**

![Private endpoint of the Foundry account (sub-resource account)](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/05-foundry-private-endpoint.png)


**Figure: Private endpoint of the storage account (sub-resource blob)**

![Private endpoint of the storage account (sub-resource blob)](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/06-storage-private-endpoint.png)


### Exposure as deployed

| Endpoint | Public access |
|---|---|
| Foundry account | Enabled, default `Deny`, one allowed IP. Key authentication disabled |
| Storage account | Enabled, default `Deny`, one allowed IP (see note below) |
| Container registry | Public endpoint (Basic SKU), Entra ID authentication |
| AKS API server | Public (not a private cluster) |
| AKS sample app | Internal only |

> **Note: the storage network setting differs from the template.** `storage.bicep` sets public network access to `Disabled`. The deployed account is set to `Enabled` with default action `Deny` and one allowed workstation IP, so files can be browsed from that machine. Shared keys and anonymous access are off, and a blob role is required.
>
> Verified on 2026-12-28 after this setting: the allowed workstation listed the blobs, and the agent wrote and read a file through the private endpoint (`172.16.1.7`). Access from a non-allowed network was not tested.
>
> To allow no public access at all (as in the template):
>
> ```bash
> az storage account update -g rg-agent-aks-lab -n stagentaksaj3so --public-network-access Disabled
> ```

## 8. DNS configuration

No custom DNS server is used. The VNet uses Azure-provided DNS with private DNS zones linked to it. Auto-registration is off on every link.

### Private DNS zones (all linked to the VNet)

| Zone | Record | IP |
|---|---|---|
| `privatelink.blob.core.windows.net` | `stagentaksaj3so` | `172.16.1.7` |
| `privatelink.cognitiveservices.azure.com` | `foundryaksaj3so` | `172.16.1.4` |
| `privatelink.openai.azure.com` | `foundryaksaj3so` | `172.16.1.5` |
| `privatelink.services.ai.azure.com` | `foundryaksaj3so` | `172.16.1.6` |
| `lab.internal` (custom) | `hello` | `172.16.7.200` |

**Figure: Blob zone record**

![Blob zone record](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/07-dns-blob-records.png)


**Figure: Blob zone overview: 2 record sets, 1 VNet link**

![Blob zone overview: 2 record sets, 1 VNet link](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/08-dns-blob-zone.png)


**Figure: privatelink.cognitiveservices.azure.com**

![privatelink.cognitiveservices.azure.com](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/09-dns-cognitiveservices.png)


**Figure: privatelink.openai.azure.com**

![privatelink.openai.azure.com](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/10-dns-openai.png)


**Figure: privatelink.services.ai.azure.com**

![privatelink.services.ai.azure.com](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/11-dns-services-ai.png)


**Figure: lab.internal record for the AKS load balancer**

![lab.internal record for the AKS load balancer](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/12-dns-lab-internal.png)


**Figure: VNet link of lab.internal**

![VNet link of lab.internal](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/13-dns-vnet-link.png)


Records in the `privatelink` zones are created by the private endpoint DNS zone group. The `lab.internal` record is created by `main.bicep` and points to the fixed load balancer IP.

## 9. NSG, routing and firewall

| Where | NSG | Route table | Firewall |
|---|---|---|---|
| `agent-subnet` | none | none | none |
| `pe-subnet` | none | none | none |
| `aks-subnet` | none | none | none |
| AKS node network interface | `aks-agentpool-27898768-nsg`, created by AKS | n/a | n/a |

**No NSG was written for this lab.** The only NSG is the one AKS creates in its node resource group. It has no custom rules, only the Azure defaults:

| Direction | Priority | Rule | Source | Destination | Action |
|---|---|---|---|---|---|
| Inbound | 65000 | AllowVnetInBound | VirtualNetwork | VirtualNetwork | Allow |
| Inbound | 65001 | AllowAzureLoadBalancerInBound | AzureLoadBalancer | Any | Allow |
| Inbound | 65500 | DenyAllInBound | Any | Any | Deny |
| Outbound | 65000 | AllowVnetOutBound | VirtualNetwork | VirtualNetwork | Allow |
| Outbound | 65001 | AllowInternetOutBound | Any | Internet | Allow |
| Outbound | 65500 | DenyAllOutBound | Any | Any | Deny |

The agent reaches AKS because of `AllowVnetInBound`.

**Figure: AKS node NSG**

![AKS node NSG](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/14-nsg-aks-nodes.png)


### If you add an NSG or firewall later (not tested here)

Microsoft's networking guidance says to allow the `AzureActiveDirectory` service tag and the identity endpoints, and not to use TLS inspection. From the agent subnet you also need TCP 443 to the private endpoint subnet and the application port (here TCP 80) to the AKS load balancer.

## 10. AKS configuration

| Setting | Value |
|---|---|
| Kubernetes version | 1.36.6 |
| Node pool | `sys`, System mode, 1 x `Standard_B2s_v2`, Ubuntu 24.04 |
| Network plugin | Azure CNI Overlay |
| Pod CIDR / service CIDR / DNS IP | `10.244.0.0/16` / `10.0.0.0/16` / `10.0.0.10` |
| Network policy | none |
| Outbound type | Load balancer (AKS creates a public load balancer `kubernetes` for outbound traffic) |
| API server | Public, no authorized IP ranges |
| Identity | System-assigned, `Network Contributor` on the VNet |
| Application load balancer | `kubernetes-internal`, frontend `172.16.7.200`, port 80 |

**Figure: AKS overview and properties**

![AKS overview and properties](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/15-aks-overview.png)


**Figure: AKS network profile**

![AKS network profile](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/16-aks-networking.png)


**Figure: Node pool**

![Node pool](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/17-aks-node-pool.png)


**Figure: Kubernetes services: hello-internal has a private external IP**

![Kubernetes services: hello-internal has a private external IP](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/18-aks-services.png)


**Figure: Internal load balancer frontend IP**

![Internal load balancer frontend IP](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/19-aks-internal-lb.png)


Manifest: [`k8s/app.yaml`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/k8s/app.yaml)

## 11. Storage configuration

| Setting | Value |
|---|---|
| Kind / SKU | StorageV2 / Standard_LRS |
| Public network access | Enabled from selected networks (one IP), default `Deny` |
| Shared key access | Disabled |
| Blob anonymous access | Disabled |
| Secure transfer / minimum TLS | Required / 1.2 |
| Container | `agent-files` |

**Figure: Storage networking**

![Storage networking](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/20-storage-networking.png)


**Figure: Storage configuration**

![Storage configuration](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/21-storage-configuration.png)


**Figure: Files written by the agent**

![Files written by the agent](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/23-container-files.png)


## 12. Identities and role assignments

| Identity | Role | Scope | Why | Created by |
|---|---|---|---|---|
| Project managed identity | `AcrPull` | Registry | Pull the agent image | `main.bicep` |
| `files-agent` identity | `Storage Blob Data Contributor` | Container `agent-files` | Read and write files | `storage.sh` |
| `files-agent` identity | `AcrPull` | Registry | Pull the image | `storage.sh` |
| `net-probe` identity | `AcrPull` | Registry | Pull the image | `run.sh` |
| AKS cluster identity | `Network Contributor` | VNet | Create the internal load balancer | `main.bicep` |
| AKS identity | `Contributor` | AKS node resource group | Manage nodes | AKS (automatic) |
| Deploying user | `Foundry User` | Foundry account | Create and call agents | `main.bicep` |
| Deploying user | `Storage Blob Data Contributor` | Storage account | Browse files | Added by hand in the portal |

The deploying user also needs `Owner` (or equivalent) on the subscription, to create resources and role assignments.

The agent identity exists only after the agent is created. That is why the scripts assign its roles after the create call.

The deploying user also has `Owner`, `Foundry Owner` and `Foundry User` inherited from the subscription.

**Figure: Role assignments on the storage account (user names hidden)**

![Role assignments on the storage account (user names hidden)](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/22-storage-role-assignments.png)


### Commands used for the agent roles (from `storage.sh`)

```bash
az role assignment create --assignee-object-id "$AGENT_PID" --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" --scope "<container resource id>"
az role assignment create --assignee-object-id "$AGENT_PID" --assignee-principal-type ServicePrincipal \
  --role AcrPull --scope "<registry resource id>"
```

`AGENT_PID` is `instance_identity.principal_id` from the response of the create-agent call. A new agent identity starts with no permissions, and hosted agent code cannot use the project identity.

### Role assignments in the portal

**Figure: Container agent-files: the files-agent identity has Storage Blob Data Contributor**

![Container agent-files: the files-agent identity has Storage Blob Data Contributor](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/33-roles-container.png)

**Figure: Registry: AcrPull for the project identity and both agent identities**

![Registry: AcrPull for the project identity and both agent identities](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/34-roles-registry.png)

**Figure: VNet: Network Contributor for the AKS identity (to create its load balancer, not for Foundry)**

![VNet: Network Contributor for the AKS identity (to create its load balancer, not for Foundry)](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/35-roles-vnet.png)


## 13. Foundry, registry and agents configuration

| Item | Value |
|---|---|
| Account capability host | `foundryaksaj3so@aml_aiagentservice`, created automatically |
| Project capability host | `caphostproj`, kind `Agents`, no Cosmos DB, AI Search or Storage connections |
| Project connection | `acr-connection`, ContainerRegistry, managed identity |
| Model | `gpt-6-luna` 2026-09-22, GlobalStandard, capacity 30 |
| Agents | `files-agent` v1 and `net-probe` v1, 0.5 CPU, 1 GiB, protocol `responses` 2.0.0 |

The exact REST calls are in the `run.sh` and `storage.sh` listings in the source code section.

**Figure: Registry repositories**

![Registry repositories](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/24-registry-repositories.png)


**Figure: Both hosted agents running in the Foundry portal**

![Both hosted agents running in the Foundry portal](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/25-foundry-agents.png)


## 14. The files agent

Folder `agent-storage/`. Agent name `files-agent`, version 1, 0.5 CPU, 1 GiB memory, protocol `responses` 2.0.0.

### Tools

| Tool | Parameters | Behaviour |
|---|---|---|
| `write_file` | `name`, `content` | Creates the blob, or **overwrites** it |
| `read_file` | `name` | Returns the first 20,000 characters as UTF-8 text |
| `list_files` | none | Returns blob names and the storage IP (to check the private path) |

The tool loop stops after 6 rounds. Tool errors are returned as text, so permission or network problems appear in the answer. The raw tool results are appended to every answer (useful for testing).

### Settings

| Environment variable | Set by | Value |
|---|---|---|
| `CONTAINER_URL` | `storage.sh` | URL of the `agent-files` container |
| `AZURE_AI_MODEL_DEPLOYMENT_NAME` | `storage.sh` | `gpt-6-luna` |
| `PYTHONNOUSERSITE` | `storage.sh` | `1` |
| `FOUNDRY_PROJECT_ENDPOINT` | Foundry (automatic) | Project endpoint |

### Container image

| Item | Value |
|---|---|
| Base image | `python:3.12-slim`, `uv` 0.11.7 |
| Libraries from `uv.lock` | `azure-ai-agentserver-responses` 2.1.0, `azure-ai-projects` 2.0.1, `azure-identity` 1.25.3, `openai` < 3, `httpx` < 1, `debugpy` |
| Added in the Dockerfile | `azure-storage-blob` >= 12.19, < 13 (not locked) |
| Port | 8088 |
| Build | In the registry with `az acr build`, platform `linux/amd64`. No local Docker needed |
| Secrets in the image | None |

Full source and Dockerfile are in the source code section.

## 15. The network probe agent and the AKS app

`agent/main.py` (agent `net-probe`) has no model. For each URL in `TARGETS` it reports DNS resolution, TCP connection, HTTP status and the first 200 characters of the body. `TARGETS` is `http://172.16.7.200,http://hello.lab.internal`.

`k8s/app.yaml` deploys the Microsoft sample page (`mcr.microsoft.com/azuredocs/aks-helloworld:v1`) and an internal load balancer with the fixed IP `172.16.7.200`. `externalTrafficPolicy: Local` keeps the caller's source IP in the log.

> **Do not rely on "TCP ok" alone.** Inside the sandbox the TCP connection succeeded (local address `169.254.0.2`) even when no backend was running. Only an HTTP response proves the target is reachable.

## 16. Deployment from scratch

### 9.1 Prerequisites

- Azure CLI with Bicep (tested with 2.74.0), `bash`, `curl`, `python3`
- `az login` on the target subscription
- `Owner` on the subscription
- vCPU quota for one `Standard_B2s_v2` node and model quota for `gpt-6-luna` in the region
- `kubectl` and Docker are **not** needed

### 9.2 Files

| File | Content |
|---|---|
| `main.bicep` | VNet, Foundry account with injection, project, private endpoint, DNS, registry, AKS, roles |
| `run.sh` | Capability host, registry connection, probe image, AKS app, probe agent, test |
| `storage.bicep` | Storage account, container, private endpoint, DNS zone, model deployment |
| `storage.sh` | Deploys `storage.bicep`, builds the image, creates `files-agent`, assigns roles, tests |
| `agent/`, `agent-storage/` | Agent code and Dockerfiles |
| `k8s/app.yaml` | AKS sample app |

### 9.3 Step 1: providers and resource group

```bash
for p in Microsoft.App Microsoft.ContainerService Microsoft.CognitiveServices \
         Microsoft.ContainerRegistry Microsoft.Network; do
  az provider register -n $p --wait
done
# Microsoft.Storage must also be registered
az group create -n rg-agent-aks-lab -l swedencentral
```

The scripts use the resource group name `rg-agent-aks-lab`. Resource name suffixes are derived from the resource group ID, so **names differ in another subscription or resource group**. Replace `aj3so` in the commands below with your suffix.

### 9.4 Step 2: infrastructure

```bash
cd agent-aks-lab
az deployment group create -g rg-agent-aks-lab -n lab -f main.bicep \
  -p myIp=<your-public-ip> \
     myObjectId=$(az ad signed-in-user show --query id -o tsv)
```

The deployment name must be `lab`: the scripts read its outputs.

Durations seen in this run (they can vary a lot):

| Step | Duration |
|---|---|
| Injected Foundry account | Up to about 15 minutes |
| Project | About 15 minutes |
| Capability host, private endpoint, roles | A few minutes |

### 9.5 Step 3: capability host and AKS test

```bash
./run.sh
```

It does, in order:

1. Creates the project capability host (`capabilityHostKind: Agents`, no Cosmos DB, AI Search or Storage connections).
2. Creates the registry connection (`ContainerRegistry`, managed identity).
3. Builds `netprobe:v1`.
4. Applies `k8s/app.yaml` through `az aks command invoke`.
5. Creates the agent `net-probe`, grants `AcrPull` to its identity, waits for `active`.
6. Calls the agent and prints the AKS log.

### 9.6 Step 4: storage

```bash
./storage.sh
```

It deploys `storage.bicep`, builds `filesagent:v1`, creates `files-agent`, grants the two roles, waits for `active`, waits 90 seconds for role propagation and runs three test requests.

### 9.7 Re-running

`run.sh` and `storage.sh` are written for a **first run**. They create the agent and watch version 1, so they fail if the agent already exists. To ship a code change, build a new tag and create a new version:

```bash
az acr build -r acragentaksaj3so -t filesagent:v2 --platform linux/amd64 ./agent-storage
# then POST {BASE}/agents/files-agent/versions?api-version=v1
# with {"definition": { ...same as version 1, image tag v2... }}
```

Running `storage.sh` or `storage.bicep` again resets storage public network access to `Disabled`, which also blocks browsing from the workstation.

### Step 5: tracing

```bash
az deployment group create -g rg-agent-aks-lab -n tracing -f tracing.bicep -p accountName=foundryaksaj3so
```

## 17. How to test

```bash
BASE=https://foundryaksaj3so.services.ai.azure.com/api/projects/proj-aks
TOKEN=$(az account get-access-token --resource https://ai.azure.com --query accessToken -o tsv)

curl -sS -X POST "$BASE/agents/files-agent/endpoint/protocols/openai/responses?api-version=v1" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"input":"Write a file hello.txt containing: written by the hosted agent"}'
```

Other requests: `Read hello.txt and quote it`, `List the files and tell me the storage IP`.

Your public IP must be the one allowed on the Foundry account.

### Results recorded on 2026-12-28

```text
write_file -> {"written": "hello.txt", "bytes": 27}
read_file  -> {"name": "hello.txt", "content": "written by the hosted agent"}
list_files -> {"files": ["hello.txt"], "storage_ip": "172.16.1.7"}
```

Network probe (body shortened):

```json
[
  {"url": "http://172.16.7.200", "dns": ["172.16.7.200"], "tcp": "ok", "http": 200},
  {"url": "http://hello.lab.internal", "dns": ["172.16.7.200"], "tcp": "ok", "http": 200}
]
```

AKS log:

```text
172.16.0.122 - - [28/Dec/2026:14:49:22 +0000] "GET / HTTP/1.1" 200 627 "-" "Python-urllib/3.12" "-"
```

## 18. Playground examples

In the Foundry portal open the project `proj-aks`, then **Build > Agents**, pick an agent and use **Playground**. The right panel streams the container logs.

| Agent | Prompt | Result |
|---|---|---|
| `files-agent` | Write a file playground.txt containing: tested from the Foundry playground. Then read it back. | 35 bytes written and read back |
| `files-agent` | List the files and tell me the storage IP | 5 files, `172.16.1.7` |
| `net-probe` | probe | HTTP 200 from both AKS addresses |

**Figure: Write and read from the playground**

![Write and read from the playground](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/26-playground-write-read.png)


**Figure: List files and private storage IP**

![List files and private storage IP](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/27-playground-list-files.png)


**Figure: net-probe reaching AKS**

![net-probe reaching AKS](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/30-playground-net-probe.png)


**Figure: Agent details and endpoint**

![Agent details and endpoint](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/28-agent-details.png)


**Figure: Agent identity**

![Agent identity](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/29-agent-identity.png)


## 19. Traces

Tracing needs an Application Insights resource connected to the project. `tracing.bicep` creates it. No code change or new agent version was needed.

```bash
az deployment group create -g rg-agent-aks-lab -n tracing -f tracing.bicep -p accountName=foundryaksaj3so
```

View them under **Build > Agents > (agent) > Traces**. Reading traces needs `Log Analytics Reader` on the Application Insights resource (an `Owner` already has it).

**Figure: Trace list with duration and tokens**

![Trace list with duration and tokens](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/31-traces-list.png)


**Figure: Spans of one invoke_agent trace**

![Spans of one invoke_agent trace](https://raw.githubusercontent.com/TM-Consulting/foundry-hosted-agent-private-network/main/images/32-trace-detail.png)


What to expect: the model calls (the rows with tokens) appear as separate traces from `invoke_agent`, and the storage and AKS calls are not inside that tree. The likely reason is that the code runs its work in a thread pool, which does not carry the trace context. All outbound calls are still recorded, and can be queried:

```text
$ az monitor log-analytics query -w <workspace-id> --analytics-query "AppDependencies | where TimeGenerated > ago(1h) | summarize calls=count() by AppRoleName, DependencyType, Target, ResultCode | order by AppRoleName asc, Target asc" -o table
AppRoleName    DependencyType    ResultCode    TableName      Target                                      Calls
-------------  ----------------  ------------  -------------  ------------------------------------------  -------
files-agent    HTTP              200           PrimaryResult  100.64.100.2                                1
files-agent    HTTP              200           PrimaryResult  100.64.100.2:None                           3
files-agent    HTTP              0             PrimaryResult  169.254.169.254                             1
files-agent    InProc            0             PrimaryResult  ContainerClient.download_blob               1
files-agent    InProc            0             PrimaryResult  ContainerClient.list_blobs                  1
files-agent    InProc            0             PrimaryResult  ContainerClient.upload_blob                 1
files-agent    InProc            0             PrimaryResult  ContainerOperations.list_blob_flat_segment  1
files-agent    HTTP              200           PrimaryResult  foundryaksaj3so.services.ai.azure.com       5
files-agent    HTTP              200           PrimaryResult  foundryaksaj3so.services.ai.azure.com:None  4
files-agent    HTTP              201           PrimaryResult  foundryaksaj3so.services.ai.azure.com:None  2
files-agent    HTTP              200           PrimaryResult  settings.sdk.monitor.azure.com              2
files-agent    Azure blob        201           PrimaryResult  stagentaksaj3so.blob.core.windows.net:None  1
files-agent    Azure blob        206           PrimaryResult  stagentaksaj3so.blob.core.windows.net:None  1
files-agent    Azure blob        200           PrimaryResult  stagentaksaj3so.blob.core.windows.net:None  1
net-probe      HTTP              200           PrimaryResult  100.64.100.2:None                           1
net-probe      HTTP              0             PrimaryResult  169.254.169.254                             1
net-probe      HTTP              200           PrimaryResult  172.16.7.200                                1
net-probe      HTTP              200           PrimaryResult  foundryaksaj3so.services.ai.azure.com:None  1
net-probe      HTTP              200           PrimaryResult  hello.lab.internal                          1
net-probe      HTTP              200           PrimaryResult  settings.sdk.monitor.azure.com              2
responsesapi   AI                0             PrimaryResult  unknown                                     10
```

`172.16.7.200` and `hello.lab.internal` are the calls to AKS; `stagentaksaj3so.blob.core.windows.net` is storage. `169.254.169.254` with result 0 is the managed identity probe. `100.64.100.2` is an internal platform address that was not identified.

## 20. Verification

Each block shows the command and its real output, captured on 2026-12-28. IDs, IP address and tokens are replaced by placeholders. Raw files: [`verification/`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/tree/main/verification).

### Resources

```text
$ az resource list -g rg-agent-aks-lab --query '[].{name:name,resourceType:type}' -o table
Name                                                         ResourceType
-----------------------------------------------------------  -----------------------------------------------------
privatelink.cognitiveservices.azure.com                      Microsoft.Network/privateDnsZones
acragentaksaj3so                                             Microsoft.ContainerRegistry/registries
privatelink.openai.azure.com                                 Microsoft.Network/privateDnsZones
privatelink.services.ai.azure.com                            Microsoft.Network/privateDnsZones
lab.internal                                                 Microsoft.Network/privateDnsZones
vnet-agent-aks                                               Microsoft.Network/virtualNetworks
foundryaksaj3so                                              Microsoft.CognitiveServices/accounts
aks-agent-lab                                                Microsoft.ContainerService/managedClusters
privatelink.cognitiveservices.azure.com/link                 Microsoft.Network/privateDnsZones/virtualNetworkLinks
privatelink.services.ai.azure.com/link                       Microsoft.Network/privateDnsZones/virtualNetworkLinks
lab.internal/link                                            Microsoft.Network/privateDnsZones/virtualNetworkLinks
privatelink.openai.azure.com/link                            Microsoft.Network/privateDnsZones/virtualNetworkLinks
foundryaksaj3so/proj-aks                                     Microsoft.CognitiveServices/accounts/projects
pe-foundryaksaj3so                                           Microsoft.Network/privateEndpoints
pe-foundryaksaj3so.nic.ba5694f1-9d2b-46a3-9513-63cf20471f0f  Microsoft.Network/networkInterfaces
stagentaksaj3so                                              Microsoft.Storage/storageAccounts
privatelink.blob.core.windows.net                            Microsoft.Network/privateDnsZones
pe-stagentaksaj3so                                           Microsoft.Network/privateEndpoints
privatelink.blob.core.windows.net/link                       Microsoft.Network/privateDnsZones/virtualNetworkLinks
pe-stagentaksaj3so.nic.697ac610-9244-4217-af78-362847f765da  Microsoft.Network/networkInterfaces
```

### Subnets and private endpoints

```text
$ az network vnet subnet list -g rg-agent-aks-lab --vnet-name vnet-agent-aks --query '[].{name:name,prefix:addressPrefix,delegation:delegations[0].serviceName,nsg:networkSecurityGroup.id,routeTable:routeTable.id}' -o table
Name          Prefix         Delegation
------------  -------------  --------------------------
agent-subnet  172.16.0.0/24  Microsoft.App/environments
pe-subnet     172.16.1.0/24
aks-subnet    172.16.4.0/22

$ az network private-endpoint list -g rg-agent-aks-lab --query '[].{name:name,group:privateLinkServiceConnections[0].groupIds[0],status:privateLinkServiceConnections[0].privateLinkServiceConnectionState.status}' -o table
Name                Group    Status
------------------  -------  --------
pe-foundryaksaj3so  account  Approved
pe-stagentaksaj3so  blob     Approved
```

### Private DNS records and links

```text
$ az network private-dns record-set a list -g rg-agent-aks-lab -z lab.internal --query '[].{record:name,ip:aRecords[0].ipv4Address,ttl:ttl}' -o table
Record    Ip            Ttl
--------  ------------  -----
hello     172.16.7.200  60

$ az network private-dns link vnet list -g rg-agent-aks-lab -z lab.internal --query '[].{link:name,state:virtualNetworkLinkState,autoRegistration:registrationEnabled}' -o table
Link    State      AutoRegistration
------  ---------  ------------------
link    Completed  False

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.blob.core.windows.net --query '[].{record:name,ip:aRecords[0].ipv4Address,ttl:ttl}' -o table
Record           Ip          Ttl
---------------  ----------  -----
stagentaksaj3so  172.16.1.7  10

$ az network private-dns link vnet list -g rg-agent-aks-lab -z privatelink.blob.core.windows.net --query '[].{link:name,state:virtualNetworkLinkState,autoRegistration:registrationEnabled}' -o table
Link    State      AutoRegistration
------  ---------  ------------------
link    Completed  False

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.cognitiveservices.azure.com --query '[].{record:name,ip:aRecords[0].ipv4Address,ttl:ttl}' -o table
Record           Ip          Ttl
---------------  ----------  -----
foundryaksaj3so  172.16.1.4  10

$ az network private-dns link vnet list -g rg-agent-aks-lab -z privatelink.cognitiveservices.azure.com --query '[].{link:name,state:virtualNetworkLinkState,autoRegistration:registrationEnabled}' -o table
Link    State      AutoRegistration
------  ---------  ------------------
link    Completed  False

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.openai.azure.com --query '[].{record:name,ip:aRecords[0].ipv4Address,ttl:ttl}' -o table
Record           Ip          Ttl
---------------  ----------  -----
foundryaksaj3so  172.16.1.5  10

$ az network private-dns link vnet list -g rg-agent-aks-lab -z privatelink.openai.azure.com --query '[].{link:name,state:virtualNetworkLinkState,autoRegistration:registrationEnabled}' -o table
Link    State      AutoRegistration
------  ---------  ------------------
link    Completed  False

$ az network private-dns record-set a list -g rg-agent-aks-lab -z privatelink.services.ai.azure.com --query '[].{record:name,ip:aRecords[0].ipv4Address,ttl:ttl}' -o table
Record           Ip          Ttl
---------------  ----------  -----
foundryaksaj3so  172.16.1.6  10

$ az network private-dns link vnet list -g rg-agent-aks-lab -z privatelink.services.ai.azure.com --query '[].{link:name,state:virtualNetworkLinkState,autoRegistration:registrationEnabled}' -o table
Link    State      AutoRegistration
------  ---------  ------------------
link    Completed  False
```

### NSG and rules

```text
$ az network nsg list -g MC_rg-agent-aks-lab_aks-agent-lab_swedencentral --query '[].{name:name,customRules:length(securityRules)}' -o table
Name                        CustomRules
--------------------------  -------------
aks-agentpool-27898768-nsg  0

$ az network nsg show -g MC_rg-agent-aks-lab_aks-agent-lab_swedencentral -n aks-agentpool-27898768-nsg --query 'defaultSecurityRules[].{priority:priority,direction:direction,name:name,access:access,source:sourceAddressPrefix,destination:destinationAddressPrefix}' -o table
Priority    Direction    Name                           Access    Source             Destination
----------  -----------  -----------------------------  --------  -----------------  --------------
65000       Inbound      AllowVnetInBound               Allow     VirtualNetwork     VirtualNetwork
65001       Inbound      AllowAzureLoadBalancerInBound  Allow     AzureLoadBalancer  *
65500       Inbound      DenyAllInBound                 Deny      *                  *
65000       Outbound     AllowVnetOutBound              Allow     VirtualNetwork     VirtualNetwork
65001       Outbound     AllowInternetOutBound          Allow     *                  Internet
65500       Outbound     DenyAllOutBound                Deny      *                  *
```

### AKS cluster, workloads and load balancer

```text
$ az aks show -g rg-agent-aks-lab -n aks-agent-lab --query '{version:currentKubernetesVersion,network:networkProfile.{plugin:networkPlugin,mode:networkPluginMode,podCidr:podCidr,serviceCidr:serviceCidr,dnsServiceIP:dnsServiceIp,outbound:outboundType,loadBalancer:loadBalancerSku},nodePool:agentPoolProfiles[0].{name:name,count:count,vmSize:vmSize,os:osSku,mode:mode},identity:identity.type}' -o json
{
  "identity": "SystemAssigned",
  "network": {
    "dnsServiceIP": "10.0.0.10",
    "loadBalancer": "standard",
    "mode": "overlay",
    "outbound": "loadBalancer",
    "plugin": "azure",
    "podCidr": "10.244.0.0/16",
    "serviceCidr": "10.0.0.0/16"
  },
  "nodePool": {
    "count": 1,
    "mode": "System",
    "name": "sys",
    "os": "Ubuntu",
    "vmSize": "Standard_B2s_v2"
  },
  "version": "1.36.6"
}

$ az aks command invoke -g rg-agent-aks-lab -n aks-agent-lab --command 'kubectl get nodes -o wide; kubectl get deploy,pods,svc -o wide; kubectl describe svc hello-internal' --query logs -o tsv
NAME                          STATUS   ROLES    AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION             CONTAINER-RUNTIME
aks-sys-29264956-vmss000000   Ready    <none>   64m   v1.36.6   172.16.4.4    <none>        Ubuntu 24.04.5 LTS   6.8.0-1077-azure (amd64)   containerd://2.3.7-6
NAME                    READY   UP-TO-DATE   AVAILABLE   AGE   CONTAINERS   IMAGES                                          SELECTOR
deployment.apps/hello   1/1     1            1           32m   nginx        mcr.microsoft.com/azuredocs/aks-helloworld:v1   app=hello

NAME                         READY   STATUS    RESTARTS   AGE   IP             NODE                          NOMINATED NODE   READINESS GATES
pod/hello-654ccf454f-5vqtd   1/1     Running   0          27m   10.244.0.177   aks-sys-29264956-vmss000000   <none>           <none>

NAME                     TYPE           CLUSTER-IP   EXTERNAL-IP    PORT(S)        AGE   SELECTOR
service/hello-internal   LoadBalancer   10.0.13.41   172.16.7.200   80:31746/TCP   32m   app=hello
service/kubernetes       ClusterIP      10.0.0.1     <none>         443/TCP        65m   <none>
Name:                     hello-internal
Namespace:                default
Labels:                   <none>
Annotations:              service.beta.kubernetes.io/azure-load-balancer-internal: true
                          service.beta.kubernetes.io/azure-load-balancer-ipv4: 172.16.7.200
Selector:                 app=hello
Type:                     LoadBalancer
IP Family Policy:         SingleStack
IP Families:              IPv4
IP:                       10.0.13.41
IPs:                      10.0.13.41
LoadBalancer Ingress:     172.16.7.200 (VIP)
Port:                     <unset>  80/TCP
TargetPort:               80/TCP
NodePort:                 <unset>  31746/TCP
Endpoints:                10.244.0.177:80
Session Affinity:         None
External Traffic Policy:  Local
Internal Traffic Policy:  Cluster
HealthCheck NodePort:     32614
Events:
  Type    Reason                Age   From                Message
  ----    ------                ----  ----                -------
  Normal  EnsuringLoadBalancer  32m   service-controller  Ensuring load balancer
  Normal  EnsuredLoadBalancer   32m   service-controller  Ensured load balancer


$ az network lb list -g MC_rg-agent-aks-lab_aks-agent-lab_swedencentral --query '[].{name:name,privateIP:frontendIPConfigurations[0].privateIPAddress}' -o table
Name                 PrivateIP
-------------------  ------------
kubernetes
kubernetes-internal  172.16.7.200
```

### Foundry account, capability hosts, connection, model and agents

```text
$ az rest -m get --url '/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryaksaj3so?api-version=2025-04-01-preview' --query 'properties.{publicNetworkAccess:publicNetworkAccess,localAuthDisabled:disableLocalAuth,networkAcls:networkAcls,networkInjections:networkInjections}' -o json
{
  "localAuthDisabled": true,
  "networkAcls": {
    "bypass": "AzureServices",
    "defaultAction": "Deny",
    "ipRules": [
      {
        "value": "<your-public-ip>"
      }
    ]
  },
  "networkInjections": [
    {
      "scenario": "agent",
      "subnetArmId": "/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.Network/virtualNetworks/vnet-agent-aks/subnets/agent-subnet",
      "useMicrosoftManagedNetwork": false
    }
  ],
  "publicNetworkAccess": "Enabled"
}

$ az rest -m get --url '/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryaksaj3so/capabilityHosts?api-version=2025-04-01-preview' --query 'value[].{name:name,state:properties.provisioningState}' -o table
Name                                State
----------------------------------  ---------
foundryaksaj3so@aml_aiagentservice  Succeeded

$ az rest -m get --url '/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryaksaj3so/projects/proj-aks/capabilityHosts?api-version=2025-04-01-preview' --query 'value[].{name:name,state:properties.provisioningState,kind:properties.capabilityHostKind}' -o table
Name         State      Kind
-----------  ---------  ------
caphostproj  Succeeded  Agents

$ az rest -m get --url '/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryaksaj3so/projects/proj-aks/connections?api-version=2025-04-01-preview' --query 'value[].{name:name,category:properties.category,auth:properties.authType,target:properties.target}' -o table
Name            Category           Auth             Target
--------------  -----------------  ---------------  ---------------------------
acr-connection  ContainerRegistry  ManagedIdentity  acragentaksaj3so.azurecr.io

$ az cognitiveservices account deployment list -g rg-agent-aks-lab -n foundryaksaj3so --query '[].{name:name,version:properties.model.version,sku:sku.name,capacity:sku.capacity}' -o table
Name        Version     Sku             Capacity
----------  ----------  --------------  ----------
gpt-6-luna  2026-09-22  GlobalStandard  30

$ curl -sS 'https://foundryaksaj3so.services.ai.azure.com/api/projects/proj-aks/agents/net-probe?api-version=v1' -H 'Authorization: Bearer <token>' | python3 -c 'import sys,json;v=json.load(sys.stdin)["versions"]["latest"];print(json.dumps({k:v[k] for k in ("name","version","status","definition")},indent=2))'
{
  "name": "net-probe",
  "version": "1",
  "status": "active",
  "definition": {
    "kind": "hosted",
    "container_protocol_versions": [],
    "cpu": "0.5",
    "memory": "1Gi",
    "environment_variables": {
      "PYTHONNOUSERSITE": "1",
      "TARGETS": "http://172.16.7.200,http://hello.lab.internal"
    },
    "container_configuration": {
      "image": "acragentaksaj3so.azurecr.io/netprobe:v1"
    },
    "protocol_versions": [
      {
        "protocol": "responses",
        "version": "2.0.0"
      }
    ]
  }
}

$ curl -sS 'https://foundryaksaj3so.services.ai.azure.com/api/projects/proj-aks/agents/files-agent?api-version=v1' -H 'Authorization: Bearer <token>' | python3 -c 'import sys,json;v=json.load(sys.stdin)["versions"]["latest"];print(json.dumps({k:v[k] for k in ("name","version","status","definition")},indent=2))'
{
  "name": "files-agent",
  "version": "1",
  "status": "active",
  "definition": {
    "kind": "hosted",
    "container_protocol_versions": [],
    "cpu": "0.5",
    "memory": "1Gi",
    "environment_variables": {
      "PYTHONNOUSERSITE": "1",
      "AZURE_AI_MODEL_DEPLOYMENT_NAME": "gpt-6-luna",
      "CONTAINER_URL": "https://stagentaksaj3so.blob.core.windows.net/agent-files"
    },
    "container_configuration": {
      "image": "acragentaksaj3so.azurecr.io/filesagent:v1"
    },
    "protocol_versions": [
      {
        "protocol": "responses",
        "version": "2.0.0"
      }
    ]
  }
}
```

### Storage settings and files

```text
$ az storage account show -g rg-agent-aks-lab -n stagentaksaj3so --query '{publicNetworkAccess:publicNetworkAccess,defaultAction:networkRuleSet.defaultAction,ipRules:networkRuleSet.ipRules[].ipAddressOrRange,sharedKey:allowSharedKeyAccess,anonymous:allowBlobPublicAccess,tls:minimumTlsVersion}' -o json
{
  "anonymous": false,
  "defaultAction": "Deny",
  "ipRules": [
    "<your-public-ip>"
  ],
  "publicNetworkAccess": "Enabled",
  "sharedKey": false,
  "tls": "TLS1_2"
}

$ az storage blob list --account-name stagentaksaj3so -c agent-files --auth-mode login --query '[].{name:name,bytes:properties.contentLength}' -o table
Name                Bytes
------------------  -------
after-lockdown.txt  34
hello.txt           27
notes.txt           11
```

### Role assignments

```text
$ az role assignment list --all --query "[?contains(scope,'rg-agent-aks-lab')].{role:roleDefinitionName,principalType:principalType,principalId:principalId,scope:scope}" -o table
Role                           PrincipalType     PrincipalId                           Scope
-----------------------------  ----------------  ------------------------------------  -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
Contributor                    ServicePrincipal  <aks-identity>  /subscriptions/<subscription-id>/resourceGroups/MC_rg-agent-aks-lab_aks-agent-lab_swedencentral
Network Contributor            ServicePrincipal  <aks-identity>  /subscriptions/<subscription-id>/resourcegroups/rg-agent-aks-lab/providers/Microsoft.Network/virtualNetworks/vnet-agent-aks
Foundry User                   User              <your-object-id>  /subscriptions/<subscription-id>/resourcegroups/rg-agent-aks-lab/providers/Microsoft.CognitiveServices/accounts/foundryaksaj3so
AcrPull                        ServicePrincipal  <project-identity>  /subscriptions/<subscription-id>/resourcegroups/rg-agent-aks-lab/providers/Microsoft.ContainerRegistry/registries/acragentaksaj3so
AcrPull                        ServicePrincipal  <net-probe-identity>  /subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.ContainerRegistry/registries/acragentaksaj3so
Storage Blob Data Contributor  ServicePrincipal  <files-agent-identity>  /subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.Storage/storageAccounts/stagentaksaj3so/blobServices/default/containers/agent-files
AcrPull                        ServicePrincipal  <files-agent-identity>  /subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.ContainerRegistry/registries/acragentaksaj3so
Storage Blob Data Contributor  User              <your-object-id>  /subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-lab/providers/Microsoft.Storage/storageAccounts/stagentaksaj3so
```

### End-to-end test through both agents

```text
> files-agent: Write a file verification.txt containing: verification run
Created `verification.txt` containing `verification run`.

tool results: [{"write_file": {"written": "verification.txt", "bytes": 16}}]

> files-agent: Read verification.txt and quote it
> verification run

tool results: [{"read_file": {"name": "verification.txt", "content": "verification run"}}]

> files-agent: List the files and tell me the storage IP
Files: `after-lockdown.txt`, `hello.txt`, `notes.txt`, `verification.txt`  
Storage IP: `172.16.1.7`

tool results: [{"list_files": {"files": ["after-lockdown.txt", "hello.txt", "notes.txt", "verification.txt"], "storage_ip": "172.16.1.7"}}]

> net-probe: probe
[
 {
  "url": "http://172.16.7.200",
  "dns": [
   "172.16.7.200"
  ],
  "tcp": "ok",
  "source_ip": "169.254.0.2",
  "http": 200,
  "body": "<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\">\n<head>\n    <link rel=\"stylesheet\" type=\"text/css\" href=\"/static/default.css\">\n    <title>Welcome to Azure Container Service (AKS)</title>\n\n "
 },
 {
  "url": "http://hello.lab.internal",
  "dns": [
   "172.16.7.200"
  ],
  "tcp": "ok",
  "source_ip": "169.254.0.2",
  "http": 200,
  "body": "<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\">\n<head>\n    <link rel=\"stylesheet\" type=\"text/css\" href=\"/static/default.css\">\n    <title>Welcome to Azure Container Service (AKS)</title>\n\n "
 }
]

$ az aks command invoke -g rg-agent-aks-lab -n aks-agent-lab --command 'kubectl logs deploy/hello --since=2m | grep GET' --query logs -o tsv
[pid: 15|app: 0|req: 5/5] 172.16.0.100 () {36 vars in 451 bytes} [Mon Dec 28 15:17:25 2026] GET / => generated 627 bytes in 0 msecs (HTTP/1.1 200) 2 headers in 80 bytes (1 switches on core 0)
172.16.0.100 - - [28/Dec/2026:15:17:25 +0000] "GET / HTTP/1.1" 200 627 "-" "Python-urllib/3.12" "-"
[pid: 15|app: 0|req: 6/6] 172.16.0.100 () {36 vars in 457 bytes} [Mon Dec 28 15:17:25 2026] GET / => generated 627 bytes in 0 msecs (HTTP/1.1 200) 2 headers in 80 bytes (1 switches on core 0)
172.16.0.100 - - [28/Dec/2026:15:17:25 +0000] "GET / HTTP/1.1" 200 627 "-" "Python-urllib/3.12" "-"
```

## 21. Troubleshooting

### Seen in this run

| Symptom | Cause | Fix |
|---|---|---|
| `ERROR: The content for this response was already consumed` | Azure CLI 2.74.0 hides the real deployment error | Call the deployment `validate` REST API with `az rest` |
| `Invalid/Bad format NetworkInjection.SubnetArmId` | Subnet ID given as a `reference()` expression | Use `resourceId(...)` for the subnet and `dependsOn` the VNet |
| Project stays `Creating` for many minutes | Slow provisioning; it succeeded after about 15 minutes | Wait before deleting anything |
| Probe shows `tcp: ok` but HTTP times out | AKS image could not be pulled, so no backend | Use an image that exists; check `kubectl get pods` |
| `run.sh` continues although the AKS rollout failed | `az aks command invoke` does not return the inner exit code to the script | Read the command output |

### Other things to check

| Symptom | Check |
|---|---|
| `403` from Storage | Role on the container for the **agent** identity; allow a few minutes for propagation |
| Storage resolves to a public IP | Private DNS zone linked to the VNet; private endpoint DNS zone group |
| Agent version `failed` or stuck in `creating` | Capability hosts `Succeeded`; `AcrPull` roles; subnet delegation |
| `429 subnet_exhausted` | Agent subnet is too small for the number of sessions |
| `403` when calling the agent | Your IP on the Foundry account; `Foundry User` role |

## 22. Cost and cleanup

Resources bill while they exist, mainly the AKS node and its disk, the load balancer, the two private endpoints and the registry. Storage and model usage are billed by consumption. Check current prices for the region.

To stop AKS compute only:

```bash
az aks stop -g rg-agent-aks-lab -n aks-agent-lab
```

To delete the whole lab (irreversible, includes the stored files):

```bash
az cognitiveservices account delete -g rg-agent-aks-lab -n foundryaksaj3so
az cognitiveservices account purge -g rg-agent-aks-lab -n foundryaksaj3so -l swedencentral
az group delete -n rg-agent-aks-lab
```

Deleting the account first helps release the delegated subnet. The service association link can take some time to disappear.

## 23. Limits and next steps

Not tested:

- NSG, route table or Azure Firewall on the agent subnet
- Private container registry, private AKS cluster, VNet peering, on-premises or custom DNS
- Whether model calls from the agent use the private endpoint (the DNS zones are in place, but traffic was not captured)
- Load, concurrency, several users

Before production:

- Disable public access on Storage, the registry (needs Premium) and the AKS API server
- Add an NSG and, if egress must be controlled, a firewall
- Pin `azure-storage-blob` in `uv.lock`; remove `debugpy`
- Restrict file names and sizes; the model can currently overwrite any file in the container
- Separate users' files; all callers share one container
- Remove the raw tool results from answers; group model and storage calls under one trace (use asyncio.to_thread)
- Add conversation history if needed (each request is independent)

## 24. Source code

Every file used. Lock files are not printed here: [`agent-storage/uv.lock`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent-storage/uv.lock), [`agent/uv.lock`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent/uv.lock).

### main.bicep

Source: [`main.bicep`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/main.bicep)

````bicep
param location string = resourceGroup().location
param suffix string = substring(uniqueString(resourceGroup().id), 0, 5)
param myIp string
param myObjectId string

var accountName = 'foundryaks${suffix}'
var acrName = 'acragentaks${suffix}'

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-agent-aks'
  location: location
  properties: {
    addressSpace: { addressPrefixes: [ '172.16.0.0/16' ] }
    subnets: [
      { name: 'agent-subnet', properties: { addressPrefix: '172.16.0.0/24', delegations: [ { name: 'apps', properties: { serviceName: 'Microsoft.App/environments' } } ] } }
      { name: 'pe-subnet', properties: { addressPrefix: '172.16.1.0/24' } }
      { name: 'aks-subnet', properties: { addressPrefix: '172.16.4.0/22' } }
    ]
  }
}

#disable-next-line BCP081
resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' = {
  name: accountName
  location: location
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned' }
  dependsOn: [ vnet ]
  properties: {
    allowProjectManagement: true
    customSubDomainName: accountName
    disableLocalAuth: true
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Deny', ipRules: [ { value: myIp } ], bypass: 'AzureServices' }
    networkInjections: [ { scenario: 'agent', subnetArmId: resourceId('Microsoft.Network/virtualNetworks/subnets', 'vnet-agent-aks', 'agent-subnet'), useMicrosoftManagedNetwork: false } ]
  }
}

#disable-next-line BCP081
resource project 'Microsoft.CognitiveServices/accounts/projects@2025-04-01-preview' = {
  parent: account
  name: 'proj-aks'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: { displayName: 'proj-aks' }
}

var zoneNames = [ 'privatelink.cognitiveservices.azure.com', 'privatelink.openai.azure.com', 'privatelink.services.ai.azure.com' ]
resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [for z in zoneNames: { name: z, location: 'global' }]
resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [for (z, i) in zoneNames: {
  parent: zones[i]
  name: 'link'
  location: 'global'
  properties: { virtualNetwork: { id: vnet.id }, registrationEnabled: false }
}]
resource pe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${accountName}'
  location: location
  properties: {
    subnet: { id: vnet.properties.subnets[1].id }
    privateLinkServiceConnections: [ { name: 'account', properties: { privateLinkServiceId: account.id, groupIds: [ 'account' ] } } ]
  }
  dependsOn: [ project ]
}
resource peDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: pe
  name: 'default'
  properties: { privateDnsZoneConfigs: [for (z, i) in zoneNames: { name: replace(z, '.', '-'), properties: { privateDnsZoneId: zones[i].id } }] }
  dependsOn: [ links ]
}

// private name for the AKS internal load balancer
resource labZone 'Microsoft.Network/privateDnsZones@2020-06-01' = { name: 'lab.internal', location: 'global' }
resource labLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: labZone
  name: 'link'
  location: 'global'
  properties: { virtualNetwork: { id: vnet.id }, registrationEnabled: false }
}
resource helloA 'Microsoft.Network/privateDnsZones/A@2020-06-01' = {
  parent: labZone
  name: 'hello'
  properties: { ttl: 60, aRecords: [ { ipv4Address: '172.16.7.200' } ] }
}

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: acrName
  location: location
  sku: { name: 'Basic' }
}

resource aks 'Microsoft.ContainerService/managedClusters@2024-09-01' = {
  name: 'aks-agent-lab'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    dnsPrefix: 'aks-agent-${suffix}'
    agentPoolProfiles: [ { name: 'sys', mode: 'System', count: 1, vmSize: 'Standard_B2s_v2', osType: 'Linux', vnetSubnetID: vnet.properties.subnets[2].id } ]
    networkProfile: { networkPlugin: 'azure', networkPluginMode: 'overlay', podCidr: '10.244.0.0/16', serviceCidr: '10.0.0.0/16', dnsServiceIP: '10.0.0.10' }
  }
}

var roles = {
  netContributor: '4d97b98b-1d4f-4787-a291-c67834d212e7'
  acrPull: '7f951dda-4ed3-4680-a7ca-43fe172d538d'
  foundryUser: '53ca6127-db72-4b80-b1b0-d745d6d5456d'
}
resource aksNet 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vnet
  name: guid(vnet.id, aks.id, roles.netContributor)
  properties: { principalId: aks.identity.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.netContributor) }
}
resource projPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, project.id, roles.acrPull)
  properties: { principalId: project.identity.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPull) }
}
resource me 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: account
  name: guid(account.id, myObjectId, roles.foundryUser)
  properties: { principalId: myObjectId, principalType: 'User', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.foundryUser) }
}

output accountName string = accountName
output acrName string = acrName
output projectPrincipalId string = project.identity.principalId
````


### storage.bicep

Source: [`storage.bicep`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/storage.bicep)

````bicep
param location string = resourceGroup().location
param accountName string
param suffix string = substring(uniqueString(resourceGroup().id), 0, 5)
param modelName string = 'gpt-6-luna'
param modelVersion string = '2026-09-22'

var stName = 'stagentaks${suffix}'

resource st 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: stName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: { publicNetworkAccess: 'Disabled', allowSharedKeyAccess: false, allowBlobPublicAccess: false, minimumTlsVersion: 'TLS1_2' }
}
resource blob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = { parent: st, name: 'default' }
resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = { parent: blob, name: 'agent-files' }

resource zone 'Microsoft.Network/privateDnsZones@2020-06-01' = { name: 'privatelink.blob.${environment().suffixes.storage}', location: 'global' }
resource link 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: zone
  name: 'link'
  location: 'global'
  properties: { virtualNetwork: { id: resourceId('Microsoft.Network/virtualNetworks', 'vnet-agent-aks') }, registrationEnabled: false }
}
resource pe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${stName}'
  location: location
  properties: {
    subnet: { id: resourceId('Microsoft.Network/virtualNetworks/subnets', 'vnet-agent-aks', 'pe-subnet') }
    privateLinkServiceConnections: [ { name: 'blob', properties: { privateLinkServiceId: st.id, groupIds: [ 'blob' ] } } ]
  }
}
resource dns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: pe
  name: 'default'
  properties: { privateDnsZoneConfigs: [ { name: 'blob', properties: { privateDnsZoneId: zone.id } } ] }
  dependsOn: [ link ]
}

#disable-next-line BCP081
resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = { name: accountName }
#disable-next-line BCP081
resource model 'Microsoft.CognitiveServices/accounts/deployments@2025-04-01-preview' = {
  parent: account
  name: modelName
  sku: { name: 'GlobalStandard', capacity: 30 }
  properties: { model: { name: modelName, format: 'OpenAI', version: modelVersion } }
}

output containerUrl string = '${st.properties.primaryEndpoints.blob}agent-files'
output containerId string = container.id
output modelName string = model.name
````


### run.sh

Source: [`run.sh`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/run.sh)

````bash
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
````


### storage.sh

Source: [`storage.sh`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/storage.sh)

````bash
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
````


### agent-storage/main.py

Source: [`agent-storage/main.py`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent-storage/main.py)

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


### agent-storage/Dockerfile

Source: [`agent-storage/Dockerfile`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent-storage/Dockerfile)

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


### agent-storage/pyproject.toml

Source: [`agent-storage/pyproject.toml`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent-storage/pyproject.toml)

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


### agent-storage/uv.toml

Source: [`agent-storage/uv.toml`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent-storage/uv.toml)

````toml
system-certs = true
````


### agent/main.py

Source: [`agent/main.py`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent/main.py)

````python
"""Network probe hosted agent: DNS, TCP and HTTP from inside the injected subnet. No model involved."""
import asyncio
import json
import os
import socket
import urllib.request
from urllib.parse import urlparse

from azure.ai.agentserver.responses import (
    CreateResponse, ResponseContext, ResponsesAgentServerHost, ResponsesServerOptions, TextResponse,
)

TARGETS = [t for t in os.environ.get("TARGETS", "").split(",") if t]


def _probe(url: str) -> dict:
    u = urlparse(url)
    port = u.port or (443 if u.scheme == "https" else 80)
    out = {"url": url}
    try:
        out["dns"] = sorted({a[4][0] for a in socket.getaddrinfo(u.hostname, port, socket.AF_INET)})
        with socket.create_connection((u.hostname, port), timeout=5) as s:
            out["tcp"] = "ok"
            out["source_ip"] = s.getsockname()[0]
        with urllib.request.urlopen(url, timeout=10) as r:
            out["http"] = r.status
            out["body"] = r.read(200).decode("utf-8", "replace")
    except Exception as exc:  # reported to the caller: this is the test result
        out["error"] = f"{type(exc).__name__}: {exc}"
    return out


app = ResponsesAgentServerHost(options=ResponsesServerOptions())


@app.response_handler
async def handler(request: CreateResponse, context: ResponseContext, _cancel: asyncio.Event):
    loop = asyncio.get_running_loop()
    results = [await loop.run_in_executor(None, _probe, t) for t in TARGETS]
    return TextResponse(context, request, text=json.dumps(results, indent=1))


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


### agent/uv.toml

Source: [`agent/uv.toml`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/agent/uv.toml)

````toml
system-certs = true
````


### k8s/app.yaml

Source: [`k8s/app.yaml`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/k8s/app.yaml)

````yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: hello}
spec:
  replicas: 1
  selector: {matchLabels: {app: hello}}
  template:
    metadata: {labels: {app: hello}}
    spec:
      containers:
        - name: nginx
          image: mcr.microsoft.com/azuredocs/aks-helloworld:v1
          ports: [{containerPort: 80}]
---
apiVersion: v1
kind: Service
metadata:
  name: hello-internal
  annotations:
    service.beta.kubernetes.io/azure-load-balancer-internal: "true"
    service.beta.kubernetes.io/azure-load-balancer-ipv4: "172.16.7.200"
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local   # keeps the caller's source IP in the nginx log
  selector: {app: hello}
  ports: [{port: 80, targetPort: 80}]
````


### tracing.bicep

Source: [`tracing.bicep`](https://github.com/TM-Consulting/foundry-hosted-agent-private-network/blob/main/tracing.bicep)

````bicep
// Application Insights connected to the project, so agent traces show in the Foundry portal.
param location string = resourceGroup().location
param accountName string
param projectName string = 'proj-aks'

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
#disable-next-line BCP081
resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = { name: accountName }
#disable-next-line BCP081
resource project 'Microsoft.CognitiveServices/accounts/projects@2025-04-01-preview' existing = { parent: account, name: projectName }
#disable-next-line BCP081
resource conn 'Microsoft.CognitiveServices/accounts/projects/connections@2025-04-01-preview' = {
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
````


## 25. References

| Microsoft Learn page | Last updated | Used for |
|---|---|---|
| [Set up private networking for Foundry Agent Service](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/virtual-networks) | 2026-12-16 | Injection at account creation, subnet delegation and size, regions, DNS zones |
| [Deep dive into Agent Service networking](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/agents-networking-deep-dive) | 2026-12-17 | Reserved ranges, sandbox egress through the subnet, firewall guidance |
| [Hosted agents](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agents) | 2026-12-21 | Hosted agent sandbox, image pull, identity |
| [Capability hosts](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/capability-hosts) | 2026-12-16 | Account and project capability hosts; updates are not supported |
| [Standard agent setup](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/standard-agent-setup) | 2026-07-09 | Bring-your-own resources in the full setup (not used here) |
| [Agent identity](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/agent-identity) | 2026-12-21 | Agent identity starts without permissions; used by hosted code |
| [Role-based access control for Foundry](https://learn.microsoft.com/en-us/azure/foundry/concepts/rbac-foundry) | 2026-12-16 | Foundry User role |
| [Use private endpoints for Azure Storage](https://learn.microsoft.com/en-us/azure/storage/common/storage-private-endpoints) | 2026-10-15 | Same URL over private endpoint; one endpoint per sub-resource |
| [Storage firewall rules](https://learn.microsoft.com/en-us/azure/storage/common/storage-network-security) | 2026-11-30 | Public endpoint network rules |
| [Assign an Azure role for blob data access](https://learn.microsoft.com/en-us/azure/storage/blobs/assign-azure-role-data-access) | 2026-11-24 | Container scope; role changes can take up to 10 minutes |
| [Internal load balancer in AKS](https://learn.microsoft.com/en-us/azure/aks/internal-lb) | 2026-07-31 | Annotations, VNet reachability, Network Contributor |
| [Private endpoint private DNS zone values](https://learn.microsoft.com/en-us/azure/private-link/private-endpoint-dns) | 2026-11-25 | Zone names |

Microsoft Learn does not describe this exact combination (hosted agent, Blob private endpoint and AKS internal load balancer) in one page; the AKS reachability result comes from the test in this document.
