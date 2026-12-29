// Keeps the two web servers on different hardware. Two servers in one rack is one server.
param location string

resource webSet 'Microsoft.Compute/availabilitySets@2024-07-01' = {
  name: 'avail-pki-web'
  location: location
  sku: {
    name: 'Aligned'
  }
  properties: {
    platformFaultDomainCount: 2
    platformUpdateDomainCount: 5
  }
}

output id string = webSet.id
