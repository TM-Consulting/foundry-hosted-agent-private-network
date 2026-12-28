# Architecture

Based on Microsoft's [architecture and resources](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agent-own-aks-architecture-resources) page for hosted agents on your own AKS (preview). The diagrams below are redrawn with the resources of this lab; see that page for the originals.

## Three parts, three owners

| Part | Run by | In this lab |
|---|---|---|
| Foundry Agent Service: deploy, version, authenticate, invoke | Microsoft | `foundryk8saj3so` / `proj-aks` |
| Workload plane: nodes, capacity, network, policies, supporting resources | You | `aks-agent-lab`, `vnet-agent-aks`, registry, storage |
| AKS control plane (Kubernetes API server) | Azure | part of `aks-agent-lab` |

## 1. Request flow

![Architecture and request flow](../images/15-architecture.png)

Separately, `foundry-controller` talks to the Kubernetes API server to create and maintain the agent pods.

According to Microsoft, the same path through Foundry is used when an app in your cluster calls an agent, and when one agent calls another: callers do not go to the pod directly. Neither case was tested here.

**Evidence from this lab:** the router log shows `172.16.7.201` and `POST /responses` with the target pod; the agent log shows the same request ID ([testing guide](README.md#6-test-it-step-by-step)). That Foundry enters through `agent-subnet2` follows from the configuration and the documentation; source addresses were not checked.

## 2. Image flow

![Image flow](../images/16-image-flow.png)

The running container does not pull its own image: the node's kubelet does, with its identity. A third-party registry would need a credential provider configured on the nodes.

## 3. Traces and logs

![Telemetry flow](../images/17-telemetry-flow.png)

Pod logs (stdout and stderr) are stored in Log Analytics and shown in [Grafana](../monitoring/README.md). Foundry also records invocation traces on its side. You could add your own exporters (Prometheus, Datadog, New Relic are named by Microsoft); not done here.

## Identities

| Identity (Microsoft's name) | In this lab | Used for |
|---|---|---|
| Operator | your account | Onboard the cluster, deploy agents |
| Hosting identity | `id-foundry-hosting` | Foundry manages its components on AKS |
| AKS kubelet identity | cluster's kubelet identity | Pull the image from the registry |
| Workload identity | `id-foundry-workload` | `foundry-system` components access snapshot storage |
| Agent identity (one per agent) | `files-agent` identity | Your code reads and writes `agent-files` |

The agent gets its token from Foundry's token service, so there is no secret in the image.

## Storage

| Account | Content | Managed by |
|---|---|---|
| `stagentaksaj3so` | Files your agent writes | You |
| `stsnapaksaj3so` | Archive of each session's HOME directory, so a session can be suspended and resumed | Foundry |

## Certificates inside the cluster

Foundry encrypts traffic between its components with its own certificate authority (mutual TLS) and renews the certificates. Microsoft says not to change or delete those resources.
