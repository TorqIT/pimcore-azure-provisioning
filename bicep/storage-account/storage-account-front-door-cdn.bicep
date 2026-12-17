param location string = resourceGroup().location

param frontDoorProfileName string
param endpointName string
param storageAccountName string
param storageAccountAssetsContainerName string

param ipRules array

@description('Expiry (ISO 8601) of the SAS that Front Door uses to read the assets container. Defaults to one year after the deployment, so a full provisioning rotates it.')
param storageSasExpiry string = dateTimeAdd(utcNow(), 'P1Y')

resource storageAccount 'Microsoft.Storage/storageAccounts@2025-08-01' existing = {
  name: storageAccountName
}

// Service SAS scoped to the assets container: read only, HTTPS only, bounded expiry
var storageAccountSasToken string = storageAccount.listServiceSas('2022-09-01', {
  canonicalizedResource: '/blob/${storageAccountName}/${storageAccountAssetsContainerName}'
  signedResource: 'c'
  signedPermission: 'r'
  signedExpiry: storageSasExpiry
  signedProtocol: 'https'
}).serviceSasToken

resource frontDoorProfile 'Microsoft.Cdn/profiles@2025-06-01' = {
  name: frontDoorProfileName
  location: 'global'
  sku: {
    name: 'Standard_AzureFrontDoor'
  }
}

resource endpoint 'Microsoft.Cdn/profiles/afdEndpoints@2025-06-01' = {
  name: endpointName
  parent: frontDoorProfile
  location: location
}

// TODO custom domains

var storageAccountOriginHostName = '${storageAccountName}.blob.${environment().suffixes.storage}'
resource storageAccountOriginGroup 'Microsoft.Cdn/profiles/originGroups@2025-06-01' = {
  name: 'storage-account'
  parent: frontDoorProfile
  properties: {
    loadBalancingSettings: {
      sampleSize: 4
      successfulSamplesRequired: 3
    }
    healthProbeSettings: {
      probePath: '/'
      probeRequestType: 'HEAD'
      probeProtocol: 'Https'
      probeIntervalInSeconds: 100
    }
  }
}
resource storageAccountOrigin 'Microsoft.Cdn/profiles/originGroups/origins@2025-06-01' = {
  name: 'storage-account'
  parent: storageAccountOriginGroup
  properties: {
    hostName: storageAccountOriginHostName
    httpPort: 80
    httpsPort: 443
    originHostHeader: storageAccountOriginHostName
    priority: 1
    weight: 1000
    enabledState: 'Enabled'
  }
}

resource cdnRoute 'Microsoft.Cdn/profiles/afdEndpoints/routes@2025-06-01' = {
  name: 'cdn'
  parent: endpoint
  dependsOn: [
    storageAccountOrigin
  ]
  properties: {
    originGroup: {
      id: storageAccountOriginGroup.id
    }
    supportedProtocols: [
      'Http'
      'Https'
    ]
    patternsToMatch: [
      '/*'
    ]
    ruleSets: [
      {
        id: storageAccountRuleSet.id
      }
    ]
    forwardingProtocol: 'MatchRequest'
    httpsRedirect: 'Enabled'
    enabledState: 'Enabled'
    linkToDefaultDomain: 'Enabled'
  }
}

resource storageAccountRuleSet 'Microsoft.Cdn/profiles/ruleSets@2025-06-01' = {
  parent: frontDoorProfile
  name: 'storageAccount'

  // Route URLs containing "image-thumb" to the "thumbnails" subpath in the assets container
  resource thumbnailsRule 'rules' = {
    name: 'thumbnails'
    properties: {
      order: 1
      conditions: [
        {
          name: 'UrlPath'
          parameters: {
            typeName: 'DeliveryRuleUrlPathMatchConditionParameters'
            operator: 'Contains'
            matchValues: [
              'image-thumb'
            ] 
          }
        }
      ]
      actions: [
        {
          name: 'UrlRewrite'
          parameters: {
            typeName: 'DeliveryRuleUrlRewriteActionParameters'
            sourcePattern: '/'
            destination: '/${storageAccountAssetsContainerName}/thumbnails/{url_path}?${storageAccountSasToken}'
            preserveUnmatchedPath: false
          }
        }
      ]
      matchProcessingBehavior: 'Stop'
    }
  }

  // Catch-all rule to send all remaining requests to the "assets" subpath in the assets container
  resource assetsCatchAllRule 'rules' = {
    name: 'assetsCatchAll'
    properties: {
      order: 2
      conditions: [
      ]
      actions: [
        {
          name: 'UrlRewrite'
          parameters: {
            typeName: 'DeliveryRuleUrlRewriteActionParameters'
            sourcePattern: '/'
            destination: '/${storageAccountAssetsContainerName}/assets/{url_path}?${storageAccountSasToken}'
            preserveUnmatchedPath: false
          }
        }
      ]
    }
  }
}

var ipAllowances = map(filter(ipRules, ipRule => ipRule.action == 'Allow'), ipRule => ipRule.ipAddressRange)
resource cdnWafPolicy 'Microsoft.Network/FrontDoorWebApplicationFirewallPolicies@2025-03-01' = if (!empty(ipAllowances)) {
  name: 'cdnWafPolicy'
  location: location
  sku: {
    name: 'Standard_AzureFrontDoor'
  }
  properties: {
    customRules: {
      rules: [
        // IP rule allowances
        {
          name: 'ipAllowances'
          ruleType: 'MatchRule'
          priority: 100
          matchConditions: [
            {
              operator: 'IPMatch'
              matchVariable: 'SocketAddr'
              matchValue: ipAllowances
            }
          ]
          action: 'Allow'
        }
        // Catch all rule to block everything else
        {
          name: 'catchAllBlock'
          priority: 200
          ruleType: 'MatchRule'
          matchConditions: [
            {
              operator: 'IPMatch'
              matchVariable: 'SocketAddr'
              matchValue: [
                '0.0.0.0/0'
                '::/0'
              ]
            }
          ]
          action: 'Block'
        }
      ]
    }
  }
}

resource cdnSecurityPolicy 'Microsoft.Cdn/profiles/securityPolicies@2025-06-01' = if (!empty(ipAllowances)) {
  name: 'cdn-security-policy'
  parent: frontDoorProfile
  properties: {
    parameters: {
      type: 'WebApplicationFirewall'
      wafPolicy: {
        id: cdnWafPolicy.id
      }
      associations: [
        {
          domains: [
            {
              id: endpoint.id
            }
          ]
          patternsToMatch: [
            '/*'
          ]
        }
      ]
    }
  }
}
