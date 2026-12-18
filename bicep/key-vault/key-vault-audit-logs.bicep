param keyVaultName string
param logAnalyticsWorkspaceName string

@minValue(4)
@maxValue(730)
param retentionInDays int

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

resource logAnalyticsWorkspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: logAnalyticsWorkspaceName
}

// Key Vault writes its audit events to the shared AzureDiagnostics table, so the retention is set on
// that table rather than on the workspace, leaving the retention of the Container Apps logs unchanged.
resource azureDiagnosticsTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: logAnalyticsWorkspace
  name: 'AzureDiagnostics'
  properties: {
    retentionInDays: retentionInDays
    totalRetentionInDays: retentionInDays
  }
}

// Azure rejects a second diagnostic setting that sends the same category to the same workspace. Some
// environments already have this setting added by hand as 'audit-log'; reusing the name updates it in place.
resource auditLogs 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: keyVault
  name: 'audit-log'
  properties: {
    workspaceId: logAnalyticsWorkspace.id
    logs: [
      {
        categoryGroup: 'audit'
        enabled: true
      }
    ]
  }
}
