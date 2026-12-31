// The Azure side of the PKI rollout: machines, disks and networks. Deploy-PkiAzure.ps1
// deploys it, after creating the two resource groups. Nothing here installs a role.
//
// The root gets its own resource group, so access to it can be granted separately, and its
// own virtual network that is joined to nothing.
targetScope = 'subscription'

param location string

@description('Holds everything except the root. Must exist.')
param resourceGroupName string

@description('Holds the root and nothing else. Must exist.')
param rootResourceGroupName string

@description('A size with no local temporary disk. On a size that has one, Windows gives it the letter D.')
param vmSize string

param imageSku string

@description('Size of the data disk on every server but a new domain controller.')
param dataDiskGB int

@description('Premium_LRS or StandardSSD_LRS.')
param diskType string

param rootName string
param issuingName string
param issuingAddress string

@description('One entry for each web server: name and address.')
param webServers { name: string, address: string }[]

@description('Local administrator name on every machine except a new domain controller.')
param localAdminName string

@secure()
@description('One random password for each machine, by machine name. Not kept anywhere.')
param localPasswords object

@description('Existing domain: a subnet that reaches a domain controller and resolves the domain. Empty with newForest.')
param subnetId string = ''

@description('DNS servers for the machines in that subnet. Empty means the virtual network already has the right ones.')
param dnsServers string[] = []

@description('Creates a virtual network and a server to become the first domain controller of a test forest.')
param newForest bool = false
param domainControllerName string = ''
param domainControllerAddress string = ''
param networkPrefix string = ''
param domainAdminName string = ''
@secure()
param domainAdminPassword string = ''

@description('Free shared Bastion for the test network. Not offered in every region.')
param deployBastion bool = false

module network 'modules/network.bicep' = if (newForest) {
  name: 'pki-network'
  scope: resourceGroup(resourceGroupName)
  params: {
    location: location
    networkPrefix: networkPrefix
    dnsServer: domainControllerAddress
    deployBastion: deployBastion
  }
}

var memberSubnetId = newForest ? network!.outputs.subnetId : subnetId

module root 'modules/root.bicep' = {
  name: 'pki-root'
  scope: resourceGroup(rootResourceGroupName)
  params: {
    location: location
    name: rootName
    vmSize: vmSize
    imageSku: imageSku
    dataDiskGB: dataDiskGB
    diskType: diskType
    adminName: localAdminName
    adminPassword: localPasswords[rootName]
  }
}

module domainController 'modules/vm.bicep' = if (newForest) {
  name: 'pki-dc'
  scope: resourceGroup(resourceGroupName)
  params: {
    location: location
    name: domainControllerName
    address: domainControllerAddress
    subnetId: memberSubnetId
    vmSize: vmSize
    imageSku: imageSku
    dataDiskGB: dataDiskGB
    diskType: diskType
    adminName: domainAdminName
    adminPassword: domainAdminPassword
    dataDisk: false
    // Microsoft advises against write caching under the directory database.
    osDiskCaching: 'None'
  }
}

module issuing 'modules/vm.bicep' = {
  name: 'pki-issuing'
  scope: resourceGroup(resourceGroupName)
  params: {
    location: location
    name: issuingName
    address: issuingAddress
    subnetId: memberSubnetId
    dnsServers: dnsServers
    vmSize: vmSize
    imageSku: imageSku
    dataDiskGB: dataDiskGB
    diskType: diskType
    adminName: localAdminName
    adminPassword: localPasswords[issuingName]
  }
}

module webSet 'modules/webset.bicep' = {
  name: 'pki-webset'
  scope: resourceGroup(resourceGroupName)
  params: {
    location: location
  }
}

module web 'modules/vm.bicep' = [
  for server in webServers: {
    name: 'pki-web-${server.name}'
    scope: resourceGroup(resourceGroupName)
    params: {
      location: location
      name: server.name
      address: server.address
      subnetId: memberSubnetId
      dnsServers: dnsServers
      vmSize: vmSize
      imageSku: imageSku
      dataDiskGB: dataDiskGB
      diskType: diskType
      adminName: localAdminName
      adminPassword: localPasswords[server.name]
      availabilitySetId: webSet.outputs.id
    }
  }
]
