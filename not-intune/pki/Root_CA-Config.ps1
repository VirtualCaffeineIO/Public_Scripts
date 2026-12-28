<#
.SYNOPSIS
    Builds either half of a two-tier AD CS hierarchy: the offline standalone root,
    or the enterprise issuing CA up to the point where its request is ready to sign.

.DESCRIPTION
    Follows the On-Prem PKI build sheets on virtualcaffeine.io:
      -Role Root     [P 2.1] Build Sheet: The Offline Root CA, steps 1 to 8
      -Role Issuing  [P 4.1] Build Sheet: The Issuing CA, steps 1 and 2

    Run it once on each machine with the matching role. The two roles never run on
    the same server. The request that -Role Issuing produces has to be carried to the
    root, signed there, and carried back. That ceremony, and everything after it, is
    done by hand from [P 4.1] steps 3 to 7. Nothing here crosses the air gap.

    Not tested on a live CA since the 2026-12-28 rewrite. Run it in a lab first.

.PARAMETER Role
    Root or Issuing.

.PARAMETER OrgName
    Short organisation name used in both CA common names, for example CatSnackJack.

.PARAMETER DomainDN
    Distinguished name of the forest root domain, for example DC=catsnackjack,DC=com.
    The root is not domain joined, so it cannot discover this.

.PARAMETER PkiHost
    DNS name the CRL and AIA are served from over HTTP, for example pki.catsnackjack.com.

.PARAMETER DataDrive
    Drive letter that holds the CA database and working folders. Default D.

.EXAMPLE
    .\Root_CA-Config.ps1 -Role Root -OrgName CatSnackJack -DomainDN 'DC=catsnackjack,DC=com' -PkiHost pki.catsnackjack.com

.EXAMPLE
    .\Root_CA-Config.ps1 -Role Issuing -OrgName CatSnackJack -DomainDN 'DC=catsnackjack,DC=com' -PkiHost pki.catsnackjack.com
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Root', 'Issuing')]
    [string]$Role,

    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9 \-]*$')]
    [string]$OrgName,

    [Parameter(Mandatory)]
    [ValidatePattern('^(DC=[^,]+)(,DC=[^,]+)+$')]
    [string]$DomainDN,

    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+$')]
    [string]$PkiHost,

    [ValidatePattern('^[A-Za-z]$')]
    [string]$DataDrive = 'D',

    # Root only. Lifetime of the root certificate, in years.
    [ValidateRange(5, 30)]
    [int]$RootValidityYears = 25,

    # Root only. Longest certificate the root will sign, which is the issuing CA's lifetime.
    [ValidateRange(1, 15)]
    [int]$IssuingCAValidityYears = 5,

    # Private enterprise arc for the internal-use policy. Replace the default with your own.
    [ValidatePattern('^\d+(\.\d+)+$')]
    [string]$InternalPolicyOid = '1.2.3.4.1455.67.89.5'
)

$ErrorActionPreference = 'Stop'

$rootCommonName    = "$OrgName Root CA"
$issuingCommonName = "$OrgName Issuing CA"
$policyNotice      = "$OrgName Certificate Authority - Internal Use Only"
$policyPath        = Join-Path $env:windir 'CAPolicy.inf'
$provider          = 'RSA#Microsoft Software Key Storage Provider'

if (-not (Test-Path "${DataDrive}:\")) {
    throw "Drive ${DataDrive}: does not exist. Pass -DataDrive with the volume that will hold the CA database."
}

$isDomainJoined = (Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain

function Invoke-Certutil {
    # certutil reports failure through its exit code, not through a PowerShell error.
    & certutil.exe @args
    if ($LASTEXITCODE -ne 0) {
        throw "certutil $($args -join ' ') failed with exit code $LASTEXITCODE."
    }
}

function Write-CAPolicy {
    param([string[]]$Lines)
    # AD CS setup reads CAPolicy.inf from the Windows folder and nowhere else.
    # ASCII keeps a byte order mark out of the file.
    $Lines | Out-File -FilePath $policyPath -Encoding ASCII
    $signature = Select-String -Path $policyPath -SimpleMatch 'Signature="$Windows NT$"'
    if (-not $signature) {
        throw "$policyPath does not contain the literal signature line. Stopping before setup reads it."
    }
    Get-Content $policyPath
}

# The same policy statement goes into both authorities.
$policyHeader = @(
    '[Version]'
    'Signature="$Windows NT$"'
    ''
    '[PolicyStatementExtension]'
    'Policies = AllIssuancePolicy, InternalPolicy'
    'Critical = FALSE'
    ''
    '[AllIssuancePolicy]'
    'OID = 2.5.29.32.0'
    ''
    '[InternalPolicy]'
    "OID = $InternalPolicyOid"
    "Notice = `"$policyNotice`""
    ''
)

if ($Role -eq 'Root') {

    if ($isDomainJoined) {
        throw 'This machine is domain joined. The offline root is a standalone CA on a workgroup machine.'
    }

    $base = "${DataDrive}:\RootCA"

    # Step 1. Folders.
    foreach ($folder in 'AIA', 'CDP', 'DB', 'Certs', 'CSR') {
        New-Item -ItemType Directory -Path (Join-Path $base $folder) -Force | Out-Null
    }

    # Step 2. CAPolicy.inf, before the role is configured.
    # The two empty sections at the end keep CDP and AIA extensions out of the root's own certificate.
    # The CRL period here matches the registry value set below, so the two never disagree.
    Write-CAPolicy -Lines ($policyHeader + @(
        '[Certsrv_Server]'
        'RenewalKeyLength = 4096'
        'RenewalValidityPeriod = Years'
        "RenewalValidityPeriodUnits = $RootValidityYears"
        'AlternateSignatureAlgorithm = 0'
        'LoadDefaultTemplates = 0'
        'CRLPeriod = Weeks'
        'CRLPeriodUnits = 52'
        'CRLDeltaPeriod = Days'
        'CRLDeltaPeriodUnits = 0'
        ''
        '[CRLDistributionPoint]'
        ''
        '[AuthorityInformationAccess]'
    ))

    # Step 3. Role binaries.
    Install-WindowsFeature -Name ADCS-Cert-Authority -IncludeManagementTools | Out-Null

    # Step 4. The authority. Key length and hash are permanent for the life of this CA.
    Install-AdcsCertificationAuthority `
        -CAType StandaloneRootCA `
        -CACommonName $rootCommonName `
        -CryptoProviderName $provider `
        -KeyLength 4096 `
        -HashAlgorithmName SHA256 `
        -ValidityPeriod Years -ValidityPeriodUnits $RootValidityYears `
        -DatabaseDirectory "$base\DB" `
        -LogDirectory "$base\DB" `
        -Force

    # Step 5. Revocation schedule and the lifetime of what the root signs.
    # 52 weeks with a 6 week overlap makes the root CRL one appointment a year with margin.
    Invoke-Certutil -setreg CA\DSConfigDN "CN=Configuration,$DomainDN"
    Invoke-Certutil -setreg CA\ValidityPeriodUnits $IssuingCAValidityYears
    Invoke-Certutil -setreg CA\ValidityPeriod 'Years'
    Invoke-Certutil -setreg CA\CRLPeriodUnits 52
    Invoke-Certutil -setreg CA\CRLPeriod 'Weeks'
    Invoke-Certutil -setreg CA\CRLOverlapUnits 6
    Invoke-Certutil -setreg CA\CRLOverlapPeriod 'Weeks'
    Invoke-Certutil -setreg CA\CRLDeltaPeriodUnits 0

    # Step 6. Distribution points, before anything is signed. HTTP only: the root is offline
    # and the directory locations a default install writes would be dead links.
    # %3 CA name, %8 CRL name suffix, %9 delta marker, %1 server DNS name, %4 certificate name suffix.
    Invoke-Certutil -setreg CA\CRLPublicationURLs "1:$base\CDP\%3%8%9.crl\n6:http://$PkiHost/pki/%3%8%9.crl"
    Invoke-Certutil -setreg CA\CACertPublicationURLs "1:$base\AIA\%1_%3%4.crt\n2:http://$PkiHost/pki/%1_%3%4.crt"

    # Step 7. Auditing, then the first CRL.
    # AuditFilter records nothing until Audit Object Access (Certification Services) is also
    # enabled in local security policy. That part is set by hand: see [P 2.1] step 7.
    Invoke-Certutil -setreg CA\AuditFilter 127
    Restart-Service CertSvc
    Invoke-Certutil -crl

    # Step 8. Collect what has to leave the machine.
    Copy-Item "$env:windir\System32\CertSrv\CertEnroll\*.crt" "$base\Certs\" -Force

    Write-Host ''
    Write-Host "Root CA '$rootCommonName' is built." -ForegroundColor Green
    Invoke-Certutil -getreg CA\CRLPublicationURLs
    Invoke-Certutil -getreg CA\CACertPublicationURLs
    Get-ChildItem "$base\Certs", "$base\CDP" | Select-Object FullName, Length, LastWriteTime
    Write-Host ''
    Write-Host 'Next, by hand:'
    Write-Host "  1. Enable Audit Object Access for Certification Services in local security policy."
    Write-Host "  2. Copy $base\Certs\*.crt and $base\CDP\*.crl to removable media."
    Write-Host "  3. Place both files on every web server behind http://$PkiHost/pki/ (PKI-IIS_Config.ps1 builds those)."
    Write-Host "  4. Leave this machine on until the issuing CA's request has been signed, then shut it down."
}

if ($Role -eq 'Issuing') {

    if (-not $isDomainJoined) {
        throw 'This machine is not domain joined. The issuing CA is an enterprise subordinate and must be a domain member.'
    }

    $base        = "${DataDrive}:\PKI"
    $requestFile = "$base\CSR\$env:COMPUTERNAME.req"

    # Step 1. Folders and policy file.
    foreach ($folder in 'CDP', 'CSR', 'DB', 'Certs\Root', 'Certs\Sub') {
        New-Item -ItemType Directory -Path (Join-Path $base $folder) -Force | Out-Null
    }

    # No renewal validity, CRL periods or distribution point sections here. A subordinate's
    # lifetime and its own distribution points come from the root that signs it.
    # LoadDefaultTemplates = 0 means this CA starts with nothing published and can issue nothing
    # until templates are added deliberately.
    Write-CAPolicy -Lines ($policyHeader + @(
        '[Certsrv_Server]'
        'RenewalKeyLength = 4096'
        'AlternateSignatureAlgorithm = 0'
        'LoadDefaultTemplates = 0'
    ))

    # Step 2. Install and configure. With no parent CA online this writes a request file
    # and leaves the service stopped until the signed certificate is installed.
    Install-WindowsFeature -Name ADCS-Cert-Authority -IncludeManagementTools | Out-Null

    Install-AdcsCertificationAuthority `
        -CAType EnterpriseSubordinateCA `
        -CACommonName $issuingCommonName `
        -CryptoProviderName $provider `
        -KeyLength 4096 `
        -HashAlgorithmName SHA256 `
        -OutputCertRequestFile $requestFile `
        -DatabaseDirectory "$base\DB" `
        -LogDirectory "$base\DB" `
        -Force

    if (-not (Test-Path $requestFile)) {
        throw "Setup finished but $requestFile was not written."
    }

    Write-Host ''
    Write-Host "Issuing CA '$issuingCommonName' is installed and waiting for its certificate." -ForegroundColor Green
    Get-Item $requestFile | Select-Object FullName, Length, LastWriteTime
    Write-Host ''
    Write-Host 'Next, by hand, from [P 4.1] steps 3 to 7:'
    Write-Host "  1. Carry $requestFile to the root and sign it there (certreq -submit, certutil -resubmit, certreq -retrieve)."
    Write-Host "  2. Bring back the signed certificate, the chain file, the root certificate and a fresh root CRL."
    Write-Host '  3. Trust and publish the root, verify the chain, then certutil -installCert and start the service.'
    Write-Host "  4. Set the validity ceiling, the CRL schedule and the distribution points for http://$PkiHost/pki/."
    Write-Host '  The certificate services service stays stopped until step 3 is done. That is expected.'
}
