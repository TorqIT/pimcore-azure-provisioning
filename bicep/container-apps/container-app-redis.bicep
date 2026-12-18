param location string = resourceGroup().location

param containerAppsEnvironmentName string
param containerAppName string
param cpuCores string
@description('Sets the required memory for the Container App')
param memory string
@description('Sets the maxmemory setting on the redis-server binary')
param maxMemorySetting string
@description('Container App secret holding the Redis AUTH password, as a Key Vault reference (name, keyVaultUrl, identity). Leave empty to run Redis without AUTH.')
param passwordSecret object = {}
@description('User-assigned identity that can read passwordSecret from Key Vault')
param managedIdentityId string = ''

resource containerAppsEnvironment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: containerAppsEnvironmentName
}
var containerAppsEnvironmentId = containerAppsEnvironment.id

var requirePassword = !empty(passwordSecret)
var redisArgs = '--maxmemory ${maxMemorySetting} --maxmemory-policy volatile-lru --save ""'

resource redisContainerApp 'Microsoft.App/containerApps@2024-10-02-preview' = {
  name: containerAppName
  location: location
  identity: requirePassword ? {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentityId}': {}
    }
  } : null
  properties: {
    managedEnvironmentId: containerAppsEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ...(requirePassword ? {
        secrets: [passwordSecret]
      } : {})
      ingress: {
        targetPort: 6379
        external: false
        transport: 'Tcp'
        exposedPort: 6379
      }
    }
    template: {
      containers: [
        {
          name: 'redis'
          image: 'docker.io/redis:8.12.0-alpine'
          ...(requirePassword ? {
            env: [
              {
                name: 'REDIS_PASSWORD'
                secretRef: passwordSecret.name
              }
            ]
            // A shell expands the password from the secret, so it never appears in the template
            command: [
              'sh'
              '-c'
              'exec redis-server ${redisArgs} --requirepass "$REDIS_PASSWORD"'
            ]
          } : {
            command: [
              'redis-server'
              '--maxmemory ${maxMemorySetting}'
              '--maxmemory-policy volatile-lru'
              '--save ""'
            ]
          })
          resources: {
            cpu: json(cpuCores)
            memory: memory
          }
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1 
      }
    }
  }
}
