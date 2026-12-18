param location string = resourceGroup().location

param storageAccountName string
@secure()
param storageAccountKey string
param storageAccountFileShareName string

param containerAppsEnvironmentName string
param containerAppsEnvironmentStorageMountName string
param volumeName string

param containerAppName string
param cpuCores string
param memory string
param minReplicas int
param maxReplicas int
param customDomains array

param databaseServerName string
param databaseName string
param databaseUser string
@secure()
param databasePassword string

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
  // Keep workflows from reading the container's environment variables, the database password included, and its files.
  // n8n 2.0 makes these its defaults.
  {
    name: 'N8N_BLOCK_ENV_ACCESS_IN_NODE'
    value: 'true'
  }
  {
    name: 'NODES_EXCLUDE'
    value: '["n8n-nodes-base.executeCommand","n8n-nodes-base.localFileTrigger"]'
  }
  {
    name: 'N8N_RESTRICT_FILE_ACCESS_TO'
    value: '/home/node/.n8n-files'
  }
  {
    name: 'N8N_GIT_NODE_DISABLE_BARE_REPOS'
    value: 'true'
  }
]

var databasePasswordSecret = {
  name: 'database-password'
  value: databasePassword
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

resource n8nContainerApp 'Microsoft.App/containerApps@2024-10-02-preview' = {
  name: containerAppName
  dependsOn: [storageMount]
  location: location
  // n8n runs code that its users write, so it holds no managed identity; its secrets are set at deployment
  identity: {
    type: 'None'
  }
  properties: {
    managedEnvironmentId: containerAppsEnvironment.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        allowInsecure: false
        targetPort: 5678
        customDomains: [for i in range(0, length(customDomains)): {
            name: customDomains[i].domainName
            bindingType: 'SniEnabled'
            certificateId: certificates[i].id
        }]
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
