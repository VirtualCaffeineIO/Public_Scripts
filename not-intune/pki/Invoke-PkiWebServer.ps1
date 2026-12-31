<#
.SYNOPSIS
    Phase 2. Builds the web servers that serve CRL and AIA files over HTTP.

.DESCRIPTION
    Follows [P 3.1] Build Sheet: Redundant CRL and AIA Web Servers on virtualcaffeine.io.
    Values come from PkiEstate.psd1. Three steps, on different machines:

      -Step Dns        Where the DNS Server module is, normally a domain controller.
                       Sheet step 1.
      -Step Server     On each web server. Sheet steps 2 to 5.
      -Step RootFiles  On a machine that sees the transfer folder and both shares.
                       Sheet step 6. Run it after both servers are built.

    Two servers behind one DNS name is the design: the name is what gets written into every
    certificate, the servers are replaceable.

    Safe to run again: every step checks for what it would create.

    README.md says what has run for real and what has not. Run it in a lab first.

.PARAMETER Step
    Dns, Server or RootFiles.

.PARAMETER DnsServer
    -Step Dns only. The DNS server to change, from a machine with the DNS Server tools. PDC
    finds the domain's PDC emulator, Nearest the domain controller this machine uses.
    Without this, the step changes the machine it runs on.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.EXAMPLE
    .\Invoke-PkiWebServer.ps1 -Step Server -WhatIf

.EXAMPLE
    .\Invoke-PkiWebServer.ps1 -Step Server
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Dns', 'Server', 'RootFiles')]
    [string]$Step,

    [string]$DnsServer,

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')

$estate = Import-PkiEstate -Path $ConfigPath
$web    = $estate.Web

function Set-PkiDnsRecord {
    $dns = $estate.Dns
    $addresses = @($web.Servers | ForEach-Object { $_.Address })
    if ($dns.Mode -eq 'LoadBalancer') { $addresses = @($dns.LoadBalancerAddress) }
    $on = @{}
    if ($DnsServer -in 'PDC', 'Nearest' -and -not $WhatIfPreference) { $on.ComputerName = (Get-PkiDomainController -Which $DnsServer).Name }
    elseif ($DnsServer) { $on.ComputerName = $DnsServer }

    Invoke-PkiStep "[P 3.1] Step 1. Create $($web.PkiHost) ($($dns.Mode))" {
        # Fails here, usefully, when this server does not hold the zone.
        Get-DnsServerZone -Name $dns.Zone @on | Out-Null
        $existing = @(Get-DnsServerResourceRecord -ZoneName $dns.Zone -Name $dns.Record -RRType A -ErrorAction SilentlyContinue @on |
                ForEach-Object { "$($_.RecordData.IPv4Address)" })
        foreach ($address in $addresses) {
            if ($existing -contains $address) { Write-Host "$($web.PkiHost) already points at $address."; continue }
            Add-DnsServerResourceRecordA @on -ZoneName $dns.Zone -Name $dns.Record -IPv4Address $address `
                -TimeToLive ([TimeSpan]::FromSeconds($dns.TtlSeconds))
            Write-Host "$($web.PkiHost) now points at $address."
        }
        $extra = @($existing | Where-Object { $_ -notin $addresses })
        if ($extra) { Write-Warning "$($web.PkiHost) also points at $($extra -join ', '). Not removed." }
        # Not fatal: this machine may ask a server the record has not replicated to yet.
        Resolve-DnsName $web.PkiHost -ErrorAction SilentlyContinue | Out-Host
    }
}

function Install-PkiWebServer {
    # The issuing CA's machine account is the only identity outside Domain Admins that writes.
    $netbios          = $estate.Directory.NetBiosName
    $domainAdmins     = "$netbios\Domain Admins"
    $issuingCAAccount = "$netbios\$($estate.IssuingCA.ComputerName)`$"
    $appPoolIdentity  = 'IIS AppPool\DefaultAppPool'
    $site             = $web.SiteName
    $virtual          = $web.VirtualDirectory

    if (-not $WhatIfPreference -and -not (Test-Path "$(Split-Path $web.Folder -Qualifier)\")) {
        throw "The volume for $($web.Folder) does not exist on this server."
    }

    Invoke-PkiStep '[P 3.1] Step 2. Create the folder and share' {
        New-Item -ItemType Directory -Path $web.Folder -Force | Out-Null
        if (-not (Get-SmbShare -Name $web.ShareName -ErrorAction SilentlyContinue)) {
            New-SmbShare -Name $web.ShareName -Path $web.Folder `
                -Description 'PKI CRL and Certificate Distribution' `
                -FullAccess $domainAdmins, $issuingCAAccount | Out-Null
            Write-Host "Share \\$env:COMPUTERNAME\$($web.ShareName) created."
        } else {
            Write-Host "Share $($web.ShareName) already exists. Left as it is."
        }
        Invoke-PkiNative -Command 'icacls.exe' -Arguments $web.Folder, '/grant', "${issuingCAAccount}:(OI)(CI)(M)"
        Get-SmbShareAccess -Name $web.ShareName | Select-Object AccountName, AccessRight | Out-Host
    }

    # The application pool identity does not exist until the role is installed, so the grant
    # comes after it.
    Invoke-PkiStep '[P 3.1] Step 3. Install IIS, grant the worker process, publish the virtual directory' {
        Install-WindowsFeature -Name Web-Server -IncludeManagementTools | Out-Host
        Import-Module WebAdministration
        Invoke-PkiNative -Command 'icacls.exe' -Arguments $web.Folder, '/grant', "${appPoolIdentity}:(OI)(CI)(RX)"
        if (-not (Get-WebVirtualDirectory -Site $site -Name $virtual -ErrorAction SilentlyContinue)) {
            New-WebVirtualDirectory -Site $site -Name $virtual -PhysicalPath $web.Folder | Out-Null
            Write-Host "Virtual directory /$virtual created."
        } else {
            Write-Host "Virtual directory /$virtual already exists. Left as it is."
        }
        # Directory browsing lets an operator see at a glance which files a server is holding.
        # The files are public by design: every certificate points at them.
        Set-WebConfigurationProperty -Filter /system.webServer/directoryBrowse `
            -Name enabled -Value $true -PSPath "IIS:\Sites\$site\$virtual"
    }

    # An empty user name is how IIS spells the application pool identity. Left on the default
    # IUSR account, the read permission above belongs to the wrong identity and every request
    # is refused.
    Invoke-PkiStep '[P 3.1] Step 4. Point anonymous access at the application pool' {
        Set-WebConfigurationProperty `
            -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
            -Name userName -Value '' `
            -PSPath 'IIS:\' -Location "$site/$virtual"
    }

    # A delta CRL file name contains a plus sign, which request filtering rejects with 404.11.
    Invoke-PkiStep '[P 3.1] Step 5. Allow double escaping' {
        Set-WebConfigurationProperty -Filter /system.webServer/security/requestFiltering `
            -Name allowDoubleEscaping -Value $true -PSPath 'IIS:\'
        Restart-Service W3SVC

        # Read back from the server, not repeated from above.
        $anonymousUser  = (Get-WebConfigurationProperty `
                -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
                -Name userName -PSPath 'IIS:\' -Location "$site/$virtual").Value
        $doubleEscaping = (Get-WebConfigurationProperty -Filter /system.webServer/security/requestFiltering `
                -Name allowDoubleEscaping -PSPath 'IIS:\').Value
        Write-Host "Anonymous user name: '$anonymousUser' (empty means the application pool identity)"
        Write-Host "Double escaping:     $doubleEscaping"
        Invoke-PkiNative -Command 'icacls.exe' -Arguments $web.Folder
        try {
            $status = (Invoke-WebRequest -Uri "http://localhost/$virtual/" -UseBasicParsing).StatusCode
            Write-Host "http://localhost/$virtual/ returned $status"
        } catch {
            Write-Warning "http://localhost/$virtual/ did not answer: $($_.Exception.Message)"
        }
    }
}

function Copy-PkiRootFile {
    Invoke-PkiStep '[P 3.1] Step 6. Place the root files on every web server' {
        $hint  = 'Carry the RootExport folder from the root to this machine first.'
        $files = @(Get-PkiFile -Folder $estate.Transfer.RootExport -Filter '*.crt' -Hint $hint) +
                 @(Get-PkiFile -Folder $estate.Transfer.RootExport -Filter '*.crl' -Hint $hint)
        Copy-PkiFileToWeb -Estate $estate -File $files
    }
}

switch ($Step) {
    'Dns' { Assert-PkiMachine -Estate $estate }
    'Server' {
        Assert-PkiMachine -Estate $estate -Membership Domain
        if (-not $WhatIfPreference -and $env:COMPUTERNAME -notin @($web.Servers | ForEach-Object { $_.Name })) {
            throw "$env:COMPUTERNAME is not one of the web servers in the estate file."
        }
    }
    'RootFiles' { Assert-PkiMachine -Estate $estate -Membership Domain }
}

Start-PkiLog -Name "WebServer-$Step"
try {
    switch ($Step) {
        'Dns' { Set-PkiDnsRecord }
        'Server' { Install-PkiWebServer }
        'RootFiles' { Copy-PkiRootFile }
    }
} finally { Stop-PkiLog }

Write-Host ''
switch ($Step) {
    'Dns' { Write-Host 'Next: -Step Server on each web server.' -ForegroundColor Green }
    'Server' { Write-Host 'Next: the same on the other web server, then -Step RootFiles.' -ForegroundColor Green }
    'RootFiles' { Write-Host 'Next: .\Test-PkiEstate.ps1 -Phase WebServer, from a machine that is not one of the servers.' -ForegroundColor Green }
}
