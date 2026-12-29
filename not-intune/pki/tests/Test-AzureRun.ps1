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
    Copy-Item (Join-Path $source '*.ps1'), (Join-Path $source '*.psd1'), (Join-Path $source 'azure'), (Join-Path $source 'templates') $kit -Recurse
    $file = Join-Path $kit 'PkiEstate.psd1'
    (Get-Content $file -Raw).Replace("'D:\", "'P:\").Replace("'E:\", "'Q:\").Replace("'C:\", "'W:\").
    Replace("SubscriptionId    = ''", "SubscriptionId    = '00000000-0000-0000-0000-000000000001'").Replace("SubnetId          = ''", "SubnetId          = '$subnet'") | Set-Content $file
    $file = Join-Path $kit 'PkiCommon.ps1'
    ((Get-Content $file -Raw) + (Get-Content (Join-Path $PSScriptRoot 'support/Overrides.ps1') -Raw)) | Set-Content $file
    $global:Lab.Root        = $lab
    $global:Lab.OwnTransfer = $true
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
