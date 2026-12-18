param location string = resourceGroup().location

param virtualNetworkName string
param virtualNetworkAddressSpace string

param containerAppsSubnetName string
@description('Address space to allocate for the Container Apps subnet. Note that a subnet of at least /23 is required, and it must be occupied exclusively by the Container Apps Environment and its Apps.')
param containerAppsSubnetAddressSpace string
param containerAppsEnvironmentUseWorkloadProfiles bool
param containerAppsEnvironmentName string
param containerAppsSubnetNatGatewayName string
param containerAppsSubnetNatGatewayPublicIpName string

param databaseSubnetName string
@description('Address space to allocate for the database subnet. Note that a subnet of at least /29 is required and it must be a delegated subnet occupied exclusively by the database.')
param databaseSubnetAddressSpace string

param privateEndpointsSubnetName string
@description('Address space to allocate for Private Endpoints')
param privateEndpointsSubnetAddressSpace string

param provisionN8N bool
param n8nDatabaseSubnetName string
@description('Address space to allocate for the n8n Postgres database subnet. Note that a subnet of at least /28 is required and it must be a delegated subnet occupied exclusively by the database.')
param n8nDatabaseSubnetAddressSpace string

param provisionServicesVM bool
param servicesVmSubnetName string
@description('Address space to allocate for the services VM. Note that a subnet of at least /29 is required.')
param servicesVmSubnetAddressSpace string

param provisionNetworkSecurityGroups bool
param containerAppsSubnetNetworkSecurityGroupName string
param privateEndpointsSubnetNetworkSecurityGroupName string

resource virtualNetwork 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: virtualNetworkName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [
        virtualNetworkAddressSpace
      ]
    }
  }
  // VERY IMPORTANT - the subnets property is deliberately excluded so that any subnets
  // that are not managed in the list below are untouched. Adding subnets: [] would result
  // in the existing subnets on the VNet being destroyed.
}

// NETWORK SECURITY GROUPS
// The default rules already allow traffic within the VNet, Azure Load Balancer probes and all outbound
// traffic, which is everything else the Container Apps environment needs.
resource containerAppsSubnetNetworkSecurityGroup 'Microsoft.Network/networkSecurityGroups@2023-11-01' = if (provisionNetworkSecurityGroups) {
  name: containerAppsSubnetNetworkSecurityGroupName
  location: location
  properties: {
    securityRules: [
      {
        // Client ingress, per https://learn.microsoft.com/en-us/azure/container-apps/firewall-integration.
        // 31080 and 31443 are the ports the environment's edge proxy listens on behind its load balancer.
        // Microsoft lists the subnet and, for Consumption-only environments, the environment's static IP as
        // destinations; '*' covers both without needing the static IP before the environment exists.
        name: 'AllowContainerAppsIngress'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRanges: ['80', '443', '31080', '31443']
        }
      }
    ]
  }
}

resource privateEndpointsSubnetNetworkSecurityGroup 'Microsoft.Network/networkSecurityGroups@2023-11-01' = if (provisionNetworkSecurityGroups) {
  name: privateEndpointsSubnetNetworkSecurityGroupName
  location: location
  properties: {
    securityRules: []
  }
}

// SUBNETS
// Each subnet must wait for the previous one to be created, otherwise simultaneous operations will try to update the VNet and fail - hence the dependsOn properties

resource containerAppsSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-11-01' = {
  name: containerAppsSubnetName
  parent: virtualNetwork
  properties: {
    addressPrefix: containerAppsSubnetAddressSpace
    delegations: (containerAppsEnvironmentUseWorkloadProfiles) ? [
      {
        name: 'Microsoft.App/environments'
        properties: {
          serviceName: 'Microsoft.App/environments'
        }
      }
    ] : []
    natGateway: containerAppsEnvironmentUseWorkloadProfiles ? {
      id: natGateway!.outputs.natGatewayId 
    }: null
    networkSecurityGroup: provisionNetworkSecurityGroups ? {
      id: containerAppsSubnetNetworkSecurityGroup.id
    } : null
    serviceEndpoints: [
      {
        service: 'Microsoft.Storage'
      }
      {
        service: 'Microsoft.KeyVault'
      }
    ]
  }
}

resource privateEndpointsSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-11-01' = {
  name: privateEndpointsSubnetName
  parent: virtualNetwork
  dependsOn: [containerAppsSubnet]
  properties: {
    addressPrefix: privateEndpointsSubnetAddressSpace
    networkSecurityGroup: provisionNetworkSecurityGroups ? {
      id: privateEndpointsSubnetNetworkSecurityGroup.id
    } : null
  }
}

resource n8nDatabaseSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-11-01' = if (provisionN8N) {
  name: n8nDatabaseSubnetName
  parent: virtualNetwork
  dependsOn: [privateEndpointsSubnet]
  properties: {
    addressPrefix: n8nDatabaseSubnetAddressSpace
    delegations: [
      {
        name: 'Microsoft.DBforPostgreSQL/flexibleServers'
        properties: {
          serviceName: 'Microsoft.DBforPostgreSQL/flexibleServers'
        }
      }
    ]
  }
}

resource servicesVmSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-11-01' = if (provisionServicesVM) {
  name: servicesVmSubnetName
  parent: virtualNetwork
  dependsOn: [privateEndpointsSubnet]
  properties: {
    addressPrefix: servicesVmSubnetAddressSpace
  }
}

// NAT Gateway - required when using Container Apps workload profiles to get a single static outbound IP
module natGateway './nat-gateway.bicep' = if (containerAppsEnvironmentUseWorkloadProfiles) {
  name: 'nat-gateway'
  params: {
    location: location
    name: containerAppsSubnetNatGatewayName
    publicIpName: containerAppsSubnetNatGatewayPublicIpName
  }
}
