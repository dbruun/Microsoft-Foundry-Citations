targetScope = 'resourceGroup'

@description('Globally unique name for the new Azure AI Search service.')
param searchName string

param location string = resourceGroup().location

@description('Existing storage account name.')
param storageAccountName string

@description('Resource group containing the existing storage account in this subscription.')
param storageResourceGroup string = resourceGroup().name

resource search 'Microsoft.Search/searchServices@2024-06-01-preview' = {
  name: searchName
  location: location
  sku: {
    name: 'basic'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    replicaCount: 1
    partitionCount: 1
    hostingMode: 'default'
    publicNetworkAccess: 'Enabled'
    disableLocalAuth: true
    authOptions: {
      aadOrApiKey: {
        aadAuthFailureMode: 'http401WithBearerChallenge'
      }
    }
  }
}

module storageAccess './storage-access.bicep' = {
  name: 'search-storage-access'
  scope: resourceGroup(storageResourceGroup)
  params: {
    storageAccountName: storageAccountName
    principalId: search.identity.principalId
  }
}

output searchEndpoint string = 'https://${search.name}.search.windows.net'
output searchPrincipalId string = search.identity.principalId
