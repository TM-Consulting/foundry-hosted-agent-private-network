param location string = resourceGroup().location
param accountName string
param suffix string = substring(uniqueString(resourceGroup().id), 0, 5)
param modelName string = 'gpt-6-luna'
param modelVersion string = '2026-09-22'

var stName = 'stagentaks${suffix}'

resource st 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: stName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: { publicNetworkAccess: 'Disabled', allowSharedKeyAccess: false, allowBlobPublicAccess: false, minimumTlsVersion: 'TLS1_2' }
}
resource blob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = { parent: st, name: 'default' }
resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = { parent: blob, name: 'agent-files' }

resource zone 'Microsoft.Network/privateDnsZones@2020-06-01' = { name: 'privatelink.blob.${environment().suffixes.storage}', location: 'global' }
resource link 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: zone
  name: 'link'
  location: 'global'
  properties: { virtualNetwork: { id: resourceId('Microsoft.Network/virtualNetworks', 'vnet-agent-aks') }, registrationEnabled: false }
}
resource pe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${stName}'
  location: location
  properties: {
    subnet: { id: resourceId('Microsoft.Network/virtualNetworks/subnets', 'vnet-agent-aks', 'pe-subnet') }
    privateLinkServiceConnections: [ { name: 'blob', properties: { privateLinkServiceId: st.id, groupIds: [ 'blob' ] } } ]
  }
}
resource dns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: pe
  name: 'default'
  properties: { privateDnsZoneConfigs: [ { name: 'blob', properties: { privateDnsZoneId: zone.id } } ] }
  dependsOn: [ link ]
}

#disable-next-line BCP081
resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = { name: accountName }
#disable-next-line BCP081
resource model 'Microsoft.CognitiveServices/accounts/deployments@2025-04-01-preview' = {
  parent: account
  name: modelName
  sku: { name: 'GlobalStandard', capacity: 30 }
  properties: { model: { name: modelName, format: 'OpenAI', version: modelVersion } }
}

output containerUrl string = '${st.properties.primaryEndpoints.blob}agent-files'
output containerId string = container.id
output modelName string = model.name
