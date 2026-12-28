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
