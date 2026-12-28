# monitoring: pod logs in Grafana

```
all pods -> Container insights agent (ama-logs) -> Log Analytics law-agent-lab (table ContainerLogV2) -> Grafana dashboard
```

The dashboard is an **Azure Monitor dashboard with Grafana**: it lives in the Azure portal, so there is no Grafana server to run.

## Open it

Azure portal, resource group `rg-agent-aks-lab`, **aks-agent-logs**, then **Open Dashboard with Grafana**.

![Requests and agent logs](../images/18-grafana-requests.png)

| Panel | Shows |
|---|---|
| Log lines per namespace | Volume over time |
| Agent requests through foundry-router | Status, duration, request ID and agent pod of each request |
| Agent container logs | Output of your agent |
| All pod logs | Everything; use **Namespace** and **Search text** to filter |

![All pod logs](../images/19-grafana-all-logs.png)

To follow one request, copy its `request_id` into **Search text**: the agent log lines carrying it remain.

Logs appear a few minutes after they are written. Scroll down in the dashboard for the lower panels.

## Set it up

For the lab built in the portal, see [step 18 of the portal guide](../docs/portal-setup.md#18-logs-and-dashboard).

| File | Content |
|---|---|
| `container-logs-config.yaml` | Includes every namespace; by default `kube-system` is excluded |
| `aks-logs-dashboard.json` | Dashboard definition |
| `dashboard.bicep` | Creates the dashboard from that file |

```bash
RG=rg-agent-aks-lab
WS=$(az monitor log-analytics workspace show -g $RG -n law-agent-lab --query id -o tsv)
az provider register -n Microsoft.Dashboard --wait
az aks enable-addons -g $RG -n aks-agent-lab -a monitoring --workspace-resource-id "$WS"
cd monitoring
az aks command invoke -g $RG -n aks-agent-lab --file container-logs-config.yaml --command "kubectl apply -f container-logs-config.yaml"
az deployment group create -g $RG -f dashboard.bicep
```

Viewers need read access to the dashboard and **Monitoring Reader** on the logs.

## Cost and limits

- Log Analytics bills by the volume ingested. `foundry-system` writes the most. The monthly volume was not measured.
- To reduce it, exclude namespaces in `container-logs-config.yaml`.
- Retention of the workspace is 30 days.
- Turn it off: `az aks disable-addons -g rg-agent-aks-lab -n aks-agent-lab -a monitoring`.
