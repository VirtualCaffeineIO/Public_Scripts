<#
.SYNOPSIS
    Phase 1. Builds the offline standalone root CA.

.DESCRIPTION
    Follows [P 2.1] Build Sheet: The Offline Root CA on virtualcaffeine.io, steps 1 to 8.
    Run it once, on the root, as the local Administrator. Values come from PkiEstate.psd1.

    It refuses to run on a domain member, on a machine with another name, or on a machine
    that already has a CA. Everything after step 4 depends on values that are permanent, so
    the script shows them and waits for a typed YES before it creates the authority.

    README.md says what has run for real and what has not. Run it in a lab first.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER Force
    Answers YES to every question. For a lab, or when a script has already asked.

.EXAMPLE
    .\Invoke-PkiRoot.ps1 -WhatIf
    Prints the steps and changes nothing. Works on any machine.

.EXAMPLE
    .\Invoke-PkiRoot.ps1
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1'),
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')
$script:PkiForce = [bool]$Force

$estate = Import-PkiEstate -Path $ConfigPath
$root   = $estate.RootCA
$base   = $root.Folder
$url    = Get-PkiBaseUrl -Estate $estate
$key    = Get-PkiKeySetting -Estate $estate -Authority Root

Assert-PkiMachine -Estate $estate -ComputerName $root.ComputerName -Membership Workgroup
Start-PkiLog -Name 'Root'
$unfinished = $false
try {
    if (-not $WhatIfPreference) {
        $existing = Get-PkiActiveCaName
        # The export is the last step. The right name without an export is a build that stopped.
        $unfinished = $existing -eq $root.CommonName -and -not (Get-ChildItem -Path $estate.Transfer.RootExport -Filter '*.crt' -File -ErrorAction SilentlyContinue)
        if ($unfinished) { Write-Host "'$existing' is already here and was not finished. Carrying on with its settings, revocation list and export." -ForegroundColor Yellow }
        elseif ($existing) { throw "This machine already runs a CA named '$existing'. This phase only builds a new one." }
        if (-not (Test-Path "$(Split-Path $base -Qualifier)\")) { throw "The volume for $base does not exist." }
        if (Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' }) {
            Write-Warning 'A network adapter is connected. The offline root is built and kept without one.'
        }
        Confirm-PkiKeySupport -Estate $estate
        Confirm-PkiClock
    }

    Invoke-PkiStep '[P 2.1] Step 1. Create the folder structure' {
        foreach ($folder in 'AIA', 'CDP', 'DB', 'Certs', 'CSR') {
            New-Item -ItemType Directory -Path (Join-Path $base $folder) -Force | Out-Null
        }
        Get-ChildItem $base | Select-Object FullName | Out-Host
    }

    if (-not $unfinished) {
        # The two empty sections at the end keep CDP and AIA extensions out of the root's own
        # certificate. The CRL period matches the registry value set in step 5, so the two never
        # disagree when the file is read again at renewal.
        Invoke-PkiStep '[P 2.1] Step 2. Write CAPolicy.inf' {
            Write-CAPolicy -Estate $estate -Lines @(
                '[Certsrv_Server]'
                "RenewalKeyLength = $($key.KeyLength)"
                'RenewalValidityPeriod = Years'
                "RenewalValidityPeriodUnits = $($root.ValidityYears)"
                'AlternateSignatureAlgorithm = 0'
                'LoadDefaultTemplates = 0'
                'CRLPeriod = Weeks'
                "CRLPeriodUnits = $($root.CrlPeriodWeeks)"
                'CRLDeltaPeriod = Days'
                'CRLDeltaPeriodUnits = 0'
                ''
                '[CRLDistributionPoint]'
                ''
                '[AuthorityInformationAccess]'
            )
        }

        Invoke-PkiStep '[P 2.1] Step 3. Install the role binaries' {
            Install-WindowsFeature -Name ADCS-Cert-Authority -IncludeManagementTools | Out-Host
        }

        $permanent = "About to create '$($root.CommonName)': $($key.Text), $($root.ValidityYears) years. None of that can be changed afterwards."
        Invoke-PkiStep '[P 2.1] Step 4. Configure the authority' -Permanent $permanent {
            Install-AdcsCertificationAuthority `
                -CAType StandaloneRootCA `
                -CACommonName $root.CommonName `
                -CryptoProviderName $key.Provider `
                -KeyLength $key.KeyLength `
                -HashAlgorithmName $key.Hash `
                -ValidityPeriod Years -ValidityPeriodUnits $root.ValidityYears `
                -DatabaseDirectory "$base\DB" `
                -LogDirectory "$base\DB" `
                -Force | Out-Host
        }
    }

    Invoke-PkiStep '[P 2.1] Step 5. Set the revocation schedule and the issued-certificate lifetime' {
        Invoke-Certutil -setreg CA\DSConfigDN "CN=Configuration,$($estate.Directory.ForestRootDN)"
        Invoke-Certutil -setreg CA\ValidityPeriodUnits "$($estate.IssuingCA.ValidityYears)"
        Invoke-Certutil -setreg CA\ValidityPeriod 'Years'
        Invoke-Certutil -setreg CA\CRLPeriodUnits "$($root.CrlPeriodWeeks)"
        Invoke-Certutil -setreg CA\CRLPeriod 'Weeks'
        Invoke-Certutil -setreg CA\CRLOverlapUnits "$($root.CrlOverlapWeeks)"
        Invoke-Certutil -setreg CA\CRLOverlapPeriod 'Weeks'
        Invoke-Certutil -setreg CA\CRLDeltaPeriodUnits 0
    }

    # HTTP only: the root is offline and the locations a default install writes would be dead.
    # Setting each value replaces the whole list, so the defaults go with it.
    # %3 CA name, %8 CRL name suffix, %9 delta marker, %1 server DNS name, %4 certificate
    # name suffix.
    Invoke-PkiStep '[P 2.1] Step 6. Fix the distribution points before anything is signed' {
        Invoke-Certutil -setreg CA\CRLPublicationURLs "1:$base\CDP\%3%8%9.crl\n6:$url/%3%8%9.crl"
        Invoke-Certutil -setreg CA\CACertPublicationURLs "1:$base\AIA\%1_%3%4.crt\n2:$url/%1_%3%4.crt"
        Restart-PkiAuthority
        Invoke-Certutil -getreg CA\CRLPublicationURLs
        Invoke-Certutil -getreg CA\CACertPublicationURLs
    }

    Invoke-PkiStep '[P 2.1] Step 7. Turn on auditing, then publish the first revocation list' {
        Enable-PkiAuditing
        Restart-PkiAuthority
        Invoke-Certutil -crl
        foreach ($list in Get-PkiFile -Folder "$base\CDP" -Filter '*.crl') {
            $dates = Get-PkiCrlDate -Path $list.FullName
            Write-Host "$($list.Name): NextUpdate $($dates.NextUpdate.ToString('yyyy-MM-dd'))"
        }
    }

    Invoke-PkiStep '[P 2.1] Step 8. Export' {
        Copy-Item "$env:windir\System32\CertSrv\CertEnroll\*.crt" "$base\Certs\" -Force
        Export-PkiRootFile -Estate $estate
    }
} finally { Stop-PkiLog }

Write-Host ''
Write-Host 'Next, by hand:' -ForegroundColor Green
Write-Host '  1. On this machine: .\Test-PkiEstate.ps1 -Phase Root'
Write-Host "  2. Carry $($estate.Transfer.RootExport) to the machine that will place the files on the web servers."
Write-Host '  3. Run Invoke-PkiWebServer.ps1 on each web server.'
Write-Host '  4. This machine is needed once more, to sign the issuing CA. Then it is shut down.'
