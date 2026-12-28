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
