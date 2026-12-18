param location string = resourceGroup().location

param storageAccountName string
@secure()
param storageAccountKey string
param storageAccountFileShareName string

param keyVaultName string
param managedIdentityForKeyVaultId string

param containerAppsEnvironmentName string
param containerAppsEnvironmentStorageMountName string
param volumeName string

param containerAppName string
param cpuCores string
param memory string
param minReplicas int
param maxReplicas int
param customDomains array
@description('True accepts traffic only from other apps in the Container Apps environment, not from the virtual network or the internet. Custom domains and ipSecurityRestrictions need traffic from outside the environment, so leave them empty.')
param ingressLimitedToEnvironment bool
@description('Same format as the PHP app\'s ipSecurityRestrictions. Webhook callers must be allowed too.')
param ipSecurityRestrictions array

param databaseServerName string
param databaseName string
param databaseUser string
param databasePasswordSecretName string

param webhookUrl string

param provisionHttpScaleRule bool
param httpScaleRuleConcurrentRequestsThreshold int
param provisionCronScaleRule bool
param cronScaleRuleDesiredReplicas int
param cronScaleRuleStartSchedule string
param cronScaleRuleEndSchedule string
param cronScaleRuleTimezone string

resource database 'Microsoft.DBforPostgreSQL/flexibleServers@2023-12-01-preview' existing = {
  name: databaseServerName
}

resource containerAppsEnvironment 'Microsoft.App/managedEnvironments@2023-11-02-preview' existing = {
  name: containerAppsEnvironmentName
}

resource storageMount 'Microsoft.App/managedEnvironments/storages@2023-11-02-preview' = {
  parent: containerAppsEnvironment
  name: containerAppsEnvironmentStorageMountName
  properties: {
    azureFile: {
      accountName: storageAccountName
      accountKey: storageAccountKey
      shareName: storageAccountFileShareName
      accessMode: 'ReadWrite'
    }
  }
}

resource certificates 'Microsoft.App/managedEnvironments/managedCertificates@2022-11-01-preview' existing = [for customDomain in customDomains: {
  parent: containerAppsEnvironment
  name: customDomain.certificateName
}]

var envVars = [
  {
    name: 'DB_TYPE'
    value: 'postgresdb'
  }
  {
    name: 'DB_POSTGRESDB_DATABASE'
    value: databaseName
  }
  {
    name: 'DB_POSTGRESDB_HOST'
    value: database.properties.fullyQualifiedDomainName
  }
  {
    name: 'DB_POSTGRESDB_PORT'
    value: '5432'
  }
  {
    name: 'DB_POSTGRESDB_USER'
    value: databaseUser
  }
  {
    name: 'DB_POSTGRESDB_PASSWORD'
    secretRef: 'database-password'
  }
  {
    name: 'DB_POSTGRESDB_SCHEMA'
    value: 'public'
  }
  {
    name: 'WEBHOOK_URL'
    value: webhookUrl
  }
]

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}
resource databasePasswordInKeyVault 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: databasePasswordSecretName
}
var databasePasswordSecret = {
  name: 'database-password'
  keyVaultUrl: databasePasswordInKeyVault.properties.secretUri
  identity: managedIdentityForKeyVaultId
}

var probes = [
  {
    type: 'Startup'
    httpGet: { scheme: 'HTTP', port: 5678, path: '/healthz' }
    initialDelaySeconds: 1
    periodSeconds: 5
    failureThreshold: 30
    timeoutSeconds: 3
  }
  {
    type: 'Liveness'
    httpGet: { scheme: 'HTTP', port: 5678, path: '/healthz/readiness' }
    periodSeconds: 10
    failureThreshold: 3
    timeoutSeconds: 5
  }
  {
    type: 'Readiness'
    httpGet: { scheme: 'HTTP', port: 5678, path: '/healthz/readiness' }
    periodSeconds: 5
    failureThreshold: 6
    timeoutSeconds: 5
  }
]

module scaleRules './scale-rules/container-app-scale-rules.bicep' = {
  name: 'n8n-container-app-scale-rules'
  params: {
    provisionHttpScaleRule: provisionHttpScaleRule
    httpScaleRuleConcurrentRequestsThreshold: httpScaleRuleConcurrentRequestsThreshold
    provisionCronScaleRule: provisionCronScaleRule
    cronScaleRuleTimezone: cronScaleRuleTimezone
    cronScaleRuleStartSchedule: cronScaleRuleStartSchedule
    cronScaleRuleEndSchedule: cronScaleRuleEndSchedule
    cronScaleRuleDesiredReplicas: cronScaleRuleDesiredReplicas
  }
}

// Managed certificates for custom domains need DigiCert's validation IPs allowed (see container-app-php.bicep)
var ipSecurityRestrictionsConsolidated = (!empty(ipSecurityRestrictions) && !ingressLimitedToEnvironment)
  ? (ipSecurityRestrictions[0].action == 'Allow' ? concat(ipSecurityRestrictions, loadJsonContent('digicert-ip-allowances.json')) : ipSecurityRestrictions)
  : null

resource n8nContainerApp 'Microsoft.App/containerApps@2024-10-02-preview' = {
  name: containerAppName
  dependsOn: [storageMount]
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentityForKeyVaultId}': {}
    }
  }
  properties: {
    managedEnvironmentId: containerAppsEnvironment.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: !ingressLimitedToEnvironment
        allowInsecure: false
        targetPort: 5678
        customDomains: [for i in range(0, length(customDomains)): {
            name: customDomains[i].domainName
            bindingType: 'SniEnabled'
            certificateId: certificates[i].id
        }]
        ipSecurityRestrictions: ipSecurityRestrictionsConsolidated
      }
      secrets: [databasePasswordSecret]
    }
    template: {
      containers: [
        {
          name: 'n8n'
          image: 'n8nio/n8n:1.123.102'
          resources: {
            cpu: json(cpuCores)
            memory: memory
          }
          env: envVars
          volumeMounts: [
            {
              mountPath: '/home/node/.n8n'
              volumeName: volumeName
            }
          ]
          probes: probes
        }
      ]
      volumes: [
        {
          name: volumeName
          storageName: containerAppsEnvironmentStorageMountName
          storageType: 'AzureFile'
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        rules: scaleRules.outputs.scaleRules
      }
    }
  }
}
