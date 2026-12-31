// One Windows Server machine with no public address.
param location string
param name string
param vmSize string
param imageSku string
param subnetId string
param adminName string
@secure()
param adminPassword string

@description('Empty for an address from the subnet.')
param address string = ''

@description('Empty to use what the virtual network says.')
param dnsServers string[] = []
param availabilitySetId string = ''
param dataDisk bool = true
param dataDiskGB int = 32
param diskType string = 'Premium_LRS'
param osDiskCaching 'None' | 'ReadOnly' | 'ReadWrite' = 'ReadWrite'

@description('Blocks export of the data disk. The system disk is created with the machine, so Deploy-PkiAzure.ps1 sets the same thing on it afterwards.')
param blockDiskExport bool = false

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: 'nic-${name}'
  location: location
  properties: {
    dnsSettings: {
      dnsServers: dnsServers
    }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: subnetId
          }
          privateIPAllocationMethod: empty(address) ? 'Dynamic' : 'Static'
          privateIPAddress: empty(address) ? null : address
        }
      }
    ]
  }
}

resource disk 'Microsoft.Compute/disks@2024-03-02' = if (dataDisk) {
  name: 'disk-${name}-data'
  location: location
  sku: {
    name: diskType
  }
  properties: {
    creationData: {
      createOption: 'Empty'
    }
    diskSizeGB: dataDiskGB
    networkAccessPolicy: blockDiskExport ? 'DenyAll' : 'AllowAll'
    publicNetworkAccess: blockDiskExport ? 'Disabled' : 'Enabled'
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: name
  location: location
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    availabilitySet: empty(availabilitySetId)
      ? null
      : {
          id: availabilitySetId
        }
    osProfile: {
      computerName: name
      adminUsername: adminName
      adminPassword: adminPassword
      windowsConfiguration: {
        provisionVMAgent: true
        enableAutomaticUpdates: true
      }
    }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftWindowsServer'
        offer: 'WindowsServer'
        sku: imageSku
        version: 'latest'
      }
      osDisk: {
        name: 'disk-${name}-os'
        createOption: 'FromImage'
        caching: osDiskCaching
        managedDisk: {
          storageAccountType: diskType
        }
      }
      // No caching: the CA database is a transactional store, like the directory's.
      dataDisks: dataDisk
        ? [
            {
              lun: 0
              createOption: 'Attach'
              caching: 'None'
              managedDisk: {
                id: disk.id
              }
            }
          ]
        : []
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
        }
      ]
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
  }
}

output id string = vm.id
