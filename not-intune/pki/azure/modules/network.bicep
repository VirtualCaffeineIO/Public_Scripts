// A network for a test forest. With an existing domain this is not deployed: the machines go
// into a subnet that already reaches the domain.
param location string
param networkPrefix string
param dnsServer string
param deployBastion bool

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  // The default rules are what is wanted: traffic inside the network, nothing from the internet.
  name: 'nsg-pki-test'
  location: location
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-pki-test'
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [
        networkPrefix
      ]
    }
    dhcpOptions: {
      dnsServers: [
        dnsServer
      ]
    }
    subnets: [
      {
        name: 'servers'
        properties: {
          addressPrefix: networkPrefix
          defaultOutboundAccess: true
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
    ]
  }
}

resource bastion 'Microsoft.Network/bastionHosts@2024-05-01' = if (deployBastion) {
  name: 'bas-pki-test'
  location: location
  sku: {
    name: 'Developer'
  }
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
  }
}

output subnetId string = vnet.properties.subnets[0].id
