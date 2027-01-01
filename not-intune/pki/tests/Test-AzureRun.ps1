<#
.SYNOPSIS
    Runs azure/Deploy-PkiAzure.ps1 from start to finish against stand-ins for Azure and Windows.

.DESCRIPTION
    The machines have separate disks here and no shared transfer folder, so a file is only on
    a machine if the script carried it there. Run Command runs the script it is given. The
    pieces, hashes, encryption and phase scripts are the real ones.

    Proves the order, the carry, the resume, and that the root is stopped when something
    fails. Does not prove anything about Azure, Windows or Active Directory.
#>
#Requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The stand-ins are global, because the scripts have to find them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'An invented password for an imaginary domain.')]
[CmdletBinding()]
param([switch]$ShowLog)

$ErrorActionPreference = 'Stop'
$source = Split-Path -Parent $PSScriptRoot
$work   = Join-Path ([IO.Path]::GetTempPath()) "pki-azure-$([guid]::NewGuid().ToString('N'))"
$script:failures = 0
$saved  = @{}
foreach ($name in 'COMPUTERNAME', 'windir', 'SystemDrive', 'ProgramData') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }

$secret = ConvertTo-SecureString 'Lab-Only-Password-1' -AsPlainText -Force
$subnet = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/s'

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { Write-Host "  ok    $Name" } else { $script:failures++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}

function New-Lab {
    # A clean set of machines and a copy of the package on made-up drive letters.
    param([string]$Name)
    . (Join-Path $PSScriptRoot 'support/Stubs.ps1')
    . (Join-Path $PSScriptRoot 'support/AzureStubs.ps1')
    foreach ($letter in 'P', 'Q', 'W', 'S', 'B') { Remove-PSDrive $letter -Force -Scope Global -ErrorAction SilentlyContinue }
    $folder = Join-Path $work $Name
    $kit    = Join-Path $folder 'kit'
    $lab    = Join-Path $folder 'lab'
    New-Item -ItemType Directory -Path $kit, $lab, (Join-Path $folder 'backup/pki$') -Force | Out-Null
    Copy-Item (Join-Path $source '*.ps1'), (Join-Path $source '*.psd1'), (Join-Path $source '*.md'), (Join-Path $source 'azure'), (Join-Path $source 'setup'), (Join-Path $source 'templates') $kit -Recurse
    $file = Join-Path $kit 'PkiEstate.psd1'
    (Get-Content $file -Raw).Replace("'D:\", "'P:\").Replace("'E:\", "'Q:\").Replace("'C:\", "'W:\").
    Replace("SubscriptionId    = ''", "SubscriptionId    = '00000000-0000-0000-0000-000000000001'").Replace("SubnetId          = ''", "SubnetId          = '$subnet'") | Set-Content $file
    $file = Join-Path $kit 'PkiCommon.ps1'
    ((Get-Content $file -Raw) + (Get-Content (Join-Path $PSScriptRoot 'support/Overrides.ps1') -Raw)) | Set-Content $file
    $global:Lab.Root        = $lab
    $global:Lab.OwnTransfer = $true
    [Pki.Logon]::Right = 'Lab-Only-Password-1'
    New-PSDrive -Name S -PSProvider FileSystem -Root $lab -Scope Global | Out-Null
    New-PSDrive -Name B -PSProvider FileSystem -Root (Join-Path $folder 'backup') -Scope Global | Out-Null
    $env:windir      = 'W:\Windows'
    $env:SystemDrive = 'W:'
    # NTAuth is read from the registry of the machine, which is not there.
    $script:Kit = $kit
}

function Invoke-Rollout {
    param([hashtable]$With = @{}, [string]$User = 'catsnackjack\builder')
    $global:Cloud.History.Clear()
    $given = @{ DomainCredential = New-Object pscredential $User, $secret; BackupPassword = $secret; Force = $true }
    foreach ($key in $With.Keys) { $given[$key] = $With[$key] }
    $script:Problem = ''
    # Collected as it is said, so what came before a failure is kept.
    $script:Said = New-Object System.Collections.Generic.List[string]
    try { & (Join-Path $script:Kit 'azure/Deploy-PkiAzure.ps1') @given 6>&1 3>&1 | ForEach-Object { $script:Said.Add("$_") } }
    catch { $script:Problem = $_.Exception.Message; if ($ShowLog) { Write-Host $_.ScriptStackTrace } }
    if ($ShowLog) { if ($script:Problem) { Write-Host "    ! $($script:Problem)" }; $global:Cloud.History | ForEach-Object { Write-Host "      $_" }; $script:Said | ForEach-Object { Write-Host "    | $_" } }
}

function Set-LabValue {
    # Changes one value in the lab's copy of the estate file.
    param([string]$Old, [string]$New)
    $file = Join-Path $script:Kit 'PkiEstate.psd1'
    $text = Get-Content $file -Raw
    if (-not $text.Contains($Old)) { throw "Not in the estate file: $Old" }
    $text.Replace($Old, $New) | Set-Content $file
}

function Find-Event { param([string]$Like) for ($i = 0; $i -lt $global:Cloud.History.Count; $i++) { if ($global:Cloud.History[$i] -like $Like) { return $i } }; -1 }

function Assert-Order {
    param([string]$Name, [string[]]$Expected)
    $at = -1
    foreach ($item in $Expected) {
        $next = -1
        for ($i = $at + 1; $i -lt $global:Cloud.History.Count; $i++) { if ($global:Cloud.History[$i] -like $item) { $next = $i; break } }
        if ($next -lt 0) { Assert-That $Name $false "not found, or out of order: $item"; return }
        $at = $next
    }
    Assert-That $Name $true
}

$build = @(
    'ROOTCA Run Invoke-PkiRoot.ps1 LocalAdmin'
    'ROOTCA Run Test-PkiEstate.ps1 Root LocalAdmin'
    'ROOTCA Send', 'SUBCA Receive'
    'SUBCA Run Invoke-PkiWebServer.ps1 Dns Domain'
    'PKI-WEB01 Run Invoke-PkiWebServer.ps1 Server System'
    'PKI-WEB02 Run Invoke-PkiWebServer.ps1 Server System'
    'SUBCA Run Invoke-PkiWebServer.ps1 RootFiles Domain'
    'SUBCA Run Test-PkiEstate.ps1 WebServer Domain'
    'SUBCA Run Invoke-PkiIssuing.ps1 Request Domain'
    'SUBCA Send', 'ROOTCA Receive'
    'ROOTCA Run Invoke-PkiIssuing.ps1 Sign LocalAdmin'
    'ROOTCA Send', 'SUBCA Receive', 'ROOTCA Send', 'SUBCA Receive'
    'SUBCA Run Invoke-PkiIssuing.ps1 Install Domain'
    'SUBCA Run Invoke-PkiTemplates.ps1 Groups Domain'
)

try {
    Write-Host 'A new test forest'
    New-Lab 'forest'
    Invoke-Rollout @{ NewTestForest = $true } -User 'builder'
    Assert-That 'finishes' (-not $script:Problem) $script:Problem
    Assert-Order 'every phase runs on the right machine, in order' (@('forest catsnackjack.com catsnackjack', 'restart DC01', 'DC01 ForestReady', 'SUBCA Join', 'restart SUBCA', 'SUBCA Run Test-PkiEstate.ps1 Readiness Domain') + $build + @(
            'SUBCA Run Invoke-PkiTemplates.ps1 Create Domain'
            'SUBCA Run Invoke-PkiTemplates.ps1 Publish Domain'
            'SUBCA Run Invoke-PkiTemplates.ps1 AutoEnroll Domain'
            'SUBCA Run Invoke-PkiOperations.ps1 Trust Domain'
            'SUBCA Run Invoke-PkiOperations.ps1 BackupIssuing Domain'
            'ROOTCA Run Invoke-PkiOperations.ps1 BackupRoot LocalAdmin'
            'ROOTCA Run Test-PkiEstate.ps1 Root LocalAdmin'
            'SUBCA Run Test-PkiEstate.ps1 Issuing Domain'
            'SUBCA Run Test-PkiEstate.ps1 Templates Domain'
            'PKI-WEB01 Run Test-PkiEstate.ps1 Client System'
            'SUBCA Run Test-PkiEstate.ps1 Operations Domain'
            'stop ROOTCA', 'disk os DenyAll', 'lock rg-pki-root ReadOnly'
        ))
    Assert-That 'the root ends deallocated' ($global:Cloud.Vm['rg-pki-root/ROOTCA'] -eq 'deallocated')
    Assert-That 'the other machines keep running' (@($global:Cloud.Vm.Values | Where-Object { $_ -eq 'running' }).Count -eq 4)
    Assert-That 'five templates are made and published, with nobody' ($global:Lab.Published.Count -eq 5 -and -not ($script:Said -match 'Certificate Templates console'))
    Assert-That 'the web servers never see the domain account in a task' (-not ($global:Cloud.Logons.Keys | Where-Object { $_ -like 'PKI-WEB* catsnackjack*' }))
    Assert-That 'no password in anything Azure was sent' (-not ($global:Cloud.Texts | Where-Object { $_ -match 'Lab-Only-Password' -or $_ -match [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Lab-Only-Password')).Substring(0, 20) }))
    $requests = @($global:Cloud.Texts | ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([regex]::Match($_, "FromBase64String\('([A-Za-z0-9+/=]+)'\)").Groups[1].Value)) })
    Assert-That 'nor inside a request' (-not ($requests -match 'Lab-Only-Password'))
    Assert-That 'every reply fits in what Azure keeps' ($global:Cloud.MaxOutput -le 4096) "$($global:Cloud.MaxOutput)"
    Write-Host "        largest reply $($global:Cloud.MaxOutput) characters, largest script $([math]::Round($global:Cloud.MaxScript / 1KB)) KB"
    Assert-That 'no run command is left behind' ($global:Cloud.Commands.Count -eq 0)
    Assert-That 'no working folder or key is left behind' (-not (Get-ChildItem $global:Lab.Root -Recurse -Filter 'run.key'))
    Assert-That 'each machine got its own random password' (@($global:Cloud.Deployment.localPasswords.Values | Select-Object -Unique).Count -eq 4)

    $bicep    = Get-Content (Join-Path $source 'azure/main.bicep')
    $known    = @($bicep | ForEach-Object { if ($_ -match '^param (\w+) ') { $Matches[1] } })
    $required = @($bicep | ForEach-Object { if ($_ -match '^param (\w+) [^=]+$') { $Matches[1] } })
    $sent     = @($global:Cloud.Deployment.Keys)
    Assert-That 'the deployment sends what main.bicep asks for' ($known.Count -gt 10 -and -not ($sent | Where-Object { $_ -notin $known }) -and -not ($required | Where-Object { $_ -notin $sent }))

    Write-Host 'The same command again'
    Invoke-Rollout @{ NewTestForest = $true } -User 'builder'
    Assert-That 'finishes' (-not $script:Problem) $script:Problem
    Assert-That 'does not touch the locked root' (-not ($global:Cloud.History -match 'ROOTCA'))
    Assert-That 'only checks, and builds nothing twice' ((Find-Event 'SUBCA Run Test-PkiEstate.ps1 Templates Domain') -ge 0 -and -not ($global:Cloud.History -match 'Join|Invoke-PkiIssuing|Invoke-PkiTemplates|Trust|Backup'))
    Enter-LabMachine 'SUBCA'
    & (Join-Path $script:Kit 'Invoke-PkiTemplates.ps1') -Step Export 6>&1 | Out-Null
    $files = @(Get-ChildItem (Join-Path $script:Kit 'templates') -Filter *.json)
    Invoke-Rollout
    Assert-That 'refuses to go on as the other kind of rollout' ($script:Problem -match 'without|with') $script:Problem

    Write-Host 'An existing domain, with exported template files'
    $keep = Join-Path $work 'json'
    New-Item -ItemType Directory $keep | Out-Null
    $files | Copy-Item -Destination $keep
    New-Lab 'existing'
    Get-ChildItem $keep | Copy-Item -Destination (Join-Path $script:Kit 'templates')
    Invoke-Rollout @{ JoinCredential = New-Object pscredential 'catsnackjack\joiner', $secret }
    Assert-That 'finishes with nobody' (-not $script:Problem) $script:Problem
    Assert-Order 'every phase runs on the right machine, in order' ($build + @(
            'SUBCA Run Invoke-PkiTemplates.ps1 Import Domain'
            'SUBCA Run Invoke-PkiTemplates.ps1 Publish Domain'
            'SUBCA Run Invoke-PkiTemplates.ps1 AutoEnroll Domain'
            'SUBCA Run Test-PkiEstate.ps1 Templates Domain'
            'PKI-WEB01 Run Test-PkiEstate.ps1 Client System'
            'stop ROOTCA', 'lock rg-pki-root ReadOnly'
        ))
    Assert-That 'creates no domain controller' ((Find-Event 'forest*') -lt 0 -and $global:Cloud.Deployment.subnetId -eq $subnet -and -not $global:Cloud.Deployment.newForest)
    Assert-That 'the web servers are joined with the lesser account' ($global:Cloud.Logons['join PKI-WEB01'] -eq 'catsnackjack\joiner' -and $global:Cloud.Logons['join SUBCA'] -eq 'catsnackjack\builder')
    Assert-That 'five templates are published' ($global:Lab.Published.Count -eq 5)

    Write-Host 'When something goes wrong'
    New-Lab 'failure'
    $global:Cloud.Fail = '*Invoke-PkiIssuing.ps1 Install*'
    Invoke-Rollout
    Assert-That 'a failed call stops the run' ($script:Problem -match 'the Azure call failed') $script:Problem
    Assert-That 'and the root is stopped all the same' ($global:Cloud.Vm['rg-pki-root/ROOTCA'] -eq 'deallocated')
    $global:Cloud.Fail = $null
    Invoke-Rollout
    Assert-That 'the same command carries on from there' (-not $script:Problem -and (Find-Event '*Invoke-PkiRoot.ps1*') -lt 0 -and (Find-Event '*Invoke-PkiIssuing.ps1 Install*') -ge 0) $script:Problem
    Assert-That 'and starts the root again for its backup' ((Find-Event 'start ROOTCA') -ge 0)

    Write-Host 'A network that does not fit the domain is found before anything is created'
    foreach ($case in @(
            @{ Name = 'another region'; Edit = { Set-LabValue "Location          = ''" "Location          = 'eastus'" }; Match = 'have to be the same' }
            @{ Name = 'an address in use'; Edit = { $global:Cloud.Taken = @('10.10.10.51') }; Match = '10.10.10.51 is already in use' }
            @{ Name = 'an address from another subnet'; Edit = { $global:Cloud.Network.Subnets[0].AddressPrefix = @('10.20.0.0/24') }; Match = 'cannot be used in s' }
            @{ Name = 'no such subnet'; Edit = { $global:Cloud.Network.Subnets[0].Name = 'other' }; Match = 'has no subnet' }
            @{ Name = 'no such network'; Edit = { $global:Cloud.Network = $null }; Match = 'does not exist' }
            @{ Name = 'DNS that does not know the domain'; Edit = { $global:Cloud.Network.DhcpOptions.DnsServers = @() }; Match = "Azure's own DNS" }
        )) {
        New-Lab ('network-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        & $case.Edit
        Invoke-Rollout
        Assert-That $case.Name ($script:Problem -match [regex]::Escape($case.Match) -and -not $global:Cloud.Deployment -and $global:Cloud.Groups.Count -eq 0) $script:Problem
    }
    New-Lab 'nicdns'
    $global:Cloud.Network.DhcpOptions.DnsServers = @()
    $file = Join-Path $script:Kit 'PkiEstate.psd1'
    (Get-Content $file -Raw).Replace('DnsServers        = @()', "DnsServers        = @('10.10.10.4', '10.10.10.5')") | Set-Content $file
    Invoke-Rollout
    Assert-That 'or the domain controllers can be named in the estate file' (-not $script:Problem -and "$($global:Cloud.Deployment.dnsServers)" -eq '10.10.10.4 10.10.10.5') $script:Problem

    Assert-That 'the domain is tried from the issuing CA before anything joins' ((Find-Event 'SUBCA Reach*') -ge 0 -and (Find-Event 'SUBCA Reach*') -lt (Find-Event 'SUBCA Join*')) ''

    New-Lab 'onprem'
    Set-LabValue 'DnsServers        = @()' "DnsServers        = @('192.168.1.10')"
    Invoke-Rollout
    Assert-That 'DNS across a VPN with no route to it gives a warning' (-not $script:Problem -and [bool]($script:Said -match '192.168.1.10 is not in v')) $script:Problem
    New-Lab 'onprem-routed'
    Set-LabValue 'DnsServers        = @()' "DnsServers        = @('192.168.1.10')"
    $global:Cloud.Network.Subnets[0].RouteTable = [pscustomobject]@{ Id = '/subscriptions/x/resourceGroups/net/providers/Microsoft.Network/routeTables/r' }
    $global:Cloud.Routes = [pscustomobject]@{ Routes = @([pscustomobject]@{ AddressPrefix = '192.168.1.0/24'; NextHopType = 'VirtualAppliance' }) }
    Invoke-Rollout
    Assert-That 'and none when the subnet has the route' (-not $script:Problem -and -not ($script:Said -match 'nothing found here says')) $script:Problem
    New-Lab 'resolver'
    $global:Cloud.Network.DhcpOptions.DnsServers = @()
    Set-LabValue 'AzureDns          = $false' 'AzureDns          = $true'
    Invoke-Rollout
    Assert-That 'Azure DNS is accepted when it forwards the domain' (-not $script:Problem -and -not $global:Cloud.Deployment.dnsServers) $script:Problem
    New-Lab 'closed'
    $global:Cloud.Shut = @(445)
    Invoke-Rollout
    Assert-That 'a closed port stops it before anything joins' ($script:Problem -match 'TCP 445' -and (Find-Event '* Join*') -lt 0) $script:Problem

    Write-Host 'Region and server size'
    New-Lab 'asked'
    'nowhere', 'Central US', 'YES' | ForEach-Object { $global:Cloud.Answers.Enqueue($_) }
    Invoke-Rollout @{ NewTestForest = $true; Force = $false } -User 'builder'
    Assert-That 'a test forest asks, and takes the answer' (-not $script:Problem -and $global:Cloud.Deployment.location -eq 'centralus' -and $global:Cloud.Deployment.deployBastion) $script:Problem
    Assert-That 'the last question names the size and the region' ([bool]($script:Said -match '5 of size Standard_D2s_v5 in centralus'))
    $global:Cloud.Answers.Enqueue('YES')
    Invoke-Rollout @{ NewTestForest = $true; Force = $false } -User 'builder'
    Assert-That 'and does not ask again' (-not $script:Problem -and (Find-Event 'asked Region*') -lt 0) $script:Problem

    New-Lab 'enter'
    '', ' yes' | ForEach-Object { $global:Cloud.Answers.Enqueue($_) }
    Invoke-Rollout @{ NewTestForest = $true; Force = $false } -User 'builder'
    Assert-That 'Enter takes the region the networks are in, without Bastion where there is none' (-not $script:Problem -and $global:Cloud.Deployment.location -eq 'westus2' -and -not $global:Cloud.Deployment.deployBastion) $script:Problem

    New-Lab 'no'
    '', 'no' | ForEach-Object { $global:Cloud.Answers.Enqueue($_) }
    Invoke-Rollout @{ NewTestForest = $true; Force = $false } -User 'builder'
    Assert-That 'any answer but yes stops it, with nothing created' ($script:Problem -match 'Stopped by the operator' -and -not $global:Cloud.Deployment) $script:Problem

    New-Lab 'blocked'
    $global:Cloud.Blocked = @('Standard_D2s_v5')
    Invoke-Rollout @{ NewTestForest = $true; Location = 'West US 2' } -User 'builder'
    Assert-That 'a size that is not offered is replaced by a similar one' (-not $script:Problem -and $global:Cloud.Deployment.vmSize -eq 'Standard_D2as_v5') $script:Problem

    foreach ($case in @(
            @{ Name = 'stops when no size is offered'; Edit = { $global:Cloud.Blocked = @('Standard_D2s_v5', 'Standard_D2as_v5') }; Match = 'is not offered' }
            @{ Name = 'stops when there are too few vCPUs'; Edit = { $global:Cloud.FreeCores = 9 }; Match = 'needs 10 vCPUs for 5 servers, and 9 are free' }
        )) {
        New-Lab ('size-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        & $case.Edit
        Invoke-Rollout @{ NewTestForest = $true } -User 'builder'
        Assert-That $case.Name ($script:Problem -match $case.Match -and -not $global:Cloud.Deployment -and $global:Cloud.Groups.Count -eq 0) $script:Problem
    }

    Write-Host 'Passwords typed wrong'
    function New-Secret { param([string]$Text) ConvertTo-SecureString $Text -AsPlainText -Force }
    function Add-Typed { param([string[]]$Text) foreach ($item in $Text) { $global:Cloud.Secrets.Enqueue((New-Secret $item)) } }
    # The box for a name and a password answers with the next pair here.
    $global:Boxes = New-Object System.Collections.Generic.Queue[pscredential]
    function global:Get-Credential { param($Message) $global:Cloud.History.Add("asked $Message"); $global:Boxes.Dequeue() }
    $asked = @{ NewTestForest = $true; DomainCredential = $null; BackupPassword = $null }
    New-Lab 'typos'
    foreach ($pair in @('admin', 'Lab-Only-Password-1'), @('builder', 'short'), @('builder', 'Lab-Only-Password-1'), @('builder', 'Lab-Only-Password-1')) { $global:Boxes.Enqueue((New-Object pscredential $pair[0], (New-Secret $pair[1]))) }
    Add-Typed 'Lab-Only-Passwort-1', 'Lab-Only-Password-1', 'too-short', 'Backup-Password-2026', 'Backup-Password-2027', 'Backup-Password-2026', 'Backup-Password-2026'
    Invoke-Rollout $asked
    Assert-That 'every one can be typed again, and the build goes on' (-not $script:Problem -and $global:Boxes.Count -eq 0 -and $global:Cloud.Secrets.Count -eq 0) $script:Problem
    foreach ($text in "does not accept 'admin'", 'needs 12 characters', 'The two passwords are different', 'at least 16', 'The two are different') { Assert-That "says: $text" ([bool]($script:Said -match [regex]::Escape($text))) }

    New-Lab 'typos-later'
    $global:Cloud.Fail = '*Invoke-PkiIssuing.ps1 Install*'
    Invoke-Rollout @{ NewTestForest = $true } -User 'builder'
    Assert-That 'a build stops halfway' ([bool]$script:Problem)
    $global:Cloud.Fail = $null
    foreach ($text in 'Lab-Only-Passwort-1', 'Lab-Only-Password-1') { $global:Boxes.Enqueue((New-Object pscredential 'builder', (New-Secret $text))) }
    Add-Typed 'Backup-Password-2026', 'Backup-Password-2026'
    Invoke-Rollout $asked
    Assert-That 'a wrong domain password is caught before the next step, and asked again' (-not $script:Problem -and [bool]($script:Said -match 'is wrong. Try again') -and $global:Boxes.Count -eq 0) $script:Problem
    New-Lab 'typos-given'
    $global:Cloud.Fail = '*Invoke-PkiIssuing.ps1 Install*'
    Invoke-Rollout @{ NewTestForest = $true } -User 'builder'
    $global:Cloud.Fail = $null
    Invoke-Rollout @{ NewTestForest = $true; DomainCredential = New-Object pscredential 'builder', (New-Secret 'Lab-Only-Passwort-1') }
    Assert-That 'one given on the command line stops it, with nothing run' ($script:Problem -match 'is wrong. Nothing was changed' -and -not ($global:Cloud.History -match 'Invoke-Pki')) $script:Problem
    Remove-Item function:global:Get-Credential

    Write-Host 'Servers somebody else built'
    function Add-OwnServer {
        $at = @{ 'rg-pki-root/ROOTCA' = '192.168.1.4'; 'rg-pki/SUBCA' = '10.10.10.20'; 'rg-pki/PKI-WEB01' = '10.10.10.51'; 'rg-pki/PKI-WEB02' = '10.10.10.52' }
        foreach ($key in $at.Keys) {
            $global:Cloud.Vm[$key] = 'running'
            $global:Cloud.Cards += [pscustomobject]@{ VirtualMachine = [pscustomobject]@{ Id = "/vm/$key" }; IpConfigurations = @([pscustomobject]@{ PrivateIpAddress = $at[$key]; PublicIpAddress = $null }) }
        }
        Set-LabValue "Servers           = 'Create'" "Servers           = 'Existing'"
    }
    New-Lab 'own'
    Add-OwnServer
    foreach ($group in 'rg-pki', 'rg-pki-root') { New-AzResourceGroup -Name $group -Location 'westus2' }
    Invoke-Rollout
    Assert-That 'are used, and nothing is created' (-not $script:Problem -and -not $global:Cloud.Deployment) $script:Problem
    Assert-Order 'every phase runs on them, in order' ($build + 'stop ROOTCA', 'lock rg-pki-root ReadOnly')
    Assert-That 'the root gets an account of its own for the scripts' ((Find-Event 'ROOTCA new user pkirun') -ge 0 -and (Find-Event 'ROOTCA new user pkiadmin') -lt 0)
    foreach ($case in @(
            @{ Name = 'a server that is not there'; Edit = { $global:Cloud.Vm.Remove('rg-pki/PKI-WEB02') }; Match = 'There is no PKI-WEB02' }
            @{ Name = 'a server that is off'; Edit = { $global:Cloud.Vm['rg-pki/SUBCA'] = 'deallocated' }; Match = 'SUBCA is not running' }
            @{ Name = 'another address'; Edit = { Set-LabValue '10.10.10.52' '10.10.10.62' }; Match = 'does not have the address' }
            @{ Name = 'a root that is not alone'; Edit = { $global:Cloud.Vm['rg-pki-root/FILES'] = 'running' }; Match = 'also holds FILES' }
            @{ Name = 'an administrator with the name the scripts use'; Edit = { $global:Cloud.Admin = 'pkirun' }; Match = 'Rename yours first' }
            @{ Name = 'a root with a public address'; Edit = { $global:Cloud.Cards | ForEach-Object { $_.IpConfigurations[0].PublicIpAddress = 'x' } }; Match = 'must not be reachable' }
        )) {
        New-Lab ('own-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Add-OwnServer
        & $case.Edit
        Invoke-Rollout
        Assert-That "refuses $($case.Name)" ($script:Problem -match $case.Match -and -not ($global:Cloud.History -match 'Key|Run')) $script:Problem
    }

    Write-Host 'Policies for one OU only'
    New-Lab 'oneou'
    Set-LabValue "GpoLinkTarget = 'DC=" "GpoLinkTarget = 'OU=Pilot,DC="
    Invoke-Rollout
    Assert-That 'no server there stands in for a client, and that is said' (-not $script:Problem -and (Find-Event '* Client System') -lt 0 -and [bool]($script:Said -match 'Check one computer in OU=Pilot')) $script:Problem

    Write-Host 'The setup questions, answered in text, all the way to a finished build'
    function Invoke-Setup {
        param([string[]]$Typed)
        $global:Cloud.History.Clear()
        $global:Cloud.Answers.Clear()
        foreach ($line in $Typed) { $global:Cloud.Answers.Enqueue($line) }
        $script:Problem = ''
        $script:Said = New-Object System.Collections.Generic.List[string]
        try { & (Join-Path $script:Kit 'Start-PkiSetup.ps1') -Console 6>&1 3>&1 | ForEach-Object { $script:Said.Add("$_") } }
        catch { $script:Problem = "$($_.Exception.Message) $($_.ScriptStackTrace)" }
        if ($ShowLog) { $script:Said | ForEach-Object { Write-Host "    | $_" } }
    }
    function global:Get-Credential { param($Message) $global:Cloud.History.Add("asked $Message"); New-Object pscredential $global:Cloud.Account, $global:Cloud.Secret }
    New-Lab 'setup'
    $global:Cloud.Account = 'catsnackjack\builder'
    $global:Cloud.Secret  = $secret
    Set-LabValue "SubscriptionId    = '00000000-0000-0000-0000-000000000001'" "SubscriptionId    = ''"
    # The lab knows one domain, and its drives are P, Q and B.
    $typed = @('1', '1', '', '', 'catsnackjack.com', 'catsnackjack', '', '', '', '') + # who, domain, keys, subscription, domain page
    @('', '') + # network
    @('', '', 'PKI WEB', 'PKI-WEB01', '') + # server names, with one that is refused
    @('10.10.10.20', '10.10.10.51', '10.10.10.52') +
    @('', '', '', '', '2', '64', '', 'P', 'Q') + # Azure
    @('', '', '', '') + # web address
    @('CatSnackJack') + @('') * 9 +
    @('CSJ') + @('') * 5 + @('\\backup-target\pki$')
    Invoke-Setup ($typed + 'yes')
    Assert-That 'finishes' (-not $script:Problem) $script:Problem
    $made = $global:Cloud.Deployment
    Assert-That 'with what was answered' ($made.dataDiskGB -eq 64 -and $made.diskType -eq 'StandardSSD_LRS' -and $made.subnetId -eq $subnet -and $made.location -eq 'westus2')
    Assert-Order 'every phase runs on the right machine, in order' ($build + 'stop ROOTCA', 'lock rg-pki-root ReadOnly')
    Assert-That 'every question was used' ($global:Cloud.Answers.Count -eq 0) "$($global:Cloud.Answers.Count) left"
    $saved2 = Get-Content (Join-Path $script:Kit 'answers/catsnackjack.com.json') -Raw
    Assert-That 'no password is saved' ($saved2 -notmatch 'Lab-Only')
    Invoke-Setup '1', '', 'yes'
    Assert-That 'the saved answers carry on without the questions' (-not $script:Problem -and (Find-Event '*Invoke-PkiRoot.ps1*') -lt 0) $script:Problem
    Remove-Item function:global:Get-Credential

    New-Lab 'hand'
    Invoke-Setup (@('3', '', 'corp.contoso.com') + @('') * 4 + @('') * 3 + @('none', '10.60.1.51', 'F', 'G') + @('') * 3 + @('Contoso') + @('') * 9 + @('') * 7)
    $folder = Join-Path $script:Kit 'answers/corp.contoso.com-scripts'
    Assert-That 'by hand makes a folder to copy to the servers' (-not $script:Problem -and $global:Cloud.Answers.Count -eq 0 -and (Test-Path (Join-Path $folder 'Invoke-PkiRoot.ps1'))) "$($script:Problem) $($global:Cloud.Answers.Count) left"
    $made = Import-PowerShellDataFile (Join-Path $folder 'PkiEstate.psd1')
    Assert-That 'with the answers in it, and only those' ($made.RootCA.Folder -eq 'F:\RootCA' -and @($made.Web.Servers).Count -eq 1 -and (Get-Content (Join-Path $folder 'PkiEstate.psd1') -Raw) -notmatch "= '[^']*(CSJ|[Cc]at[Ss]nack)")

    Assert-That 'and RSA, because nothing else was said' ($made.Crypto.KeyType -eq 'RSA' -and @($made.Templates).Count -eq 5 -and $made.RootCA.ComputerName -eq 'ROOTCA')

    Write-Host 'ML-DSA'
    # In the same folder as the RSA answers for the same domain. The empty answer is refused.
    # The first Enter starts with empty answers.
    Invoke-Setup (@('', '3', '2', 'corp.contoso.com') + @('') * 4 + @('OU=Pilot,DC=corp,DC=contoso,DC=com') + @('') * 3 + @('none', '10.60.1.51', 'F', 'G') + @('') * 3 + @('Contoso') + @('') * 7 + @('') * 5)
    $second = Join-Path $script:Kit 'answers/corp.contoso.com-ml-dsa-scripts/PkiEstate.psd1'
    Assert-That 'the questions lead to answers of its own' (-not $script:Problem -and $global:Cloud.Answers.Count -eq 0 -and (Test-Path $second)) "$($script:Problem) $($global:Cloud.Answers.Count) left"
    $quantum = Import-PowerShellDataFile $second
    Assert-That 'and leave those of the RSA one alone' ((Import-PowerShellDataFile (Join-Path $script:Kit 'answers/corp.contoso.com.psd1')).Crypto.KeyType -eq 'RSA' -and $quantum.Crypto.KeyType -eq 'ML-DSA')
    $shared = @(
        foreach ($pair in @(@($made.RootCA.ComputerName, $quantum.RootCA.ComputerName), @($made.IssuingCA.ComputerName, $quantum.IssuingCA.ComputerName), @($made.RootCA.CommonName, $quantum.RootCA.CommonName), @($made.IssuingCA.CommonName, $quantum.IssuingCA.CommonName)
                @($made.Web.PkiHost, $quantum.Web.PkiHost), @($made.Web.Servers[0].Name, $quantum.Web.Servers[0].Name), @($made.GroupPolicy.TrustName, $quantum.GroupPolicy.TrustName))) { if ($pair[0] -eq $pair[1]) { $pair[0] } }
        @($quantum.Templates | ForEach-Object { $_.Name; $_.EnrollGroup } | Where-Object { $_ -and $_ -in @($made.Templates | ForEach-Object { $_.Name; $_.EnrollGroup }) })
    )
    Assert-That 'no name is shared with the RSA one' ($shared.Count -eq 0) ($shared -join ', ')
    Assert-That 'three templates, for signing, and nothing automatic' (@($quantum.Templates).Count -eq 3 -and -not ($quantum.Templates | Where-Object { $_.KeyUsage -ne 'Signature' -or ($_.Rights | Where-Object { $_.Rights -contains 'Autoenroll' }) })) "$(@($quantum.Templates | ForEach-Object { $_.Name }) -join ', ')"

    function New-QuantumLab {
        param([string]$Name)
        New-Lab $Name
        Set-LabValue "KeyType   = 'RSA'" "KeyType   = 'ML-DSA'"
        Set-LabValue ", 'Autoenroll'" ''
        Set-LabValue "'SignatureAndEncryption'" "'Signature'"
    }
    New-QuantumLab 'ml-dsa'
    Invoke-Rollout
    Assert-That 'a whole build finishes' (-not $script:Problem) $script:Problem
    Assert-Order 'every phase runs on the right machine, in order' ($build + 'SUBCA Run Test-PkiEstate.ps1 Templates Domain', 'stop ROOTCA', 'lock rg-pki-root ReadOnly')
    Assert-That 'the root is asked for ML-DSA:87 and the issuing CA for ML-DSA:65' ([bool]($global:Lab.Log -match 'StandaloneRootCA .*ML-DSA:87#.* NoHash') -and [bool]($global:Lab.Log -match 'EnterpriseSubordinateCA .*ML-DSA:65#.* NoHash'))
    $keys = @($global:Lab.Ad | Where-Object { $_.Name -like 'CSJ*' } | ForEach-Object { "$($_.'msPKI-RA-Application-Policies')" })
    Assert-That 'every template asks for ML-DSA:65' ($keys.Count -eq 5 -and -not ($keys -notmatch '`ML-DSA:65`.*`NoHash`')) "$($keys -join ' ')"
    Assert-That 'there is no automatic enrolment policy, and you are told what to try' (-not $global:Lab.Gpo.ContainsKey('PKI - Certificate Autoenrollment') -and (Find-Event '* Client System') -lt 0 -and [bool]($script:Said -match 'certreq -enroll -machine'))
    Set-LabValue "KeyType   = 'ML-DSA'" "KeyType   = 'RSA'"
    Invoke-Rollout
    Assert-That 'an RSA one in the same resource group is refused' ($script:Problem -match 'was built with ML-DSA keys' -and -not ($global:Cloud.History -match 'Key|Run')) $script:Problem
    New-QuantumLab 'ml-dsa-old'
    $global:Lab.OldWindows = $true
    Invoke-Rollout
    Assert-That 'a Windows that cannot do it stops the build before there is a root' ($script:Problem -match 'not ready' -and $global:Lab.Ca.Count -eq 0 -and [bool]($script:Said -match 'KB5087539')) $script:Problem

    Write-Host 'More that can go wrong'
    New-Lab 'nosite'
    $global:Lab.OwnSite = ''
    Invoke-Rollout
    Assert-That 'a subnet in no Active Directory site is pointed out' (-not $script:Problem -and [bool]($script:Said -match 'belongs to no site')) $script:Problem

    New-Lab 'afterroot'
    $global:Cloud.Fail = 'ROOTCA Send'
    Invoke-Rollout
    $first = $script:Problem
    $global:Cloud.Fail = $null
    Invoke-Rollout
    Assert-That 'a failure straight after the root is built does not build it twice' ($first -and -not $script:Problem -and (Find-Event '*Invoke-PkiRoot.ps1*') -lt 0) "$first / $($script:Problem)"

    New-Lab 'notready'
    $global:Lab.NotEnterpriseAdmin = $true
    Invoke-Rollout
    Assert-That 'stops before the directory is changed if the account is not enough' ($script:Problem -match 'not ready' -and $global:Lab.Ca.Count -eq 0) $script:Problem

    New-Lab 'wrongurl'
    $global:Lab.IssueWrongUrl = $true
    Invoke-Rollout
    Assert-That 'a badly signed certificate never leaves the root' ($script:Problem -match 'cannot be repaired' -and -not $global:Lab.Ca['SUBCA'].Certificate) $script:Problem

    New-Lab 'nobackup'
    $global:Lab.NoBackupShare = $true
    Invoke-Rollout
    Assert-That 'a missing backup share is reported, not fatal' (-not $script:Problem -and [bool]($script:Said -match 'Backup of the issuing CA')) $script:Problem
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    foreach ($letter in 'P', 'Q', 'W', 'S', 'B') { Remove-PSDrive $letter -Force -Scope Global -ErrorAction SilentlyContinue }
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures) { Write-Host "$script:failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'The Azure run passed. Nothing here touched Azure.' -ForegroundColor Green
exit 0
