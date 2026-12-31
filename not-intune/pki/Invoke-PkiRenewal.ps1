<#
.SYNOPSIS
    Phase 6. Renews the issuing CA with its existing key, at half its life.

.DESCRIPTION
    Follows [P 6.2] Build Sheet: Renewing the Issuing CA, and the Root on virtualcaffeine.io,
    steps 2 to 6. Values come from PkiEstate.psd1. A file is carried by hand between steps:

      -Step Request  On the issuing CA. Ends with a request file. Carry it to the root's CSR
                     folder.
      -Step Sign     On the root. Also signs this year's revocation list. Carry RootExport and
                     SubExport back into Certs\Root and Certs\Sub on the issuing CA.
      -Step Install  On the issuing CA.
      -Step Publish  On the issuing CA. The directory and both web servers.

    Existing key only. A renewal with a new key, and the renewal of the root itself, are
    decisions with a procedure of their own. They are in the sheet and not in this script.

    Take a backup first with Invoke-PkiOperations.ps1 -Step BackupIssuing.

    Not run for real, only against stand-ins. Run it in a lab first.

.PARAMETER Step
    Request, Sign, Install or Publish.

.PARAMETER RequestId
    -Step Sign only. Picks up a request that was already submitted.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER Force
    Answers YES to every question. For a lab, or when a script has already asked.

.EXAMPLE
    .\Invoke-PkiRenewal.ps1 -Step Request
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Request', 'Sign', 'Install', 'Publish')]
    [string]$Step,

    [ValidateRange(1, 2147483647)]
    [int]$RequestId,

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1'),

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')
$script:PkiForce = [bool]$Force

$estate   = Import-PkiEstate -Path $ConfigPath
$base     = $estate.IssuingCA.Folder
$renewal  = "$($estate.IssuingCA.ComputerName)-renewal"
$previous = "$base\Certs\Sub\$($estate.IssuingCA.ComputerName)-previous.cer"
$renewed  = "$base\Certs\Sub\$renewal.cer"

function New-PkiRenewalRequest {
    if (-not $WhatIfPreference) {
        Confirm-PkiOperator 'This stops certificate services until the renewed certificate is installed. Has the issuing CA been backed up today, and has that backup been copied off this machine?'
    }
    Invoke-PkiStep '[P 6.2] Step 2. Record the certificate in use now' {
        Invoke-Certutil -CAInfo
        Invoke-Certutil -f '-ca.cert' $previous
    }
    Invoke-PkiStep '[P 6.2] Step 3. Renew with the existing key, producing a request' {
        $started = (Get-Date).AddSeconds(-5)
        if ((Get-Service certsvc).Status -eq 'Running') { Stop-Service certsvc }
        # ReuseKeys is the whole decision. Without it this makes a new key pair.
        Invoke-Certutil -renewCert ReuseKeys
        $request = @(Get-ChildItem "$env:SystemDrive\" -Filter '*.req' -File | Where-Object { $_.LastWriteTime -ge $started } | Sort-Object LastWriteTime -Descending)
        if (-not $request) {
            throw 'No request file was written. If nothing else failed, this is the key specification mismatch described in [P 6.2] step 3.'
        }
        Copy-Item -LiteralPath $request[0].FullName -Destination "$base\CSR\$renewal.req" -Force
        Write-Host "$($request[0].FullName) copied to $base\CSR\$renewal.req"
    }
}

function Invoke-PkiRenewalCeremony {
    if (-not $WhatIfPreference) { Confirm-PkiClock }
    Invoke-PkiStep '[P 6.2] Step 4. Sign the renewal' {
        Invoke-PkiRootSigning -Estate $estate -Name $renewal -RequestId $RequestId
    }
    Invoke-PkiStep "[P 6.2] Step 4. Sign this year's revocation list and collect the files" {
        Invoke-Certutil -crl
        Export-PkiRootFile -Estate $estate -SignedName $renewal
    }
}

function Install-PkiRenewal {
    if (-not $WhatIfPreference) {
        foreach ($file in $renewed, $previous) { if (-not (Test-Path -LiteralPath $file)) { throw "$file is not there." } }
        $new = Get-PkiCertificate -Path $renewed
        $old = Get-PkiCertificate -Path $previous
        $problems = @(Get-PkiIssuedCaProblem -Estate $estate -Certificate $new)
        if ($new.GetPublicKeyString() -ne $old.GetPublicKeyString()) { $problems += 'It carries a different key. This was not an existing-key renewal.' }
        if ($new.NotAfter -le $old.NotAfter) { $problems += "It ends on $($new.NotAfter), which is no later than the certificate it replaces." }
        if ($problems) { throw "Do not install this certificate.`n  $($problems -join "`n  ")" }
    }
    Invoke-PkiStep '[P 6.2] Step 5. Install it and start the service' {
        Invoke-Certutil -installCert $renewed
        Wait-PkiAuthority
        Write-Host 'The certificate index below should be one higher than before, and the key index unchanged.'
        Invoke-Certutil -CAInfo
    }
}

function Publish-PkiRenewal {
    if (-not $WhatIfPreference) { Confirm-PkiDirectoryRight }
    Invoke-PkiStep '[P 6.2] Step 6. The directory' {
        Invoke-Certutil -dspublish -f $renewed SubCA
        Invoke-Certutil -store -enterprise NTAuth
    }
    # Both the old and the new certificate file stay in place. Certificates issued before
    # today point at the old name.
    Invoke-PkiStep '[P 6.2] Step 6. The web servers' {
        $files = Get-PkiFile -Folder "$env:windir\System32\CertSrv\CertEnroll" -Filter '*.crt'
        $thumb = (Get-PkiCertificate -Path $renewed).Thumbprint
        if (-not ($files | Where-Object { (Get-PkiCertificate -Path $_.FullName).Thumbprint -eq $thumb })) {
            throw 'The renewed certificate is not in CertEnroll, so its published name is not known. Nothing was copied.'
        }
        Copy-PkiFileToWeb -Estate $estate -File $files
        Copy-PkiFileToWeb -Estate $estate -File (Get-PkiFile -Folder "$base\Certs\Root" -Filter '*.crl' -Hint 'Carry RootExport from the root into this folder.')
        Invoke-Certutil -crl
    }
}

if ($Step -eq 'Sign') {
    Assert-PkiMachine -Estate $estate -ComputerName $estate.RootCA.ComputerName -Membership Workgroup
} else {
    Assert-PkiMachine -Estate $estate -ComputerName $estate.IssuingCA.ComputerName -Membership Domain
}

Start-PkiLog -Name "Renewal-$Step"
try {
    switch ($Step) {
        'Request' { New-PkiRenewalRequest }
        'Sign' { Invoke-PkiRenewalCeremony }
        'Install' { Install-PkiRenewal }
        'Publish' { Publish-PkiRenewal }
    }
} finally { Stop-PkiLog }

Write-Host ''
switch ($Step) {
    'Request' { Write-Host "Next, by hand: carry $base\CSR\$renewal.req to $($estate.RootCA.Folder)\CSR on $($estate.RootCA.ComputerName), then -Step Sign there." -ForegroundColor Green }
    'Sign' { Write-Host "Next, by hand: carry RootExport into $base\Certs\Root and SubExport into $base\Certs\Sub on $($estate.IssuingCA.ComputerName), shut this machine down, then -Step Install there." -ForegroundColor Green }
    'Install' { Write-Host 'Next: -Step Publish.' -ForegroundColor Green }
    'Publish' { Write-Host "Next: .\Test-PkiEstate.ps1 -Phase Issuing, then Invoke-PkiOperations.ps1 -Step Trust to add the renewed certificate to the policy. Write the next renewal into the calendar at half the new certificate's life." -ForegroundColor Green }
}
