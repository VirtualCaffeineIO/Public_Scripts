<#
.SYNOPSIS
    Phase 3. Builds the enterprise issuing CA, including its signing on the offline root.

.DESCRIPTION
    Follows [P 4.1] Build Sheet: The Issuing CA, End to End on virtualcaffeine.io. Values come
    from PkiEstate.psd1. Three steps, with a file carried by hand between them:

      -Step Request  On the issuing CA. Sheet steps 1 and 2. Ends with a request file.
                     Carry it to the CSR folder on the root.
      -Step Sign     On the root. Sheet step 3. Ends with files in the transfer folder.
                     Carry RootExport and SubExport back to the issuing CA, into
                     Certs\Root and Certs\Sub.
      -Step Install  On the issuing CA. Sheet steps 4 to 7.

    Request and Install need Enterprise Admins and the forest root's Domain Admins, which is
    what Microsoft documents for installing an enterprise CA.

    The finished authority has no templates and can issue nothing. That is Phase 4.

    README.md says what has run for real and what has not. Run it in a lab first.

.PARAMETER Step
    Request, Sign or Install.

.PARAMETER RequestId
    -Step Sign only. Picks up a request that was already submitted.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER Force
    Answers YES to every question. For a lab, or when a script has already asked.

.EXAMPLE
    .\Invoke-PkiIssuing.ps1 -Step Request
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Request', 'Sign', 'Install')]
    [string]$Step,

    [ValidateRange(1, 2147483647)]
    [int]$RequestId,

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1'),

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')
$script:PkiForce = [bool]$Force

$estate  = Import-PkiEstate -Path $ConfigPath
$issuing = $estate.IssuingCA
$base    = $issuing.Folder
$url     = Get-PkiBaseUrl -Estate $estate
$key     = Get-PkiKeySetting -Estate $estate -Authority Issuing
$name    = $issuing.ComputerName

function New-PkiIssuingRequest {
    if (-not $WhatIfPreference) {
        $existing = Get-PkiActiveCaName
        if ($existing -eq $issuing.CommonName -and (Test-Path -LiteralPath "$base\CSR\$name.req") -and (Get-Service certsvc).Status -ne 'Running') {
            Write-Host "'$existing' is already here with its request, waiting for its certificate. Skipped." -ForegroundColor Yellow
            return
        }
        if ($existing) { throw "This machine already runs a CA named '$existing'. This step only builds a new one." }
        if (-not (Test-Path "$(Split-Path $base -Qualifier)\")) { throw "The volume for $base does not exist." }
        Confirm-PkiKeySupport -Estate $estate
        Confirm-PkiDirectoryRight
    }

    # No renewal validity, CRL periods or distribution point sections here. A subordinate's
    # lifetime and its own distribution points come from the root that signs it.
    # LoadDefaultTemplates = 0 means this CA starts with nothing published.
    Invoke-PkiStep '[P 4.1] Step 1. Folders and policy file' {
        foreach ($folder in 'CDP', 'CSR', 'DB', 'Certs\Root', 'Certs\Sub') {
            New-Item -ItemType Directory -Path (Join-Path $base $folder) -Force | Out-Null
        }
        Write-CAPolicy -Estate $estate -Lines @(
            '[Certsrv_Server]'
            "RenewalKeyLength = $($key.KeyLength)"
            'AlternateSignatureAlgorithm = 0'
            'LoadDefaultTemplates = 0'
        )
    }

    $permanent = "About to create '$($issuing.CommonName)' and register it in the directory. The name appears in every certificate it issues and cannot be changed."
    Invoke-PkiStep '[P 4.1] Step 2. Install and configure, producing a request' -Permanent $permanent {
        Install-WindowsFeature -Name ADCS-Cert-Authority -IncludeManagementTools | Out-Host
        Install-AdcsCertificationAuthority `
            -CAType EnterpriseSubordinateCA `
            -CACommonName $issuing.CommonName `
            -CryptoProviderName $key.Provider `
            -KeyLength $key.KeyLength `
            -HashAlgorithmName $key.Hash `
            -OutputCertRequestFile "$base\CSR\$($issuing.ComputerName).req" `
            -DatabaseDirectory "$base\DB" `
            -LogDirectory "$base\DB" `
            -Force | Out-Host
        Get-PkiFile -Folder "$base\CSR" -Filter '*.req' -Hint 'Setup finished without writing a request.' |
            Select-Object FullName, Length, LastWriteTime | Out-Host
        Write-Host 'The certificate services service stays stopped until its certificate is installed. That is expected.'
    }
}

function Invoke-PkiCeremony {
    if (-not $WhatIfPreference) { Confirm-PkiClock }
    Invoke-PkiStep '[P 4.1] Step 3. Sign the request' {
        Invoke-PkiRootSigning -Estate $estate -Name $issuing.ComputerName -RequestId $RequestId
    }
    Invoke-PkiStep '[P 4.1] Step 3. Sign a current revocation list and collect the files' {
        Invoke-Certutil -crl
        Export-PkiRootFile -Estate $estate -SignedName $issuing.ComputerName
    }
}

function Install-PkiIssuingCertificate {
    $cer   = "$base\Certs\Sub\$name.cer"
    $chain = "$base\Certs\Sub\${name}chain.p7b"

    if (-not $WhatIfPreference) {
        foreach ($file in $cer, $chain) {
            if (-not (Test-Path -LiteralPath $file)) { throw "$file is not there. Carry SubExport from the root into $base\Certs\Sub." }
        }
        Confirm-PkiDirectoryRight
        $problems = @(Get-PkiIssuedCaProblem -Estate $estate -Certificate (Get-PkiCertificate -Path $cer))
        if ($problems) { throw "Do not install this certificate.`n  $($problems -join "`n  ")" }
    }

    # Trusted here first. The directory publication reaches this machine at the next policy
    # refresh, and the service will not start until the root is trusted.
    Invoke-PkiStep '[P 4.1] Step 4. Trust the root on this machine' {
        $hint = "Carry RootExport from the root into $base\Certs\Root."
        foreach ($filter in '*.crt', '*.crl') {
            foreach ($file in Get-PkiFile -Folder "$base\Certs\Root" -Filter $filter -Hint $hint) {
                Invoke-Certutil -addstore -f Root $file.FullName
            }
        }
    }

    Invoke-PkiStep '[P 4.1] Step 4. Publish the root to the forest' {
        foreach ($file in Get-PkiFile -Folder "$base\Certs\Root" -Filter '*.crt') { Invoke-Certutil -dspublish -f $file.FullName RootCA }
        Publish-PkiRootCrlToDirectory -Estate $estate -File (Get-PkiFile -Folder "$base\Certs\Root" -Filter '*.crl')
    }

    Invoke-PkiStep '[P 4.1] Step 4. Verify the chain and every location in it' {
        Invoke-Certutil -verify -urlfetch $cer
        $problems = @(Get-PkiChainProblem -Estate $estate -Certificate (Get-PkiCertificate -Path $cer))
        if ($problems) { throw "The chain does not verify, so the certificate was not installed.`n  $($problems -join "`n  ")" }
        Confirm-PkiOperator 'Read the output above. The chain must build to the root, and the revocation list must have been fetched over HTTP. Is it clean?'
    }

    Invoke-PkiStep '[P 4.1] Step 4. Install the certificate and start the service' {
        if ((Get-Service certsvc).Status -eq 'Running') {
            Write-Host 'The service is already running, so its certificate is installed. Skipped.'
        } else {
            Invoke-Certutil -installCert $chain
            Wait-PkiAuthority
        }
        Get-Service certsvc | Select-Object Name, Status | Out-Host
        # An enterprise CA publishes itself here. The root does not belong in this store.
        Invoke-Certutil -store -enterprise NTAuth
    }

    Invoke-PkiStep '[P 4.1] Step 5. Validity ceiling, revocation schedule and auditing' {
        Invoke-Certutil -setreg CA\ValidityPeriodUnits "$($issuing.MaxIssuedYears)"
        Invoke-Certutil -setreg CA\ValidityPeriod 'Years'
        Invoke-Certutil -setreg CA\CRLPeriodUnits "$($issuing.CrlPeriodWeeks)"
        Invoke-Certutil -setreg CA\CRLPeriod 'Weeks'
        Invoke-Certutil -setreg CA\CRLOverlapUnits "$($issuing.CrlOverlapDays)"
        Invoke-Certutil -setreg CA\CRLOverlapPeriod 'Days'
        Invoke-Certutil -setreg CA\CRLDeltaPeriodUnits 0
        Enable-PkiAuditing
    }

    # Write targets first: this machine and every web share. Then what clients see, HTTP
    # before the directory, because they try the list in order.
    Invoke-PkiStep '[P 4.1] Step 6. Distribution points, including the write paths' {
        $writes = @("65:$base\CDP\%3%8%9.crl") +
                  @($estate.Web.Servers | ForEach-Object { "65:$(Get-PkiSharePath -Estate $estate -Server $_.Name)\%3%8%9.crl" })
        $crl    = $writes + "6:$url/%3%8%9.crl" + '79:ldap:///CN=%7%8,CN=%2,CN=CDP,CN=Public Key Services,CN=Services,%6%10'
        $aia    = "1:$env:windir\system32\CertSrv\CertEnroll\%1_%3%4.crt", "2:$url/%1_%3%4.crt",
                  '2:ldap:///CN=%7,CN=AIA,CN=Public Key Services,CN=Services,%6%11'
        Invoke-Certutil -setreg CA\CRLPublicationURLs ($crl -join '\n')
        Invoke-Certutil -setreg CA\CACertPublicationURLs ($aia -join '\n')
        Restart-PkiAuthority
        Invoke-Certutil -getreg CA\CRLPublicationURLs
        Invoke-Certutil -getreg CA\CACertPublicationURLs
    }

    Invoke-PkiStep '[P 4.1] Step 7. Publish, and confirm it landed everywhere' {
        Invoke-Certutil -crl
        foreach ($list in Get-PkiFile -Folder "$base\CDP" -Filter '*.crl') {
            $hash = (Get-FileHash -LiteralPath $list.FullName).Hash
            foreach ($server in $estate.Web.Servers) {
                $copy = Join-Path (Get-PkiSharePath -Estate $estate -Server $server.Name) $list.Name
                if (-not (Test-Path -LiteralPath $copy) -or (Get-FileHash -LiteralPath $copy).Hash -ne $hash) {
                    throw "$copy is missing or different. The CA's computer account cannot write to that share: [P 3.1] step 2."
                }
                Write-Host "$($server.Name): $($list.Name) matches."
            }
        }
        # The CA writes its own certificate to CertEnroll only, so the AIA file is copied. The
        # root CRL signed at the ceremony replaces the older one.
        Copy-PkiFileToWeb -Estate $estate -File (Get-PkiFile -Folder "$env:windir\System32\CertSrv\CertEnroll" -Filter '*.crt')
        Copy-PkiFileToWeb -Estate $estate -File (Get-PkiFile -Folder "$base\Certs\Root" -Filter '*.crl')
    }
}

if ($Step -eq 'Sign') {
    Assert-PkiMachine -Estate $estate -ComputerName $estate.RootCA.ComputerName -Membership Workgroup
} else {
    Assert-PkiMachine -Estate $estate -ComputerName $issuing.ComputerName -Membership Domain
}

Start-PkiLog -Name "Issuing-$Step"
try {
    switch ($Step) {
        'Request' { New-PkiIssuingRequest }
        'Sign' { Invoke-PkiCeremony }
        'Install' { Install-PkiIssuingCertificate }
    }
} finally { Stop-PkiLog }

Write-Host ''
Write-Host 'Next, by hand:' -ForegroundColor Green
switch ($Step) {
    'Request' {
        Write-Host "  1. Carry $base\CSR\$name.req to $($estate.RootCA.Folder)\CSR on $($estate.RootCA.ComputerName)."
        Write-Host '  2. There: .\Invoke-PkiIssuing.ps1 -Step Sign'
    }
    'Sign' {
        Write-Host "  1. Carry $($estate.Transfer.RootExport) into $base\Certs\Root on $name, and $($estate.Transfer.SubExport) into $base\Certs\Sub."
        Write-Host '  2. Do not rename any file. The names are part of the URLs inside every certificate.'
        Write-Host '  3. Shut this machine down.'
        Write-Host "  4. On ${name}: .\Invoke-PkiIssuing.ps1 -Step Install"
    }
    'Install' {
        Write-Host '  1. .\Test-PkiEstate.ps1 -Phase Issuing'
        Write-Host '  2. Invoke-PkiTemplates.ps1. Until then this authority can issue nothing.'
    }
}
