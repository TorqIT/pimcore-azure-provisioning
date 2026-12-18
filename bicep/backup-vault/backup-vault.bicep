param location string = resourceGroup().location

param name string
@allowed(['On', 'Off', 'AlwaysOn'])
param softDeleteState string
@minValue(14)
@maxValue(180)
param softDeleteRetentionDays int

resource backupVault 'Microsoft.DataProtection/backupVaults@2022-12-01' = {
  name: name
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    storageSettings: [
      {
        datastoreType: 'VaultStore'
        type: 'LocallyRedundant'
      }
    ]
    securitySettings: {
      softDeleteSettings: softDeleteState == 'Off' ? {
        state: softDeleteState
      } : {
        state: softDeleteState
        retentionDurationInDays: softDeleteRetentionDays
      }
    }
  }
}
