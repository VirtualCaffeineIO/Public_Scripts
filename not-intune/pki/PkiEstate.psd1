# Estate values for the PKI build. Every phase script reads this one file.
#
# The values below are the worked example from the On-Prem PKI series on
# virtualcaffeine.io. Replace them with your own before the first phase runs.
# Common names, key length, hash, PkiHost and the validity of the root are
# permanent: changing them later means rebuilding the hierarchy.
#
# Start-PkiSetup.ps1 asks for all of it and writes a filled-in copy of this file.
#
# Check your edits at any time, on any machine:
#   .\Test-PkiEstate.ps1 -Phase Config
@{
    SchemaVersion = '1.0'

    Organisation  = @{
        # Private enterprise arc for the internal-use policy. This one is a Microsoft
        # sample. A number of your own is free from IANA.
        PolicyOid    = '1.2.3.4.1455.67.89.5'
        PolicyNotice = 'CatSnackJack Certificate Authority - Internal Use Only'
    }

    Directory     = @{
        # The domain the issuing CA and the web servers are joined to.
        DnsName       = 'catsnackjack.com'
        NetBiosName   = 'catsnackjack'
        # The forest root. The offline root is given this because it cannot look it up.
        ForestRootDN  = 'DC=catsnackjack,DC=com'
        # Must already exist. The enrolment groups are created here.
        GroupPath     = 'OU=Groups,DC=catsnackjack,DC=com'
        # Where the two group policy objects are linked.
        GpoLinkTarget = 'DC=catsnackjack,DC=com'
    }

    Crypto        = @{
        # RSA, or ML-DSA for a separate hierarchy beside the RSA one, for testing. ML-DSA resists
        # quantum computers and needs Windows Server 2025 on both authorities. Older clients
        # cannot check its certificates at all. A CA cannot be switched from one to the other.
        # With ML-DSA every template below needs KeyUsage Signature, and none may have Autoenroll.
        KeyType   = 'RSA'
        # The next three are for RSA. ML-DSA uses ML-DSA:87 on the root and ML-DSA:65 below it.
        KeyLength = 4096
        # SHA384 if you work under CNSA 1.0. Use the same value on both authorities.
        Hash      = 'SHA256'
        Provider  = 'RSA#Microsoft Software Key Storage Provider'
    }

    RootCA        = @{
        ComputerName    = 'ROOTCA'
        CommonName      = 'CatSnackJack Root CA'
        Folder          = 'D:\RootCA'
        ValidityYears   = 25
        # One appointment a year, with six weeks of margin.
        CrlPeriodWeeks  = 52
        CrlOverlapWeeks = 6
    }

    IssuingCA     = @{
        ComputerName     = 'SUBCA'
        CommonName       = 'CatSnackJack Issuing CA'
        Folder           = 'D:\PKI'
        # Granted by the root. Nothing on the issuing CA itself can set this.
        ValidityYears    = 5
        # Ceiling on everything the issuing CA signs.
        MaxIssuedYears   = 1
        CrlPeriodWeeks   = 1
        CrlOverlapDays   = 3
    }

    Web           = @{
        # The name written into every certificate. Not adjustable after the root is built.
        PkiHost          = 'pki.catsnackjack.com'
        VirtualDirectory = 'pki'
        SiteName         = 'Default Web Site'
        Folder           = 'D:\PKI'
        ShareName        = 'PKI'
        Servers          = @(
            @{ Name = 'PKI-WEB01'; Address = '10.10.10.51' }
            @{ Name = 'PKI-WEB02'; Address = '10.10.10.52' }
        )
    }

    Dns           = @{
        Zone                = 'catsnackjack.com'
        Record              = 'pki'
        # LoadBalancer: one record to the virtual address.
        # RoundRobin:   one record per web server. Not high availability.
        Mode                = 'RoundRobin'
        LoadBalancerAddress = '10.10.10.50'
        TtlSeconds          = 300
    }

    Transfer      = @{
        # The hypervisor shared folder or removable media, as each machine sees it.
        # Moving it between machines is done by a person.
        RootExport = 'E:\RootExport'
        SubExport  = 'E:\SubExport'
    }

    Backup        = @{
        LocalFolder = 'C:\CA-Backup'
        # Independent of the issuing CA and of its hypervisor. Must already exist.
        Share       = '\\backup-target\pki$'
    }

    GroupPolicy   = @{
        TrustName      = 'PKI - Root and Issuing CA Trust'
        AutoEnrollName = 'PKI - Certificate Autoenrollment'
    }

    # Only used by azure\Deploy-PkiAzure.ps1. Leave SubscriptionId empty if you build by hand.
    Azure         = @{
        SubscriptionId    = ''
        # Create: the script makes the servers. Existing: they are there already, under the
        # computer names above, the root alone in RootResourceGroup and the rest in ResourceGroup.
        Servers           = 'Create'
        # Azure region, for example 'westus2'. Empty: a test forest asks for it at the start, and
        # an existing domain uses the region of its virtual network.
        Location          = ''
        ResourceGroup     = 'rg-pki'
        # The root alone. Whoever has rights here can reach the root's key.
        RootResourceGroup = 'rg-pki-root'
        # A size with no temporary disk, so that D: is free. An s size with no d in it.
        # If your subscription cannot have it in the region, a similar one is proposed.
        VmSize            = 'Standard_D2s_v5'
        ImageSku          = '2025-datacenter-g2'
        # Every server but a new domain controller gets a data disk of this size.
        DataDiskGB        = 32
        # Premium_LRS or StandardSSD_LRS, for every disk.
        DiskType          = 'Premium_LRS'
        # First administrator of the new servers. The passwords are random and not kept.
        LocalAdminName    = 'pkiadmin'
        IssuingAddress    = '10.10.10.20'

        # Existing domain: the resource ID of a subnet that reaches a domain controller, in the
        # subscription and region above. With a domain controller in Azure, use a subnet of
        # its virtual network or of one peered to it. The addresses here and in Web.Servers
        # must belong to the subnet and be free.
        SubnetId          = ''
        # The domain controllers' addresses, for example '10.10.10.4'. Only needed when the
        # virtual network itself does not already use them for DNS.
        DnsServers        = @()
        # True only when the network uses Azure DNS and an Azure DNS Private Resolver forwards the
        # name of the domain to it. Azure DNS by itself does not know the domain.
        AzureDns          = $false
        # Organisational unit for the three servers. Empty means the default container.
        ServerOU          = ''
        # Where the DNS record is made. Nearest is the domain controller the issuing CA uses,
        # PDC is the PDC emulator, or give a server name. None means someone else makes the
        # record before this runs.
        DnsServer         = 'Nearest'

        # Only used with -NewTestForest.
        TestForest        = @{
            ComputerName  = 'DC01'
            Address       = '10.10.10.10'
            NetworkPrefix = '10.10.10.0/24'
            # Free shared Bastion, for signing in to the servers. Left out in a region that does
            # not have it, such as West US 2.
            Bastion       = $true
        }
    }

    # The five templates from [P 5.1]. Each one starts as a copy of a built-in template, named
    # in Base, and takes the settings here. The same settings are checked before a template is
    # created, before a JSON file is imported, and again in the verify phase.
    # Purposes are object identifiers: 1.3.6.1.5.5.7.3.1 server authentication,
    # 1.3.6.1.5.5.7.3.2 client authentication, 1.3.6.1.4.1.311.20.2.2 smart card logon,
    # 1.3.6.1.5.2.3.5 KDC authentication.
    # Accounts take the domain prefix from Directory.NetBiosName unless they already
    # have one. A SID is accepted. S-1-5-9 is Enterprise Domain Controllers.
    # The issuing CA's computer account gets Read on every template automatically.
    Templates     = @(
        @{
            Name               = 'CSJComputerAuthentication'
            Base               = 'Workstation'
            Purposes           = @('1.3.6.1.5.5.7.3.2')
            KeyUsage           = 'SignatureAndEncryption'
            PublishToDirectory = $true
            SubjectSupplied    = $false
            Exportable         = $false
            ManagerApproval    = $false
            Rights             = @(@{ Account = 'Domain Computers'; Rights = @('Read', 'Enroll', 'Autoenroll') })
        }
        @{
            Name               = 'CSJUserAuthentication'
            Base               = 'User'
            Purposes           = @('1.3.6.1.5.5.7.3.2')
            KeyUsage           = 'Signature'
            PublishToDirectory = $true
            SubjectSupplied    = $false
            Exportable         = $false
            ManagerApproval    = $false
            Rights             = @(@{ Account = 'Domain Users'; Rights = @('Read', 'Enroll', 'Autoenroll') })
        }
        @{
            Name               = 'CSJDomainController'
            Base               = 'KerberosAuthentication'
            Purposes           = @('1.3.6.1.5.5.7.3.2', '1.3.6.1.5.5.7.3.1', '1.3.6.1.4.1.311.20.2.2', '1.3.6.1.5.2.3.5')
            KeyUsage           = 'SignatureAndEncryption'
            PublishToDirectory = $true
            SubjectSupplied    = $false
            Exportable         = $false
            ManagerApproval    = $false
            Rights             = @(
                @{ Account = 'Domain Controllers'; Rights = @('Read', 'Enroll', 'Autoenroll') }
                @{ Account = 'S-1-5-9'; Rights = @('Read', 'Enroll', 'Autoenroll') }
            )
        }
        @{
            Name               = 'CSJWebServer'
            Base               = 'WebServer'
            Purposes           = @('1.3.6.1.5.5.7.3.1')
            KeyUsage           = 'SignatureAndEncryption'
            PublishToDirectory = $false
            SubjectSupplied    = $true
            Exportable         = $false
            ManagerApproval    = $false
            EnrollGroup        = 'GRP-PKI-WebServer-Enroll'
            GroupDescription   = 'Members may enrol CSJWebServer certificates. Add computer accounts, not users.'
            Rights             = @(@{ Account = 'GRP-PKI-WebServer-Enroll'; Rights = @('Read', 'Enroll') })
        }
        @{
            Name               = 'CSJWebServerShared'
            Base               = 'WebServer'
            Purposes           = @('1.3.6.1.5.5.7.3.1')
            KeyUsage           = 'SignatureAndEncryption'
            PublishToDirectory = $false
            SubjectSupplied    = $true
            Exportable         = $true
            ManagerApproval    = $true
            EnrollGroup        = 'GRP-PKI-WebServerShared-Enroll'
            GroupDescription   = 'Members may enrol CSJWebServerShared certificates, whose private keys are exportable.'
            Rights             = @(@{ Account = 'GRP-PKI-WebServerShared-Enroll'; Rights = @('Read', 'Enroll') })
        }
    )
}
