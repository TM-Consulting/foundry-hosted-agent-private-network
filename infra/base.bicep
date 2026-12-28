// Everything the Foundry resource needs before it is created: network, AKS, registry,
// file storage, private DNS zones and monitoring. Deploy this first, then foundry.bicep.
param location string = resourceGroup().location
param suffix string = substring(uniqueString(resourceGroup().id), 0, 5)
@description('Object ID of the person who runs kubectl against the cluster.')
param myObjectId string
param myIp string

var storageName = 'stagentaks${suffix}'
var zoneNames = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
  'privatelink.blob.${environment().suffixes.storage}'
]

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-agent-aks'
  location: location
  properties: {
    addressSpace: { addressPrefixes: [ '172.16.0.0/16' ] }
    subnets: [
      { name: 'agent-subnet2', properties: { addressPrefix: '172.16.2.0/24', delegations: [ { name: 'apps', properties: { serviceName: 'Microsoft.App/environments' } } ] } }
      { name: 'pe-subnet', properties: { addressPrefix: '172.16.1.0/24' } }
      { name: 'aks-subnet', properties: { addressPrefix: '172.16.4.0/22' } }
    ]
  }
}

resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [for z in zoneNames: { name: z, location: 'global' }]
resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [for (z, i) in zoneNames: {
  parent: zones[i]
  name: 'link'
  location: 'global'
  properties: { virtualNetwork: { id: vnet.id }, registrationEnabled: false }
}]

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: 'acragentaks${suffix}'
  location: location
  sku: { name: 'Basic' }
}

resource aks 'Microsoft.ContainerService/managedClusters@2025-10-01' = {
  name: 'aks-agent-lab'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    dnsPrefix: 'aks-agent-${suffix}'
    enableRBAC: true
    aadProfile: { managed: true, enableAzureRBAC: true }
    oidcIssuerProfile: { enabled: true }
    securityProfile: { workloadIdentity: { enabled: true } }
    // pod logs to Log Analytics (see monitoring/)
    addonProfiles: { omsagent: { enabled: true, config: { logAnalyticsWorkspaceResourceID: law.id, useAADAuth: 'true' } } }
    networkProfile: { networkPlugin: 'azure', networkPluginMode: 'overlay', networkPolicy: 'azure', podCidr: '10.244.0.0/16', serviceCidr: '10.0.0.0/16', dnsServiceIP: '10.0.0.10' }
    agentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        count: 1
        vmSize: 'Standard_D4ds_v5'
        osType: 'Linux'
        osSKU: 'AzureLinux'
        vnetSubnetID: vnet.properties.subnets[2].id
      }
      {
        // agent sessions run here, each in its own Kata VM
        name: 'sandbox'
        mode: 'User'
        count: 1
        vmSize: 'Standard_D8as_v5'
        osType: 'Linux'
        osSKU: 'AzureLinux'
        workloadRuntime: 'KataVmIsolation'
        nodeLabels: { 'agents.ai.azure.com/sandbox-node': 'true' }
        vnetSubnetID: vnet.properties.subnets[2].id
      }
    ]
  }
}

resource st 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Deny', ipRules: [ { value: myIp, action: 'Allow' } ] }
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
  }
}
resource blob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = { parent: st, name: 'default' }
resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = { parent: blob, name: 'agent-files' }

resource stPe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${storageName}'
  location: location
  properties: {
    subnet: { id: vnet.properties.subnets[1].id }
    privateLinkServiceConnections: [ { name: 'blob', properties: { privateLinkServiceId: st.id, groupIds: [ 'blob' ] } } ]
  }
}
resource stDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: stPe
  name: 'default'
  properties: { privateDnsZoneConfigs: [ { name: 'blob', properties: { privateDnsZoneId: zones[3].id } } ] }
  dependsOn: [ links ]
}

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

var netContributor = '4d97b98b-1d4f-4787-a291-c67834d212e7'
var aksClusterAdmin = 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b'
// lets AKS create the internal load balancer in the VNet
resource aksNet 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vnet
  name: guid(vnet.id, aks.id, netContributor)
  properties: { principalId: aks.identity.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', netContributor) }
}
resource meAks 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: aks
  name: guid(aks.id, myObjectId, aksClusterAdmin)
  properties: { principalId: myObjectId, principalType: 'User', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', aksClusterAdmin) }
}
