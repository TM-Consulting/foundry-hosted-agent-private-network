# Pods on the cluster, and how to test

> **Manual setup in the Azure portal:** [step-by-step guide with screenshots](portal-setup.md), from an empty resource group to a tested agent.

See also [architecture](architecture.md) and [building it in the portal](portal-setup.md).

Every pod seen on `aks-agent-lab` on 2026-12-28, why it is there, and a test you can repeat. Screenshots are from that day.

1. [The four groups](#1-the-four-groups)
2. [Your agent namespace](#2-your-agent-namespace)
3. [foundry-system](#3-foundry-system)
4. [kube-system](#4-kube-system)
5. [When pods are created and removed](#5-when-pods-are-created-and-removed)
6. [Test it, step by step](#6-test-it-step-by-step)
7. [Capacity: how many sessions fit](#7-capacity-how-many-sessions-fit)
8. [Troubleshooting](#8-troubleshooting)

## 1. The four groups

| Namespace | Who creates it | Why | Node pool |
|---|---|---|---|
| `foundry-proj-aks-...` | Foundry, one per project | Runs your agent | sandbox |
| `foundry-system` | Foundry cluster extension `Microsoft.Foundry.HostedAgents` | Manages and routes agents | sandbox |
| `kube-system` | AKS | Normal cluster services | system (node agents on both) |
| `aks-command` | `az aks command invoke` | Temporary pod that runs your kubectl command | system |

Microsoft does not document each component. The "why" below comes from the pod's own logs where noted, otherwise from its name.

## 2. Your agent namespace

![Pods in the agent namespace](../images/12-pods-agent-namespace.png)

| Pod | Containers | Why |
|---|---|---|
| `sbx-...` | 3 (below) | One **agent session**. This is where your request is executed |
| `foundry-project-...` | `collector` | OpenTelemetry collector for this project; receives traces |

### Inside one `sbx-` pod

![Agent pod overview](../images/13-agent-pod-overview.png)

The node selectors show it can only run on the sandbox pool, with Kata VM isolation: each pod is its own small virtual machine.

![Containers of an agent pod](../images/14-agent-pod-containers.png)

| Container | Image | Why | CPU / memory request |
|---|---|---|---|
| `agent` | your `filesagent` image from your registry | **Your code** (`agent/main.py`) | 350m / 1 GiB |
| `foundry-sandbox-ingress` | Microsoft, Envoy | Front door of the pod; passes requests to your container | 50m / 64 MiB |
| `foundry-sandbox-agent` | Microsoft | Helper service next to your agent (role from its name) | 100m / 128 MiB |

## 3. foundry-system

![Pods in foundry-system](../images/11-pods-foundry-system.png)

| Pod | Copies | Why | Seen in its log |
|---|---|---|---|
| `foundry-router` | 3 | Entry point: receives requests from Foundry on `172.16.7.201` and sends them to the right agent pod | `POST /responses` with the target sandbox |
| `foundry-controller` | 2 | Creates, suspends and resumes agent pods | `ResumeSandbox`, `SandboxResumeCompleted`, `AutoSuspend` |
| `foundry-activity-service` | 1 | Tracks which sessions are active, so idle ones can be suspended | `activity_service_ingest_summary` |
| `foundry-identity-proxy` | 2 | Gets and caches Entra tokens for agents | `identity_proxy_token_cache_snapshot` |
| `foundry-egress-proxy` | 1 per sandbox node | Outbound path of agent pods, including their token requests | `egress_proxy_identity_request_forwarded path=/msi/token` |
| `foundry-node-agent` | 1 per sandbox node | Session storage volumes and disk throttling on the node | `CsiPublish`, `RestoreFinalize`, `IoThrottle` |
| `foundry-certificate-manager` | 2 | Certificates between components | `ReconcileWorkloadCertificates` |
| `foundry-user-telemetry` | 1 per sandbox node | Forwards agent traces to the project collector | `...adapter...:4318, HTTP status=200` |
| `foundry-system-log-collector` | 1 per sandbox node | Ships component logs to Azure Blob storage (destination not checked) | `content uploaded successfully` |
| `foundry-telemetry-controller` | 2 | Manages the telemetry configuration | warnings about a missing system-log secret |

## 4. kube-system

These are standard AKS pods, not Foundry. "Per node" means one on each of the two nodes.

| Pod | Why |
|---|---|
| `coredns`, `coredns-autoscaler` | DNS inside the cluster |
| `kube-proxy` (per node) | Kubernetes service routing |
| `azure-cns` (per node) | Pod IP addresses (Azure CNI) |
| `azure-ip-masq-agent` (per node) | Outbound address translation |
| `azure-npm` (per node) | Enforces **network policies**, which the preview requires |
| `azure-wi-webhook-controller-manager` | **Workload identity**, which the preview requires |
| `cloud-node-manager` (per node) | Links nodes with Azure |
| `csi-azuredisk-node`, `csi-azurefile-node` (per node) | Disk and file share drivers |
| `konnectivity-agent`, `konnectivity-agent-autoscaler` | Connection from the AKS control plane to the nodes |
| `metrics-server` | CPU and memory metrics |

## 5. When pods are created and removed

```
request without a session id  ->  controller creates a new sbx- pod  ->  router sends the request to it
request with the same session id  ->  same pod
session idle for a while  ->  pod suspended (deployment 0/0)
```

![Active and suspended agent deployments](../images/10-deployments-idle-and-active.png)

`1/1` is running now; `0/0` is suspended and uses no CPU or memory. The idle time before suspension was not measured. A suspended pod's `kubectl` logs are gone.

The `foundry-system` and `kube-system` pods run all the time.

## 6. Test it, step by step

### Step 1: send a marked request

Foundry portal, agent `files-agent`, **Playground**:

```
Write a file test-7781.txt containing: hello from the pod test
```

![Playground test with log stream](../images/09-test-playground.png)

Expected: the answer contains `"written": "test-7781.txt"`, and **Log stream** on the right shows lines from the agent pod.

### Step 2: see the pod

Azure portal, `aks-agent-lab`, **Workloads**, tab **Pods**, filter on the `foundry-proj-aks-...` namespace. The newest `sbx-` pod is yours.

### Step 3: match the request

```bash
scripts/monitor.sh 10m
```

Real output from this test (shortened):

```text
== requests through foundry-router
2026-12-28T21:06:20 POST /responses 200 3699ms 75e4d78d-3813-48e6-9a84-1651235ad60c sbx-13841f6f48bd

== what the agent containers logged
--- pod/sbx-13841f6f48bd40299e0396d8bf-...
21:06:20 Inbound POST /responses started (x-request-id: 75e4d78d-3813-48e6-9a84-1651235ad60c)
21:06:21 HTTP Request: POST https://foundryk8saj3so.services.ai.azure.com/.../openai/v1/responses "200 OK"
21:06:24 Inbound POST /responses completed with status 200 in 3695.9ms
```

**Proof:** the same request ID and the same pod name appear in the router and in the agent container.

In the portal you can also open the pod and choose **Live logs**. It only shows lines written after you open it.

### Step 4: keep a session in one pod

```bash
source scripts/env.sh
post() { curl -sS -X POST "$BASE/agents/files-agent/endpoint/protocols/openai/responses?api-version=v1" \
  -H "$AUTH" -H "Content-Type: application/json" -d "$1"; }

S=$(post '{"input":"Read from-aks.txt"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["agent_session_id"])')
post "{\"input\":\"Read from-aks.txt\",\"agent_session_id\":\"$S\"}"
scripts/monitor.sh 2m
```

Result on 2026-12-28, both requests in one pod:

```text
2026-12-28T21:09:19  3888ms  sbx-7db8ceebacbb
2026-12-28T21:09:24  3111ms  sbx-7db8ceebacbb
```

## 7. Capacity: how many sessions fit

| | CPU | Memory |
|---|---|---|
| One agent pod | 500m | about 1.8 GiB (1.2 GiB containers + 600 MiB Kata overhead) |
| Sandbox node (`Standard_D8as_v5`) allocatable | 7820m | about 26 GiB |

The `foundry-system` pods use part of the node, so **about 10 agent pods** fit at once; CPU is the limit. This is a calculation, not a load test.

It did happen: after many requests without a session ID, one failed with

```text
aks_insufficient_capacity: The AKS sandbox node pool does not have enough capacity to schedule the sandbox.
```

Ways out: send `agent_session_id` to reuse pods; run `scripts/stop-sessions.sh` (stops pods, keeps the sessions); wait for idle pods to be suspended; add sandbox nodes or enable the cluster autoscaler (costs more; not tried here).

## 8. Troubleshooting

| Symptom | Cause and action |
|---|---|
| `aks_insufficient_capacity` | Node full, see section 7 |
| No `sbx-` pod | All sessions suspended; send a request |
| First request is slow | A new pod is starting; the router logs `503` readiness checks meanwhile |
| Log stream says "Session not started" | Send a message first |
| `Connection refused` to `...otlp:4318` in agent log | Seen while the telemetry pod restarted; the exporter retried |
