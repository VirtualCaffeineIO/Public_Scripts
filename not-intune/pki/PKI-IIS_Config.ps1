<#
.SYNOPSIS
    Prepares one web server to serve CRL and AIA files over HTTP for a private PKI.

.DESCRIPTION
    Follows [P 3.1] Build Sheet: Redundant CRL and AIA Web Servers on virtualcaffeine.io,
    steps 2 to 5. Run it on each web server. Two servers behind one DNS name is the design:
    the name is what gets written into every certificate, the servers are replaceable.

    It creates the folder and share the issuing CA publishes into, installs IIS, publishes
    the folder as the /pki virtual directory, makes anonymous requests run as the application
    pool identity, and allows double escaping so delta CRL file names containing a plus sign
    are served.

    It does not create the DNS record for the shared name and does not copy the root's
    certificate and CRL into the folder. Both are in [P 3.1], steps 1 and 6.

    Safe to run again: every step checks for what it would create.

    Not tested on a live server since the 2026-12-28 rewrite. Run it in a lab first.

.PARAMETER IssuingCAComputer
    Computer name of the issuing CA, without the dollar sign. Its machine account is the only
    non-admin identity that gets write access.

.PARAMETER PhysicalPath
    Folder that holds the published files. Default D:\PKI.

.EXAMPLE
    .\PKI-IIS_Config.ps1 -IssuingCAComputer SUBCA
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9\-]{1,15}$')]
    [string]$IssuingCAComputer,

    [string]$PhysicalPath = 'D:\PKI',

    [string]$ShareName = 'PKI',

    [string]$SiteName = 'Default Web Site',

    [string]$VirtualDirectory = 'pki'
)

$ErrorActionPreference = 'Stop'

$computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not $computerSystem.PartOfDomain) {
    throw 'This server is not domain joined. The issuing CA writes here with its machine account, which needs a domain.'
}

# NetBIOS domain name, which is what account names in permissions use.
$netbiosDomain   = (Get-CimInstance -ClassName Win32_NTDomain | Where-Object { $_.DnsForestName } | Select-Object -First 1).DomainName
if (-not $netbiosDomain) { $netbiosDomain = $computerSystem.Domain }
$domainAdmins    = "$netbiosDomain\Domain Admins"
$issuingCAAccount = "$netbiosDomain\$IssuingCAComputer`$"
$appPoolIdentity = 'IIS AppPool\DefaultAppPool'

$root = [System.IO.Path]::GetPathRoot($PhysicalPath)
if (-not (Test-Path $root)) {
    throw "$root does not exist. Pass -PhysicalPath on a volume this server has."
}

function Invoke-Icacls {
    & icacls.exe @args | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls $($args -join ' ') failed with exit code $LASTEXITCODE."
    }
}

Write-Host "Domain:             $netbiosDomain"
Write-Host "Issuing CA account: $issuingCAAccount"
Write-Host "Folder:             $PhysicalPath"

# Step 2. Folder and share. The issuing CA's machine account gets Modify so it can publish
# its CRL here directly. Nobody else outside Domain Admins can write.
New-Item -ItemType Directory -Path $PhysicalPath -Force | Out-Null

if (-not (Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue)) {
    New-SmbShare -Name $ShareName -Path $PhysicalPath `
        -Description 'PKI CRL and Certificate Distribution' `
        -FullAccess $domainAdmins, $issuingCAAccount | Out-Null
    Write-Host "Share \\$env:COMPUTERNAME\$ShareName created."
} else {
    Write-Host "Share $ShareName already exists. Left as it is."
}

Invoke-Icacls $PhysicalPath /grant "${issuingCAAccount}:(OI)(CI)(M)"

# Step 3. IIS, then read access for the worker process. The application pool identity
# does not exist until the role is installed, so the order matters.
Install-WindowsFeature -Name Web-Server -IncludeManagementTools | Out-Null
Import-Module WebAdministration

Invoke-Icacls $PhysicalPath /grant "${appPoolIdentity}:(OI)(CI)(RX)"

if (-not (Get-WebVirtualDirectory -Site $SiteName -Name $VirtualDirectory -ErrorAction SilentlyContinue)) {
    New-WebVirtualDirectory -Site $SiteName -Name $VirtualDirectory -PhysicalPath $PhysicalPath | Out-Null
    Write-Host "Virtual directory /$VirtualDirectory created."
} else {
    Write-Host "Virtual directory /$VirtualDirectory already exists. Left as it is."
}

# Directory browsing lets an operator see at a glance which files a server is holding.
# The files are public by design: every certificate points at them.
Set-WebConfigurationProperty -Filter /system.webServer/directoryBrowse `
    -Name enabled -Value $true -PSPath "IIS:\Sites\$SiteName\$VirtualDirectory"

# Step 4. Anonymous requests run as the application pool identity. An empty user name is
# how IIS spells that. Left on the default IUSR account, the read permission above is
# granted to the wrong identity and every request returns 401.
Set-WebConfigurationProperty `
    -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
    -Name userName -Value '' `
    -PSPath 'IIS:\' -Location "$SiteName/$VirtualDirectory"

# Step 5. Double escaping. A delta CRL file name contains a plus sign, which request
# filtering rejects by default with 404.11.
Set-WebConfigurationProperty -Filter /system.webServer/security/requestFiltering `
    -Name allowDoubleEscaping -Value $true -PSPath 'IIS:\'

Restart-Service W3SVC

# Report what is actually set, read back from the server.
$anonymousUser  = (Get-WebConfigurationProperty `
    -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
    -Name userName -PSPath 'IIS:\' -Location "$SiteName/$VirtualDirectory").Value
$doubleEscaping = (Get-WebConfigurationProperty -Filter /system.webServer/security/requestFiltering `
    -Name allowDoubleEscaping -PSPath 'IIS:\').Value

Write-Host ''
Write-Host "Web server $env:COMPUTERNAME is ready." -ForegroundColor Green
Write-Host "Anonymous user name: '$anonymousUser' (empty means the application pool identity)"
Write-Host "Double escaping:     $doubleEscaping"
Get-SmbShareAccess -Name $ShareName | Select-Object AccountName, AccessRight
& icacls.exe $PhysicalPath

try {
    $status = (Invoke-WebRequest -Uri "http://localhost/$VirtualDirectory/" -UseBasicParsing).StatusCode
    Write-Host "http://localhost/$VirtualDirectory/ returned $status"
} catch {
    Write-Warning "http://localhost/$VirtualDirectory/ did not answer: $($_.Exception.Message)"
}

Write-Host ''
Write-Host 'Next, by hand:'
Write-Host '  1. Run this script on the second web server.'
Write-Host '  2. Create the DNS record for the shared name, pointing at both servers or at the load balancer.'
Write-Host "  3. Copy the root certificate and root CRL into $PhysicalPath on both servers."
