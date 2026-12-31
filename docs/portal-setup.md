# Build the lab in the Azure portal, step by step

This guide builds a second, separate copy of the lab by clicking through the
[Azure portal](https://portal.azure.com): a hosted agent that runs on your own AKS
cluster, inside your own virtual network, and reads and writes files in a private
storage account. The Bicep and script version is in [infra/](../infra/README.md).

Almost everything is done by clicking. These parts are not possible that way:

| Step | Why | Where the command runs |
|---|---|---|
| 7. Kata node pool | No Kata option in the node pool form | Cloud Shell |
| 8. Blob container | The storage account has no public access | Cloud Shell |
| 14. Agent image | Built from the source in this repository | Cloud Shell |
| 15. Create the agent | The Foundry portal cannot create a hosted agent from an image | Your computer |
| 18. Logs of all namespaces, dashboard | A Kubernetes ConfigMap and a dashboard file | Cloud Shell |

## What you create

| Resource | Name | Purpose |
|---|---|---|
| Resource group | `rg-agent-aks-portal` | Holds everything (West US 3) |
| Virtual network | `vnet-agent-portal` `172.20.0.0/16` | Private network |
| Subnets | `pe-subnet` `/24`, `agent-subnet` `/24`, `aks-subnet` `/22` | Private endpoints, Foundry injection, cluster nodes |
| Container registry | `acragentportalp7k2` | Agent image |
| Storage account | `stagentportalp7k2` | Files the agent writes and reads |
| Storage account | `stsnapportalp7k2` | Session snapshots of the cluster |
| Managed identity | `id-portal-hosting` | Lets Foundry manage the cluster |
| Managed identity | `id-portal-workload` | Lets cluster components use snapshot storage |
| Log Analytics | `law-agent-portal` | Cluster logs |
| AKS cluster | `aks-agent-portal` | Runs the agent sandboxes |
| Foundry resource | `foundry-portal-p7k2`, project `proj-portal` | Agent service and model |

Storage and registry names are global: choose your own.
You need Owner on the subscription (or Contributor plus User Access Administrator),
and 12 free vCPUs for the two node sizes used below.

## How it fits together

```
you (browser or curl, allowed IP)
  -> foundry-portal-p7k2 (Foundry: agent definition, sessions, model)
       -> agent-subnet (injected network of the Foundry account)
            -> aks-agent-portal: foundry-router -> sandbox pod (Kata VM, your agent code)
                 -> model gpt-6-luna          through pe-foundry-portal  172.20.1.6-8
                 -> stagentportalp7k2 (files) through pe-stagent-blob    172.20.1.4
       session snapshots -> stsnapportalp7k2  through pe-stsnap-blob     172.20.1.5
```

Foundry keeps the agent's definition and its API. The agent's container runs on your cluster.

| Term | Meaning here |
|---|---|
| Hosted agent | Your own code in a container, started by Foundry for each session |
| Session | One conversation; on this cluster it gets its own sandbox pod |
| Subnet injection | Foundry is given a subnet of your network to reach private resources |
| Private endpoint | A private IP in your network for an Azure service |
| Private DNS zone | Makes the service's normal name resolve to that private IP |
| Managed identity | An Azure identity without a password; roles decide what it can do |
| Kata isolation | Each sandbox runs in its own small virtual machine |

**Order matters.** Network first, then storage, identities and cluster, then the roles, and only
then the Foundry resource: its AKS connection can only be set when it is created.

## 1. Resource group

One group for the whole lab, so that cost can be followed and everything removed together. All
resources are in **West US 3**: the Foundry resource, the network and the cluster must share a region.

| Field | Value |
|---|---|
| Subscription | yours |
| Resource group | `rg-agent-aks-portal` |
| Region | (US) West US 3 |

**Resource groups > Create.** Name `rg-agent-aks-portal`, region **West US 3**, then **Review + create > Create**.

**Figure 1.** Basics: name and region.

![rg basics](../images/portal/01-rg-basics.png)

**Figure 2.** Review page before Create.

![rg review](../images/portal/02-rg-review.png)

## 2. Virtual network and subnets

**Virtual networks > Create.** Name `vnet-agent-portal`, same resource group and region.

**Figure 3.** Virtual network basics.

![vnet basics](../images/portal/03-vnet-basics.png)

On **Address space**, set `172.20.0.0/16`, delete the default subnet and add three subnets.
Clear **Enable private subnet** on each one.

| Subnet | Range | Delegation |
|---|---|---|
| `pe-subnet` | `172.20.1.0/24` | none |
| `agent-subnet` | `172.20.2.0/24` | `Microsoft.App/environments` |
| `aks-subnet` | `172.20.4.0/22` | none |

**Figure 4.** `pe-subnet`, with Private subnet cleared.

![subnet pe](../images/portal/04-subnet-pe.png)

**Figure 5.** `agent-subnet`: delegation to `Microsoft.App/environments`.

![subnet agent delegation](../images/portal/05-subnet-agent-delegation.png)

**Figure 6.** `aks-subnet`, `/22`.

![subnet aks](../images/portal/06-subnet-aks.png)

**Figure 7.** The three subnets in the address space.

![vnet address space](../images/portal/07-vnet-address-space.png)

**Figure 8.** Review: validation passed.

![vnet review](../images/portal/08-vnet-review.png)

**Why three subnets**

| Subnet | Used by | Why this size and setting |
|---|---|---|
| `pe-subnet` | Private endpoints of Foundry and both storage accounts | One IP per endpoint name; `/24` is ample |
| `agent-subnet` | Foundry's injected network | Must be delegated to `Microsoft.App/environments` and used by nothing else |
| `aks-subnet` | Cluster nodes | `/22` leaves room for more nodes. Pods do not use it: with Overlay they get `10.244.0.0/16` |

`172.20.0.0/16` does not overlap the cluster's pod range `10.244.0.0/16` or service range `10.0.0.0/16`.
"Private subnet" is cleared so the nodes keep default outbound internet access to pull system images.

No network security group or route table is added. Inside the cluster, Foundry creates its own
Kubernetes network policies (deny by default for sandboxes, then named exceptions).

**Check** (Cloud Shell): `az network vnet subnet list -g rg-agent-aks-portal --vnet-name vnet-agent-portal -o table`.
`agent-subnet` shows the delegation. After step 11, `pe-subnet` also shows the
`Microsoft.CognitiveServices` service endpoint.

## 3. Container registry

The cluster and Foundry pull the agent image from here. Two identities get `AcrPull`: the cluster
nodes (step 6, automatically) and the project (step 14). The registry keeps public access in this
lab; only storage and Foundry are private.

| Field | Value |
|---|---|
| Name | `acragentportalp7k2` (global, lower case) |
| Pricing plan | Standard |
| Admin user | off (identities are used instead) |

**Container registries > Create.** Pricing plan **Standard**.

**Figure 9.** Registry name and pricing plan.

![acr basics](../images/portal/09-acr-basics.png)

**Figure 10.** Registry review.

![acr review](../images/portal/10-acr-review.png)

## 4. Storage account for the agent's files

**Storage accounts > Create.**

- Basics: primary service **Blob**, redundancy **LRS**
- Security: clear **Enable storage account key access**, check **Default to Microsoft Entra authorization**
- Networking: public network access **Disable**
- Networking > **Add private endpoint**: name `pe-stagent-blob`, sub-resource `blob`, `pe-subnet`,
  private DNS integration **Yes** (`privatelink.blob.core.windows.net`)

**Figure 11.** Storage basics: name, region, redundancy.

![storage basics](../images/portal/11-storage-basics.png)

**Figure 12.** Advanced tab, defaults kept.

![storage advanced](../images/portal/12-storage-advanced.png)

**Figure 13.** Security: key access cleared, Entra authorization as default.

![storage security](../images/portal/13-storage-security.png)

**Figure 14.** Public access disabled and the private endpoint form with its DNS zone.

![storage private endpoint](../images/portal/14-storage-private-endpoint.png)

**Figure 15.** Storage review.

![storage review](../images/portal/15-storage-review.png)

**What each setting does**

| Setting | Effect |
|---|---|
| Key access off | No account keys or key-based SAS: only Entra identities with a role |
| Public network access disabled | Refused from the internet, even with a valid sign-in |
| Private endpoint on `blob` | `stagentportalp7k2.blob.core.windows.net` gets an IP in `pe-subnet` |
| Private DNS zone, linked to the network | Code keeps the normal URL and resolves it to that private IP |

**Check:** the zone `privatelink.blob.core.windows.net` has an `A` record
`stagentportalp7k2 -> 172.20.1.4`.

## 5. Two managed identities

**Managed Identities > Create**, twice: `id-portal-hosting` and `id-portal-workload`.

**Figure 16.** Hosting identity.

![identity hosting](../images/portal/16-identity-hosting.png)

**Figure 17.** Workload identity.

![identity workload](../images/portal/17-identity-workload.png)

| Identity | Who uses it | Given to |
|---|---|---|
| `id-portal-hosting` | Foundry, to install and manage its components on your cluster | The Foundry resource (step 11) |
| `id-portal-workload` | Pods in `foundry-system`, to store session snapshots | The AKS connection (step 11) |

They are separate from the agent's own identity, which Foundry creates with the agent (step 16).
You do not create any federated credential: after step 11, Foundry adds three to
`id-portal-workload`, for `foundry-node-agent`, `foundry-controller` and `foundry-telemetry-controller`.

## 6. AKS cluster

Create the log workspace first (**Log Analytics workspaces > Create**, `law-agent-portal`),
otherwise the cluster wizard puts it in a default resource group.

**Figure 34.** Log Analytics workspace, created before the cluster uses it.

![law basics](../images/portal/34-law-basics.png)

**Kubernetes services > Create > Kubernetes cluster.**

**Basics:** preset **Dev/Test**, name `aks-agent-portal`, West US 3, availability zones **None**.

**Figure 19.** Cluster basics: resource group, preset, name, region.

![aks basics](../images/portal/19-aks-basics.png)

**Figure 18.** Cluster basics: Kubernetes version and upgrade settings.

![aks basics version](../images/portal/18-aks-basics-version.png)

**Node pools:** edit `agentpool` to size **D4ds_v5**, scale **Manual**, 1 node.

**Figure 20.** Node pools before editing.

![aks nodepools default](../images/portal/20-aks-nodepools-default.png)

**Figure 21.** System node size.

![aks system size](../images/portal/21-aks-system-size.png)

**Figure 22.** System pool: Ubuntu, no zones, manual scale.

![aks system pool](../images/portal/22-aks-system-pool.png)

The portal has **no Kata (pod sandboxing) option** when you add a node pool, so the
sandbox pool is added in step 7.

**Figure 23.** The Add node pool menu.

![aks add pool menu](../images/portal/23-aks-add-pool-menu.png)

**Figure 24.** D8as_v5 size, looked up for the sandbox pool.

![aks sandbox size](../images/portal/24-aks-sandbox-size.png)

**Figure 25.** Optional settings of a new pool: no Kata option.

![aks no kata option](../images/portal/25-aks-no-kata-option.png)

**Figure 26.** Only the system pool is created by the wizard.

![aks nodepools](../images/portal/26-aks-nodepools.png)

**Networking:** Azure CNI **Overlay**, **Bring your own virtual network** (`vnet-agent-portal`,
`aks-subnet`), network policy **Azure**, and a new user-assigned identity `aks-agent-portal-uami`.

**Figure 27.** New user-assigned identity for the cluster.

![aks cluster identity](../images/portal/27-aks-cluster-identity.png)

**Figure 28.** Overlay, own subnet and Azure network policy.

![aks networking](../images/portal/28-aks-networking.png)

**Integrations:** container registry `acragentportalp7k2`. This grants `AcrPull` to the nodes.

**Figure 29.** Registry integration.

![aks registry](../images/portal/29-aks-registry.png)

**Monitoring:** container logs, Prometheus and recommended alerts off (logs are enabled later).

**Figure 30.** Monitoring options turned off for now.

![aks monitoring](../images/portal/30-aks-monitoring.png)

**Security:** keep **OIDC** and **Workload Identity** on.

**Figure 31.** OIDC and Workload Identity on.

![aks security](../images/portal/31-aks-security.png)

**Review + create > Create.**

**Figure 32.** Review: basics and node pools.

![aks review](../images/portal/32-aks-review.png)

**Figure 33.** Review: networking and integrations.

![aks review network](../images/portal/33-aks-review-network.png)

**Settings and the reason for each**

| Setting | Value | Why |
|---|---|---|
| Preset | Dev/Test | Lowest cost starting point, then adjusted |
| Kubernetes version | 1.36.6 (default) | Foundry needs 1.31 or later |
| System node size | `Standard_D4ds_v5`, 1 node | Runs AKS system pods |
| Availability zones | none | Not needed for a lab |
| Node pool type | Virtual Machine Scale Sets | All nodes of a pool have the same size; the type used and tested here |
| Network | Azure CNI Overlay | Required; pods do not consume subnet addresses |
| Network policy | Azure | Required; Foundry's policies need an engine |
| Own virtual network | `aks-subnet` | Puts nodes in the same network as the private endpoints |
| OIDC and Workload Identity | on | Lets pods use `id-portal-workload` without secrets |
| Registry | `acragentportalp7k2` | Grants `AcrPull` to the nodes |

## 7. Kata node pool for the agent sandboxes

When the cluster is ready, open **Cloud Shell** (icon in the top bar) and run:

```bash
RG=rg-agent-aks-portal; AKS=aks-agent-portal
az aks nodepool add -g $RG --cluster-name $AKS -n sandbox --mode User --os-sku AzureLinux \
  --node-vm-size Standard_D8as_v5 --node-count 1 --workload-runtime KataVmIsolation \
  --labels agents.ai.azure.com/sandbox-node=true
```

The pool is placed in the cluster's subnet. The label is how Foundry finds sandbox nodes.

**Figure 38.** Node pools after creation: only the system pool.

![aks nodepools after create](../images/portal/38-aks-nodepools-after-create.png)

**Figure 44.** The command that adds the Kata pool, and its result.

![kata pool cloudshell](../images/portal/44-kata-pool-cloudshell.png)

**Figure 45.** Both node pools.

![aks nodepools final](../images/portal/45-aks-nodepools-final.png)

| Option | Meaning |
|---|---|
| `--os-sku AzureLinux` | Required for Kata on AKS |
| `--workload-runtime KataVmIsolation` | Adds the `kata-vm-isolation` runtime class |
| `--node-vm-size Standard_D8as_v5` | Supports nested virtualisation; 8 vCPU, 32 GiB |
| `--labels agents.ai.azure.com/sandbox-node=true` | Foundry schedules its pods on nodes with this label |

**What was created**

| Setting | `agentpool` | `sandbox` |
|---|---|---|
| Created with | AKS portal wizard (step 6) | Cloud Shell command (this step) |
| Pool type | Virtual Machine Scale Sets | Virtual Machine Scale Sets |
| Mode | System | User |
| VM size | `Standard_D4ds_v5` | `Standard_D8as_v5` |
| OS | Ubuntu | Azure Linux |
| Nodes | 1, manual | 1, manual |
| Kata isolation | no | yes |
| Runs | AKS system pods | Foundry components and agent sandboxes |

If a form asks for **Virtual Machine node pool** or **Virtual Machine Scale Set**, pick the scale set.

**Check:** the node pool list shows `agentpool` (System) and `sandbox` (User), both `Succeeded`.
`kubectl get nodes -L agents.ai.azure.com/sandbox-node` shows `true` on the sandbox node only.

## 8. Blob container

The storage account has no public access, so the portal's **Containers** page cannot list
or create them from your computer. Create the container through Azure Resource Manager:

```bash
az storage container-rm create -g $RG --storage-account stagentportalp7k2 -n agent-files
```

**Figure 46.** The blob container exists.

![container created](../images/portal/46-container-created.png)

The agent code does not create the container. Without it, `write_file` fails.

## 9. Snapshot storage account

Create `stsnapportalp7k2` with the same settings as step 4. Private endpoint `pe-stsnap-blob`,
in the same subnet and DNS zone.

**Figure 35.** Snapshot storage basics.

![snapshot storage basics](../images/portal/35-snapshot-storage-basics.png)

**Figure 36.** Its private endpoint.

![snapshot private endpoint](../images/portal/36-snapshot-private-endpoint.png)

**Figure 37.** Snapshot storage review.

![snapshot review](../images/portal/37-snapshot-review.png)

Foundry saves session state of the cluster's sandboxes here, separately from the agent's files.
You never write to it yourself. Its private endpoint gets `172.20.1.5`.

## 10. Role assignments

On each resource: **Access control (IAM) > Add role assignment**, pick the role,
**Members > Managed identity > Select members**, then **Review + assign**.

| Resource (scope) | Role | Assigned to |
|---|---|---|
| AKS cluster | `Reader` | `id-portal-hosting` |
| AKS cluster | `Kubernetes Extension Contributor` | `id-portal-hosting` |
| `id-portal-workload` | `Managed Identity Federated Identity Credential Contributor` | `id-portal-hosting` |
| `stsnapportalp7k2` | `Storage Blob Data Contributor` | `id-portal-workload` |

**Figure 39.** Access control (IAM) of the cluster: Add role assignment.

![aks iam](../images/portal/39-aks-iam.png)

**Figure 40.** Choosing Managed identity, then the identity.

![role select identity](../images/portal/40-role-select-identity.png)

**Figure 41.** Reader for the hosting identity.

![role reader review](../images/portal/41-role-reader-review.png)

**Figure 42.** Searching the extension role.

![role extension search](../images/portal/42-role-extension-search.png)

**Figure 43.** Kubernetes Extension Contributor for the hosting identity.

![role extension review](../images/portal/43-role-extension-review.png)

**Figure 47.** Searching the federated credential role.

![role fic search](../images/portal/47-role-fic-search.png)

**Figure 48.** The role on the workload identity.

![role fic review](../images/portal/48-role-fic-review.png)

**Figure 49.** Blob role on the snapshot storage.

![role storage review](../images/portal/49-role-storage-review.png)

| Role | Without it |
|---|---|
| Reader on the cluster | Foundry cannot read the cluster's configuration |
| Kubernetes Extension Contributor | Foundry cannot install its extension |
| Federated Identity Credential Contributor | Foundry cannot link pods to `id-portal-workload` |
| Storage Blob Data Contributor on snapshots | The pods cannot save session state |

The "Without it" column is the purpose of each role; the failures were not reproduced one by one.

## 11. Foundry resource

**Microsoft Foundry > Create.** These choices can only be made while creating the resource.

**Basics:** name `foundry-portal-p7k2`, West US 3, project `proj-portal`. Keep the new Application Insights.

**Figure 50.** Foundry basics: name, region, project, Application Insights.

![foundry basics](../images/portal/50-foundry-basics.png)

**Connections:** at the bottom, **Agent hosting (Preview) > Connected AKS cluster**. Select
`aks-agent-portal`, snapshot storage `stsnapportalp7k2` and storage identity `id-portal-workload`.

**Figure 55.** Agent hosting section at the bottom of Connections.

![foundry agent hosting](../images/portal/55-foundry-agent-hosting.png)

**Figure 52.** Connect AKS cluster panel.

![foundry aks panel](../images/portal/52-foundry-aks-panel.png)

**Figure 53.** The cluster passes the requirements check. The preselected storage and identity are new ones: change them.

![foundry aks meets requirements](../images/portal/53-foundry-aks-meets-requirements.png)

**Figure 54.** Snapshot storage and workload identity selected.

![foundry aks selected](../images/portal/54-foundry-aks-selected.png)

**Inbound networking:** **Selected networks**, `vnet-agent-portal` / `pe-subnet`, and your own
public IP in the firewall. The subnet needs the `Microsoft.CognitiveServices` service endpoint
first (**Virtual network > Subnets > pe-subnet > Service endpoints > Save**), then select the
network again so the form reloads.

**Figure 58.** Selected networks, with the network and subnet.

![foundry inbound](../images/portal/58-foundry-inbound.png)

**Figure 56.** Service endpoint added to `pe-subnet`.

![subnet service endpoint](../images/portal/56-subnet-service-endpoint.png)

**Figure 57.** Firewall: your own public IP (hidden here).

![foundry firewall](../images/portal/57-foundry-firewall.png)

**Outbound networking:** **Custom VNet**, `agent-subnet`. This is the subnet injection.

**Figure 51.** Outbound networking: Custom VNet, `agent-subnet`.

![foundry outbound](../images/portal/51-foundry-outbound.png)

**Identity + authentication:** clear **Allow API key authentication**. The identity type is
forced to **User assigned**: select `id-portal-hosting`.

**Figure 59.** The identity error before choosing one.

![foundry identity required](../images/portal/59-foundry-identity-required.png)

**Figure 60.** Hosting identity selected.

![foundry identity selected](../images/portal/60-foundry-identity-selected.png)

**Review + create > Create.** It takes about 10 to 20 minutes.

**Figure 61.** Review: basics, connections, inbound.

![foundry review](../images/portal/61-foundry-review.png)

**Figure 62.** Review: inbound, outbound and identity.

![foundry review network](../images/portal/62-foundry-review-network.png)

**Figure 63.** Deployment in progress.

![foundry deploying](../images/portal/63-foundry-deploying.png)

**Figure 64.** Deployment complete.

![foundry deployed](../images/portal/64-foundry-deployed.png)

**What happens during creation:** Azure creates the account and the project, then installs the
extension `Microsoft.Foundry.HostedAgents` on the cluster, which creates the `foundry-system`
namespace (controller, router, identity proxy, certificate manager, telemetry and others).

**Check** (Cloud Shell):

```bash
az k8s-extension list -g rg-agent-aks-portal -c aks-agent-portal --cluster-type managedClusters -o table
az aks command invoke -g rg-agent-aks-portal -n aks-agent-portal --command "kubectl get pods -n foundry-system"
```

The first lists `foundry-hosted-agents-...` as `Succeeded`; in the second every pod is `Running`.
The connection itself is the account property `agentHostingConfigurations`, and the injection is
`networkInjections` (scenario `agent`, subnet `agent-subnet`); both show in **JSON View** of the
resource with a recent API version.

## 12. Private endpoint for Foundry

**Private endpoints > Create.** Name `pe-foundry-portal`. Resource type
`Microsoft.CognitiveServices/accounts`, resource `foundry-portal-p7k2`, sub-resource `account`,
subnet `pe-subnet`, private DNS integration **Yes**. The wizard creates three DNS zones:
`privatelink.cognitiveservices.azure.com`, `privatelink.openai.azure.com` and
`privatelink.services.ai.azure.com`.

Check the **Subscription** on the Resource tab: it can default to another one.

**Figure 65.** Private endpoint name.

![foundry pe basics](../images/portal/65-foundry-pe-basics.png)

**Figure 66.** Target: the Foundry resource, sub-resource `account`.

![foundry pe resource](../images/portal/66-foundry-pe-resource.png)

**Figure 67.** Subnet `pe-subnet`.

![foundry pe subnet](../images/portal/67-foundry-pe-subnet.png)

**Figure 68.** The three DNS zones.

![foundry pe dns](../images/portal/68-foundry-pe-dns.png)

**Figure 69.** Private endpoint review.

![foundry pe review](../images/portal/69-foundry-pe-review.png)

The model and agent APIs now resolve to private IPs inside the network: `172.20.1.6`
(cognitiveservices), `.7` (openai), `.8` (services.ai). From your computer the same names resolve
publicly and are allowed by the IP rule.

## 13. Model

Open [ai.azure.com](https://ai.azure.com), then `proj-portal` > **Models > Deploy a base model >
gpt-6-luna > Custom deploy**. Name `gpt-6-luna`, **Global Standard**, version `2026-09-22`,
30000 tokens per minute.

**Figure 70.** The project home page with its endpoint.

![foundry project](../images/portal/70-foundry-project.png)

**Figure 71.** Model deployment settings.

![model deploy](../images/portal/71-model-deploy.png)

The agent reads the deployment name from `AZURE_AI_MODEL_DEPLOYMENT_NAME`, so keep it identical in step 15.

## 14. Image and pull permission

On the registry: **Access control (IAM)**, role `AcrPull`, **Managed identity > Foundry project >**
`foundry-portal-p7k2/proj-portal`.

**Figure 72.** AcrPull for the project identity.

![role acrpull review](../images/portal/72-role-acrpull-review.png)

Build the image in Cloud Shell:

```bash
git clone https://github.com/TM-Consulting/foundry-hosted-agent-private-network lab && cd lab
az acr build -r acragentportalp7k2 -t filesagent:v1 ./agent
```

**Figure 73.** Image build in Cloud Shell.

![image build cloudshell](../images/portal/73-image-build-cloudshell.png)

The Foundry portal has no container registry connection type. None was needed here.

The image is built from [agent/](../agent/): `main.py` defines three tools, `write_file`,
`read_file` and `list_files`. The model chooses a tool, the code runs it with the agent's identity,
and the answer ends with the raw tool results. `az acr build` builds in Azure, so no Docker is needed.

## 15. Create the agent

**New agent > Code an agent** only links to the SDK documentation, so create the agent with one
REST call. Run it on **your computer**, after `az login`: the Foundry firewall allows your IP,
not Cloud Shell's.

**Figure 74.** New agent menu: no option to start from an image.

![new agent menu](../images/portal/74-new-agent-menu.png)

```bash
BASE=https://foundry-portal-p7k2.services.ai.azure.com/api/projects/proj-portal
TOKEN=$(az account get-access-token --resource https://ai.azure.com --query accessToken -o tsv)

cat > agent.json <<'JSON'
{"name":"files-agent","definition":{"kind":"hosted",
 "container_configuration":{"image":"acragentportalp7k2.azurecr.io/filesagent:v1"},
 "cpu":"0.5","memory":"1Gi",
 "protocol_versions":[{"protocol":"responses","version":"2.0.0"}],
 "environment_variables":{"PYTHONNOUSERSITE":"1",
  "AZURE_AI_MODEL_DEPLOYMENT_NAME":"gpt-6-luna",
  "CONTAINER_URL":"https://stagentportalp7k2.blob.core.windows.net/agent-files"}}}
JSON

curl -s -X POST "$BASE/agents?api-version=v1" -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -d @agent.json
```

The version goes from `creating` to `active` in under a minute.

| Field | Meaning |
|---|---|
| `kind: hosted` | Your container, not a prompt agent |
| `image` | The image built in step 14 |
| `cpu`, `memory` | Size of each session's sandbox |
| `protocols: responses 2.0.0` | The API the container serves |
| `PYTHONNOUSERSITE` | Python ignores per-user package folders |
| `AZURE_AI_MODEL_DEPLOYMENT_NAME` | Deployment from step 13 |
| `CONTAINER_URL` | Container from step 8 |

`FOUNDRY_PROJECT_ENDPOINT` is not set here: the platform provides it to the container.

## 16. Let the agent use the storage

The agent has its own identity. Open the **container** (not the account), then **Access control
(IAM)**, role `Storage Blob Data Contributor`, **User, group, or service principal**, and search for
`foundry-portal-p7k2-proj-portal-files-agent-AgentIdentity` (the *ServiceIdentity* entry).

The portal's container list is blocked, so open the container's access page by URL:

```
https://portal.azure.com/#resource/subscriptions/<subscription-id>/resourceGroups/rg-agent-aks-portal/providers/Microsoft.Storage/storageAccounts/stagentportalp7k2/blobServices/default/containers/agent-files/users
```

**Figure 75.** Selecting the agent identity (ServiceIdentity).

![role select agent identity](../images/portal/75-role-select-agent-identity.png)

**Figure 76.** Blob role on the container only.

![role agent container review](../images/portal/76-role-agent-container-review.png)

Wait a few minutes before testing. A test run one minute after the assignment failed with
`AuthorizationPermissionMismatch`.

## 17. Test

In the Foundry portal: **Agents > files-agent > Playground**, and send:

> Write a file named from-portal.txt containing "hello from the portal build", then list the files and read it back.

The answer shows the three tool results. `storage_ip` is `172.20.1.4`, a private address of
`pe-subnet`.

**Figure 77.** Playground answer with tool results and log stream.

![playground test](../images/portal/77-playground-test.png)

On the cluster, **Kubernetes resources > Workloads** shows the sandbox (`sbx-...`) in the
`foundry-proj-portal-...` namespace, next to the `foundry-system` components. The sandbox pod uses
the `kata-vm-isolation` runtime class on the `sandbox` node.

**Figure 78.** Workloads: the sandbox and the Foundry components.

![aks workloads](../images/portal/78-aks-workloads.png)

**Results on this lab**

| Check | Result |
|---|---|
| A new session reads the file written earlier | Same content |
| Write then read back, three more sessions | 3 of 3 |
| List files | 4 files, `storage_ip` `172.20.1.4` |
| Read a file that does not exist | `BlobNotFound`, reported as is |
| Call without a token | `401` |
| List the container from the internet with a signed-in account | `AuthorizationFailure` |
| Sandboxes | One per session, `kata-vm-isolation`, on the `sandbox` node |

The storage refusal from the internet is what "public network access disabled" looks like.
Not tested: following this guide from an empty subscription in one pass, stopping and starting the
cluster, and deleting the lab. The repository's `scripts/` look for the other lab's resource names.

## 18. Logs and dashboard

```
all pods -> log agent (ama-logs) -> law-agent-portal (table ContainerLogV2) -> Grafana dashboard
```

On the cluster: **Monitor > Monitor Settings**. Turn **managed Prometheus off**, keep **container
logs** with `law-agent-portal`, then **Review + enable > Enable**.

**Figure 79.** Monitor Settings: Prometheus off, container logs on.

![monitor settings](../images/portal/79-monitor-settings.png)

**Figure 80.** Review before Enable.

![monitor review](../images/portal/80-monitor-review.png)

By default `kube-system` logs are left out. To collect every namespace and add the Grafana
dashboard, run in Cloud Shell, from the cloned repository:

```bash
RG=rg-agent-aks-portal; AKS=aks-agent-portal
az provider register -n Microsoft.Dashboard --wait
cd ~/lab/monitoring
az aks command invoke -g $RG -n $AKS --file container-logs-config.yaml \
  --command "kubectl apply -f container-logs-config.yaml"

# the agent namespace has a generated suffix
NS=$(az aks command invoke -g $RG -n $AKS \
  --command "kubectl get ns -o name | grep foundry-proj" --query logs -o tsv | cut -d/ -f2)
sed -i -e "s/law-agent-lab/law-agent-portal/g" -e "s/rg-agent-aks-lab/$RG/g" \
  -e "s/foundry-proj-aks-1091fc401e/$NS/g" aks-logs-dashboard.json
az deployment group create -g $RG -f dashboard.bicep
```

Open `aks-agent-logs` > **Open Dashboard with Grafana**. Logs appear a few minutes after they are
written. The requests table shows each playground request with its status and sandbox.

**Figure 81.** The dashboard resource.

![grafana resource](../images/portal/81-grafana-resource.png)

**Figure 82.** Grafana: log volume and agent requests with status 200.

![grafana logs](../images/portal/82-grafana-logs.png)

## Result

**Figure 83.** The resources of the lab.

![resource group](../images/portal/83-resource-group.png)

The deployments counter can show one failure, `Failure-Anomalies-Alert-Rule-Deployment`: Azure
tries to add an alert rule to Application Insights and the subscription is not registered for
`Microsoft.AlertsManagement`. The lab does not use it.

## Role assignments

| Who | Role | On | Made by |
|---|---|---|---|
| `id-portal-hosting` | Reader, Kubernetes Extension Contributor | AKS cluster | step 10 |
| `id-portal-hosting` | Managed Identity Federated Identity Credential Contributor | `id-portal-workload` | step 10 |
| `id-portal-workload` | Storage Blob Data Contributor | `stsnapportalp7k2` | step 10 |
| Cluster identity | Network Contributor | `vnet-agent-portal` | AKS wizard |
| Cluster nodes | AcrPull | registry | AKS wizard |
| Project identity | AcrPull | registry | step 14 |
| Agent identity | Storage Blob Data Contributor | container `agent-files` | step 16 |

## Known limit: no traces from inside the sandbox

The agent log repeats `Failed to resolve 'foundry-p-...-otlp.foundry-system.svc.cluster.local'`.
The file tasks work, but the agent's OpenTelemetry data is not exported.

The likely cause, not verified by a fix: the portal connects Application Insights with the
**project's managed identity**, while the Bicep version uses a **connection string** and gets a
telemetry collector service that this cluster does not have. If you need those traces, recreate
the Application Insights connection with key authentication in **Manage > Project details >
Connections**, then create a new agent version.

## Stop or delete

```bash
az aks stop  -g rg-agent-aks-portal -n aks-agent-portal   # stops node billing
az aks start -g rg-agent-aks-portal -n aks-agent-portal
```

Private endpoints, registry and storage keep billing while the cluster is stopped. To remove the
lab, delete `rg-agent-aks-portal`, then purge the deleted Foundry resource
(**Microsoft Foundry > Manage deleted resources**).

## Troubleshooting

| What you see | Cause and fix |
|---|---|
| No "Agent hosting" option | It is at the bottom of the **Connections** tab, not on Basics |
| Identity type is forced to User assigned | Expected with the AKS connection; pick `id-portal-hosting` |
| "does not have ServiceEndpoints for Microsoft.CognitiveServices" | Add the endpoint to `pe-subnet`, then select the network again |
| Private endpoint wizard lists no Foundry resource | Change **Subscription** on the Resource tab |
| `AuthorizationPermissionMismatch` in a tool result | The agent's role is missing or less than a few minutes old |
| Refused when creating the agent from Cloud Shell | Cloud Shell's IP is not in the firewall rule; run it from your computer |
| Portal cannot list containers or files | Expected: the storage account is private |
| `Failed to resolve ...-otlp...` in the agent log | See the known limit above |
