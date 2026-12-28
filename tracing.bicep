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
