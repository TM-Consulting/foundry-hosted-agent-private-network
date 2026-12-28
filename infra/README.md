# infra

| File | Creates |
|---|---|
| `base.bicep` | VNet and subnets, private DNS zones, registry, AKS (two pools), file storage with private endpoint, Log Analytics, Application Insights, roles for AKS and the operator |
| `foundry.bicep` | Hosting and workload identities, snapshot storage with private endpoint, their roles, the Foundry account bound to AKS with subnet injection, project, private endpoint, model deployment, connections |

The `omsagent` add-on in `base.bicep` sends pod logs to Log Analytics. The all-namespaces setting and the dashboard are in [monitoring/](../monitoring/); that add-on block was added after the what-if comparison and only compiled.

To build the same lab by clicking instead, see [docs/portal-setup.md](../docs/portal-setup.md).

Order matters: `base.bicep`, then `foundry.bicep`. Role assignments must exist before the account is created.

| Parameter | Meaning |
|---|---|
| `myIp` | Public IP allowed on the Foundry and storage firewalls |
| `myObjectId` | Entra object ID of the operator |
| `location` | Region, default is the resource group region |
| `suffix` | Name suffix, derived from the resource group ID |

```bash
az deployment group what-if -g <rg> -f infra/base.bicep -p myIp=<ip> myObjectId=<id>
az deployment group create  -g <rg> -f infra/base.bicep -p myIp=<ip> myObjectId=<id>
az deployment group create  -g <rg> -f infra/foundry.bicep -p myIp=<ip> myObjectId=<id>
```

Notes:

- The AKS binding (`agentHostingConfigurations`) can only be set at account creation.
- `KataVmIsolation` needs AKS API version `2025-10-01` or later.
- The templates were compared with the live environment by what-if, not deployed into an empty resource group.
