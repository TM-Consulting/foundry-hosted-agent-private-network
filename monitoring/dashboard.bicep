// Azure Monitor dashboard with Grafana: pod logs of the cluster.
param location string = resourceGroup().location

#disable-next-line BCP081
resource dash 'Microsoft.Dashboard/dashboards@2025-09-01-preview' = {
  name: 'aks-agent-logs'
  location: location
  tags: { GrafanaDashboardResourceType: 'aks-agent-logs' }
  properties: {}
}
#disable-next-line BCP081
resource definition 'Microsoft.Dashboard/dashboards/dashboardDefinitions@2025-09-01-preview' = {
  parent: dash
  name: 'default'
  properties: { serializedData: loadTextContent('aks-logs-dashboard.json') }
}
