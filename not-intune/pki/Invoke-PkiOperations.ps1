<#
.SYNOPSIS
    Phase 5. Trust distribution, backups and the yearly root revocation list.

.DESCRIPTION
    Follows [P 6.1] Build Sheet: Trust Distribution, Backup, and the Maintenance Calendar on
    virtualcaffeine.io. Values come from PkiEstate.psd1.

      -Step Trust          On the issuing CA. Policy object for both CA certificates. Sheet step 1.
      -Step BackupIssuing  On the issuing CA. Three layers, copied to the backup share. Step 3.
      -Step BackupRoot     On the root. Step 4.
      -Step RootCrl        On the root, once a year. Step 5, stages 1 to 4.
      -Step PublishRootCrl On a domain machine, with RootExport carried to it. Step 5, stage 5.

    Trust uses registry preferences instead of the Trusted Root Certification Authorities
    policy the sheet describes. Microsoft documents that the policy can leave a valid root
    intermittently untrusted, and gives preferences as a way round it. The root is already
    trusted through the directory, so this step makes that explicit.

    Two parts of the sheet stay with a person: the written list of everything that does not
    get the root by policy (step 2), and the restore rehearsal.

    Trust and both backups have run for real. The two revocation list steps have not, and
    no backup has been restored. Run it in a lab first.

.PARAMETER Step
    Trust, BackupIssuing, BackupRoot, RootCrl or PublishRootCrl.

.PARAMETER BackupPassword
    -Step BackupIssuing and BackupRoot only. Asked for when it is not given.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER Force
    Answers YES to every question. For a lab, or when a script has already asked.

.EXAMPLE
    .\Invoke-PkiOperations.ps1 -Step BackupIssuing
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Trust', 'BackupIssuing', 'BackupRoot', 'RootCrl', 'PublishRootCrl')]
    [string]$Step,

    [securestring]$BackupPassword,

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1'),

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')
$script:PkiForce = [bool]$Force

$estate = Import-PkiEstate -Path $ConfigPath

function New-PkiTrustPolicy {
    $policy = $estate.GroupPolicy.TrustName
    $target = $estate.Directory.GpoLinkTarget
    if (-not $WhatIfPreference) { Import-Module GroupPolicy }

    Invoke-PkiStep "[P 6.1] Step 1. Create '$policy'" {
        if (-not (Get-GPO -Name $policy -ErrorAction SilentlyContinue)) {
            New-GPO -Name $policy -Comment 'Root and issuing CA certificates for domain members.' | Out-Null
        }
        $rootFile = @(Get-PkiFile -Folder "$($estate.IssuingCA.Folder)\Certs\Root" -Filter '*.crt')[0]
        # After a renewal there are two issuing CA certificates here, and both are wanted.
        $pairs = @(@{ Store = 'ROOT'; Path = $rootFile.FullName }) +
                 @(Get-PkiFile -Folder "$($estate.IssuingCA.Folder)\Certs\Sub" -Filter '*.cer' |
                    Where-Object { $_.Name -notlike '*-previous.cer' } | ForEach-Object { @{ Store = 'CA'; Path = $_.FullName } })
        foreach ($pair in $pairs) {
            # Putting the certificate in this machine's own store first means the bytes that go
            # into the policy are the ones Windows wrote, not a format built here.
            Invoke-Certutil -addstore -f $pair.Store $pair.Path
            $key  = "SOFTWARE\Microsoft\SystemCertificates\$($pair.Store)\Certificates\$((Get-PkiCertificate -Path $pair.Path).Thumbprint)"
            $blob = Get-PkiRegistryValue -Path "HKLM:\$key" -Name Blob
            if (-not $blob) { throw "The stored form of $($pair.Path) could not be read from HKLM\$key." }
            # A key that is not in the policy yet is an error here, not an empty answer.
            try { $there = Get-GPPrefRegistryValue -Name $policy -Context Computer -Key "HKLM\$key" -ValueName Blob -ErrorAction Stop } catch { $there = $null }
            if ($there) {
                Write-Host "$($pair.Store): already in the policy."
                continue
            }
            Set-GPPrefRegistryValue -Name $policy -Context Computer -Action Update -Key "HKLM\$key" `
                -ValueName Blob -Type Binary -Value ([byte[]]$blob) | Out-Null
            Write-Host "$($pair.Store): added."
        }
    }
    Invoke-PkiStep "[P 6.1] Step 1. Link it at $target" {
        if ((Get-GPInheritance -Target $target).GpoLinks | Where-Object { $_.DisplayName -eq $policy }) { Write-Host 'Already linked.' }
        else { New-GPLink -Name $policy -Target $target | Out-Null }
    }
}

function Backup-PkiIssuing {
    $local = $estate.Backup.LocalFolder
    Invoke-PkiStep "[P 6.1] Step 3. Back up the issuing authority to $local" {
        Backup-PkiAuthority -Folder $local -Password (Read-PkiBackupPassword -Password $BackupPassword)
    }
    Invoke-PkiStep "[P 6.1] Step 3. Copy it to $($estate.Backup.Share)" {
        # The dated folder has to exist first. Without it Copy-Item turns the first subfolder
        # into the destination, and the Database folder a restore looks for is lost.
        $target = "$($estate.Backup.Share)\$($estate.IssuingCA.ComputerName)\$(Get-Date -Format yyyy-MM-dd)"
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        Copy-Item -Path "$local\*" -Destination $target -Recurse -Force
        $prefix = (Convert-Path -LiteralPath $local).Length
        foreach ($file in Get-ChildItem $local -Recurse -File) {
            $copy = Join-Path $target $file.FullName.Substring($prefix)
            if (-not (Test-Path -LiteralPath $copy) -or (Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $file.FullName).Hash) {
                throw "$copy is missing or different from $($file.FullName)."
            }
        }
        Get-ChildItem $target -Recurse -File | Select-Object FullName, Length | Out-Host
    }
}

function Backup-PkiRoot {
    Invoke-PkiStep "[P 6.1] Step 4. Back up the root to $($estate.RootCA.Folder)\Backup" {
        Backup-PkiAuthority -Folder "$($estate.RootCA.Folder)\Backup" -Password (Read-PkiBackupPassword -Password $BackupPassword)
        Get-ChildItem "$($estate.RootCA.Folder)\Backup" -Recurse | Select-Object FullName, Length | Out-Host
    }
}

function New-PkiRootCrl {
    if (-not $WhatIfPreference) { Confirm-PkiClock }
    Invoke-PkiStep '[P 6.1] Step 5. Publish a new root revocation list' {
        Invoke-Certutil -crl
        foreach ($list in Get-PkiFile -Folder "$($estate.RootCA.Folder)\CDP" -Filter '*.crl') {
            $dates = Get-PkiCrlDate -Path $list.FullName
            Write-Host "$($list.Name): ThisUpdate $($dates.ThisUpdate.ToString('yyyy-MM-dd')), NextUpdate $($dates.NextUpdate.ToString('yyyy-MM-dd'))"
        }
        Export-PkiRootFile -Estate $estate
    }
}

function Publish-PkiRootCrl {
    if (-not $WhatIfPreference) { Confirm-PkiDirectoryRight }
    Invoke-PkiStep '[P 6.1] Step 5. Place the root revocation list on the web servers and in the directory' {
        $files = Get-PkiFile -Folder $estate.Transfer.RootExport -Filter '*.crl' -Hint 'Carry RootExport from the root to this machine first.'
        foreach ($file in $files) {
            $dates = Get-PkiCrlDate -Path $file.FullName
            if ($dates.NextUpdate -lt (Get-Date).ToUniversalTime()) { throw "$($file.Name) has already expired. This is an old file." }
            if ($dates.ThisUpdate -gt (Get-Date).ToUniversalTime()) { throw "$($file.Name) starts in the future. The root's clock was wrong, and every client will reject this list." }
        }
        Copy-PkiFileToWeb -Estate $estate -File $files
        Publish-PkiRootCrlToDirectory -Estate $estate -File $files
    }
}

if ($Step -in 'BackupRoot', 'RootCrl') {
    Assert-PkiMachine -Estate $estate -ComputerName $estate.RootCA.ComputerName -Membership Workgroup
} elseif ($Step -in 'Trust', 'BackupIssuing') {
    Assert-PkiMachine -Estate $estate -ComputerName $estate.IssuingCA.ComputerName -Membership Domain
} else {
    Assert-PkiMachine -Estate $estate -Membership Domain
}

Start-PkiLog -Name "Operations-$Step"
try {
    switch ($Step) {
        'Trust' { New-PkiTrustPolicy }
        'BackupIssuing' { Backup-PkiIssuing }
        'BackupRoot' { Backup-PkiRoot }
        'RootCrl' { New-PkiRootCrl }
        'PublishRootCrl' { Publish-PkiRootCrl }
    }
} finally { Stop-PkiLog }

Write-Host ''
switch ($Step) {
    'Trust' { Write-Host 'Next, by hand: list everything that does not get the root by policy, with a mechanism and an owner for each. [P 6.1] step 2.' -ForegroundColor Green }
    'BackupIssuing' { Write-Host 'Next, by hand: restore it on a scratch machine once. [P 6.1], the end-to-end test.' -ForegroundColor Green }
    'BackupRoot' { Write-Host 'Next, by hand: shut this machine down, export it from the hypervisor to encrypted removable media, and store that away from the estate.' -ForegroundColor Green }
    'RootCrl' { Write-Host "Next, by hand: carry $($estate.Transfer.RootExport) to a domain machine, shut this one down, then -Step PublishRootCrl." -ForegroundColor Green }
    'PublishRootCrl' { Write-Host 'Next: .\Test-PkiEstate.ps1 -Phase WebServer. The work is done when the new file is being served.' -ForegroundColor Green }
}
