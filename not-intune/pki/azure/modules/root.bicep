// The root, alone. Its network is joined to nothing, accepts nothing, and can reach Azure's
// own addresses on port 443 only. Microsoft lists that port as a requirement of Run Command,
// which is the only way in to this machine.
param location string
param name string
param vmSize string
param imageSku string
param adminName string
@secure()
param adminPassword string
param dataDiskGB int
param diskType string

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${name}'
  location: location
  properties: {
    securityRules: [
      {
        name: 'DenyAllInbound'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
      {
        name: 'AllowRunCommandOutbound'
        properties: {
          priority: 100
          direction: 'Outbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: 'AzureCloud'
          destinationPortRange: '443'
        }
      }
      {
        name: 'DenyAllOutbound'
        properties: {
          priority: 200
          direction: 'Outbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-${name}-isolated'
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [
        '192.168.255.0/28'
      ]
    }
    subnets: [
      {
        name: 'root'
        properties: {
          addressPrefix: '192.168.255.0/28'
          // Said out loud, because newer API versions turn it off and Run Command would stop
          // answering. The rules above limit what it can be used for.
          defaultOutboundAccess: true
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
    ]
  }
}

module vm 'vm.bicep' = {
  name: 'pki-root-vm'
  params: {
    location: location
    name: name
    vmSize: vmSize
    imageSku: imageSku
    subnetId: vnet.properties.subnets[0].id
    adminName: adminName
    adminPassword: adminPassword
    dataDiskGB: dataDiskGB
    diskType: diskType
    blockDiskExport: true
  }
}
