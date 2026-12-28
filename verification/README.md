# verification

Outputs of `scripts/verify.sh`, taken from the live environment on 2026-12-28. Subscription, tenant and object IDs and the public IP are replaced by placeholders.

| File | Content |
|---|---|
| `01-resources.txt` | Resources in the group |
| `02-network.txt` | Subnets, private endpoints, NSG |
| `03-dns.txt` | Private DNS records |
| `04-aks.txt` | Cluster settings, node pools, extension |
| `05-cluster.txt` | Nodes, `foundry-system`, agent pods |
| `06-foundry.txt` | Account settings, AKS binding, connections, model |
| `07-storage.txt` | Storage settings and files |
| `08-roles.txt` | Role assignments |
| `09-end-to-end.txt` | Write, read, list through the agent |
