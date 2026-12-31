<#
.SYNOPSIS
    Runs every phase, in build order, against stand-ins for the Windows commands.

.DESCRIPTION
    Copies the package to a temporary folder, moves it to drive letters that do not exist, and
    walks six imaginary machines through a build, a year of operation and a renewal. Then it
    compares the commands that were asked for with the commands in the build sheets.

    What this proves: the scripts run end to end, stop where they should, and ask Windows for
    the right things in the right order. What it does not prove: that Windows does them. No
    certificate authority, web server or directory is involved.
#>
#Requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The stand-ins are global, because the phase scripts have to find them.')]
[CmdletBinding()]
param([switch]$ShowLog)

$ErrorActionPreference = 'Stop'
$source = Split-Path -Parent $PSScriptRoot
$work   = Join-Path ([IO.Path]::GetTempPath()) "pki-offline-$([guid]::NewGuid().ToString('N'))"
$kit    = Join-Path $work 'kit'
$labDir = Join-Path $work 'lab'
$script:failures = 0
$saved  = @{}
foreach ($name in 'COMPUTERNAME', 'windir', 'SystemDrive', 'ProgramData') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { Write-Host "  ok    $Name" } else { $script:failures++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}

function Invoke-Phase {
    # Runs one phase script on one machine and returns the commands it asked for.
    param([string]$Machine, [string]$Script, [hashtable]$With = @{})
    Enter-LabMachine $Machine
    $global:Lab.Log.Clear()
    & (Join-Path $kit $Script) @With 6>&1 3>&1 | Out-Null
    $prefix = "$Machine> "
    @($global:Lab.Log | ForEach-Object { $_.Substring($prefix.Length) })
}

function Assert-Command {
    # Every expected command was asked for, in this order. Others may sit between them.
    param([string]$Name, [string[]]$Actual, [string[]]$Expected)
    # One kind of slash on both sides, so this runs on Linux too.
    $Actual   = @($Actual | ForEach-Object { $_.Replace('/', '\') })
    $Expected = @($Expected | ForEach-Object { $_.Replace('/', '\') })
    $at = 0
    foreach ($line in $Expected) {
        while ($at -lt $Actual.Count -and $Actual[$at] -cne $line) { $at++ }
        if ($at -ge $Actual.Count) { Assert-That $Name $false "`n        not found, or out of order: $line"; if ($ShowLog) { $Actual | ForEach-Object { Write-Host "        $_" } }; return }
        $at++
    }
    Assert-That $Name $true
}

function Assert-Stop {
    param([string]$Name, [string]$Match, [scriptblock]$Action)
    $message = ''
    try { & $Action | Out-Null } catch { $message = $_.Exception.Message }
    Assert-That $Name ($message -match $Match) "got: '$message'"
}

function Copy-ByHand {
    # The person with the removable media.
    param([string]$From, [string]$FromPath, [string]$To, [string]$ToPath)
    $target = Join-Path $labDir "$To/P/$ToPath"
    if (-not (Test-Path $target)) { throw "$target should already exist." }
    $origin = Join-Path $labDir "$From/P/$FromPath"
    if (-not $From) { $origin = Join-Path $labDir "transfer/$FromPath" }
    Copy-Item -Path $origin -Destination $target -Force
}

try {
    New-Item -ItemType Directory -Path $kit, $labDir, (Join-Path $labDir 'transfer'), (Join-Path $work 'backup'), (Join-Path $work 'logs') | Out-Null
    Copy-Item (Join-Path $source '*.ps1'), (Join-Path $source '*.psd1') $kit
    $estateFile = Join-Path $kit 'PkiEstate.psd1'
    (Get-Content $estateFile -Raw).Replace("'D:\", "'P:\").Replace("'E:\", "'Q:\").Replace("'C:\", "'W:\") | Set-Content $estateFile
    $common = Join-Path $kit 'PkiCommon.ps1'
    ((Get-Content $common -Raw) + (Get-Content (Join-Path $PSScriptRoot 'support/Overrides.ps1') -Raw)) | Set-Content $common
    . (Join-Path $PSScriptRoot 'support/Stubs.ps1')
    $global:Lab.Root = $labDir
    $env:windir      = 'W:\Windows'
    $env:SystemDrive = 'W:'
    $env:ProgramData = Join-Path $work 'logs'
    New-PSDrive -Name Q -PSProvider FileSystem -Root (Join-Path $labDir 'transfer') -Scope Global | Out-Null
    New-PSDrive -Name S -PSProvider FileSystem -Root $labDir -Scope Global | Out-Null
    New-PSDrive -Name B -PSProvider FileSystem -Root (Join-Path $work 'backup') -Scope Global | Out-Null
    New-Item -ItemType Directory -Path 'B:\pki$' | Out-Null
    foreach ($machine in 'ROOTCA', 'DC01', 'PKI-WEB01', 'PKI-WEB02', 'SUBCA', 'ADMIN01') { Enter-LabMachine $machine }

    Write-Host 'WhatIf changes nothing'
    foreach ($plan in @(
            @{ Script = 'Invoke-PkiRoot.ps1'; Steps = @($null) }
            @{ Script = 'Invoke-PkiWebServer.ps1'; Steps = 'Dns', 'Server', 'RootFiles' }
            @{ Script = 'Invoke-PkiIssuing.ps1'; Steps = 'Request', 'Sign', 'Install' }
            @{ Script = 'Invoke-PkiTemplates.ps1'; Steps = 'Groups', 'Create', 'Export', 'Publish', 'AutoEnroll' }
            @{ Script = 'Invoke-PkiOperations.ps1'; Steps = 'Trust', 'BackupIssuing', 'BackupRoot', 'RootCrl', 'PublishRootCrl' }
            @{ Script = 'Invoke-PkiRenewal.ps1'; Steps = 'Request', 'Sign', 'Install', 'Publish' }
        )) {
        foreach ($step in $plan.Steps) {
            $with = @{ WhatIf = $true }
            if ($step) { $with.Step = $step }
            $before = @(Get-ChildItem $labDir -Recurse -File).Count
            $log    = @(Invoke-Phase 'ANYWHERE' $plan.Script $with)
            Assert-That "$($plan.Script) $step" ($log.Count -eq 0 -and @(Get-ChildItem $labDir -Recurse -File).Count -eq $before) ($log -join '; ')
        }
    }

    Write-Host '[P 2.1] Root'
    Assert-Stop 'refuses the wrong machine' 'runs on ROOTCA' { Invoke-Phase 'SUBCA' 'Invoke-PkiRoot.ps1' }
    $global:Lab.Answers.Add('no')
    Assert-Stop 'stops when the clock is wrong' 'Stopped by the operator' { Invoke-Phase 'ROOTCA' 'Invoke-PkiRoot.ps1' }
    Assert-That 'and had asked for nothing' ($global:Lab.Log.Count -eq 0)
    $log = Invoke-Phase 'ROOTCA' 'Invoke-PkiRoot.ps1'
    Assert-Command 'commands match the sheet' $log @(
        'Install-WindowsFeature ADCS-Cert-Authority'
        "Install-AdcsCertificationAuthority StandaloneRootCA 'CatSnackJack Root CA' 'RSA#Microsoft Software Key Storage Provider' 4096 SHA256 25 Years D:\RootCA\DB"
        'certutil -setreg CA\DSConfigDN CN=Configuration,DC=catsnackjack,DC=com'
        'certutil -setreg CA\ValidityPeriodUnits 5'
        'certutil -setreg CA\ValidityPeriod Years'
        'certutil -setreg CA\CRLPeriodUnits 52'
        'certutil -setreg CA\CRLPeriod Weeks'
        'certutil -setreg CA\CRLOverlapUnits 6'
        'certutil -setreg CA\CRLOverlapPeriod Weeks'
        'certutil -setreg CA\CRLDeltaPeriodUnits 0'
        'certutil -setreg CA\CRLPublicationURLs 1:D:\RootCA\CDP\%3%8%9.crl\n6:http://pki.catsnackjack.com/pki/%3%8%9.crl'
        'certutil -setreg CA\CACertPublicationURLs 1:D:\RootCA\AIA\%1_%3%4.crt\n2:http://pki.catsnackjack.com/pki/%1_%3%4.crt'
        'Stop-Service certsvc'
        'Start-Service certsvc'
        'certutil -setreg CA\AuditFilter 127'
        'auditpol /set /subcategory:{0CCE9221-69AE-11D9-BED3-505054503030} /success:enable /failure:enable'
        'Stop-Service certsvc'
        'Start-Service certsvc'
        'certutil -crl'
    )
    $policy = Get-Content 'W:\Windows\CAPolicy.inf'
    Assert-That 'CAPolicy.inf keeps the literal signature' ($policy -ccontains 'Signature="$Windows NT$"')
    Assert-That 'CAPolicy.inf has the empty extension sections' (($policy -contains '[CRLDistributionPoint]') -and ($policy -contains '[AuthorityInformationAccess]'))
    Assert-That 'both exports are in the transfer folder' ((Test-Path 'Q:\RootExport\ROOTCA_CatSnackJack Root CA.crt') -and (Test-Path 'Q:\RootExport\CatSnackJack Root CA.crl'))
    Assert-Stop 'refuses to run twice' 'already runs a CA' { Invoke-Phase 'ROOTCA' 'Invoke-PkiRoot.ps1' }
    Enter-LabMachine 'ROOTCA'
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase Root 6>$null)
    Assert-That 'verify phase passes' (-not ($result | Where-Object Result -eq 'Fail') -and $result.Count -gt 5) (($result | Where-Object Result -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ')

    Write-Host '[P 3.1] Web servers'
    $log = Invoke-Phase 'DC01' 'Invoke-PkiWebServer.ps1' @{ Step = 'Dns' }
    Assert-Command 'DNS, round robin' $log 'Add-DnsServerResourceRecordA pki.catsnackjack.com 10.10.10.51 00:05:00', 'Add-DnsServerResourceRecordA pki.catsnackjack.com 10.10.10.52 00:05:00'
    Assert-That 'DNS again adds nothing' (@(Invoke-Phase 'DC01' 'Invoke-PkiWebServer.ps1' @{ Step = 'Dns' }).Count -eq 0)
    foreach ($server in 'PKI-WEB01', 'PKI-WEB02') {
        $log = Invoke-Phase $server 'Invoke-PkiWebServer.ps1' @{ Step = 'Server' }
        Assert-Command "$server commands match the sheet" $log @(
            'New-SmbShare PKI D:\PKI catsnackjack\Domain Admins,catsnackjack\SUBCA$'
            'icacls D:\PKI /grant catsnackjack\SUBCA$:(OI)(CI)(M)'
            'Install-WindowsFeature Web-Server'
            'icacls D:\PKI /grant IIS AppPool\DefaultAppPool:(OI)(CI)(RX)'
            'New-WebVirtualDirectory Default Web Site/pki D:\PKI'
            "Set-WebConfigurationProperty /system.webServer/directoryBrowse enabled='True' IIS:\Sites\Default Web Site\pki"
            "Set-WebConfigurationProperty /system.webServer/security/authentication/anonymousAuthentication userName='' IIS:\ Default Web Site/pki"
            "Set-WebConfigurationProperty /system.webServer/security/requestFiltering allowDoubleEscaping='True' IIS:\"
            'Restart-Service W3SVC'
        )
    }
    $log = Invoke-Phase 'PKI-WEB01' 'Invoke-PkiWebServer.ps1' @{ Step = 'Server' }
    Assert-That 'a second run creates no second share or directory' (-not ($log -match '^New-'))
    Assert-Stop 'refuses a machine that is not a web server' 'not one of the web servers' { Invoke-Phase 'ADMIN01' 'Invoke-PkiWebServer.ps1' @{ Step = 'Server' } }
    Invoke-Phase 'ADMIN01' 'Invoke-PkiWebServer.ps1' @{ Step = 'RootFiles' } | Out-Null
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase WebServer 6>$null)
    Assert-That 'verify phase passes' (-not ($result | Where-Object Result -eq 'Fail') -and $result.Count -gt 8) (($result | Where-Object Result -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ')
    $second = Join-Path $labDir 'PKI-WEB02/P/PKI/CatSnackJack Root CA.crl'
    $good   = [IO.File]::ReadAllBytes($second)
    [IO.File]::WriteAllBytes($second, (New-LabCrlByte ([datetime]::UtcNow.AddDays(-400)) ([datetime]::UtcNow.AddDays(-1))))
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase WebServer 6>$null)
    Assert-That 'verify catches one server holding an old list' ([bool]($result | Where-Object { $_.Result -eq 'Fail' -and $_.Check -match 'Every server' }))
    [IO.File]::WriteAllBytes($second, $good)

    Write-Host '[P 4.1] Issuing CA'
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiIssuing.ps1' @{ Step = 'Request' }
    Assert-Command 'request' $log @(
        'Install-WindowsFeature ADCS-Cert-Authority'
        "Install-AdcsCertificationAuthority EnterpriseSubordinateCA 'CatSnackJack Issuing CA' 'RSA#Microsoft Software Key Storage Provider' 4096 SHA256 P:\PKI\CSR\SUBCA.req D:\PKI\DB".Replace('P:', 'D:')
    )
    Assert-That 'CAPolicy.inf has no renewal validity' (-not ((Get-Content 'W:\Windows\CAPolicy.inf') -match 'RenewalValidity|CRLPeriod'))
    Assert-Stop 'sign needs the request to have been carried' 'Carry the request' { Invoke-Phase 'ROOTCA' 'Invoke-PkiIssuing.ps1' @{ Step = 'Sign' } }
    Copy-ByHand 'SUBCA' 'PKI/CSR/SUBCA.req' 'ROOTCA' 'RootCA/CSR'

    $global:Lab.IssueWrongUrl = $true
    Assert-Stop 'refuses a certificate with the wrong location in it' 'cannot be repaired' { Invoke-Phase 'ROOTCA' 'Invoke-PkiIssuing.ps1' @{ Step = 'Sign' } }
    $global:Lab.IssueWrongUrl  = $false
    $global:Lab.SubmitExitCode = 5
    $log = Invoke-Phase 'ROOTCA' 'Invoke-PkiIssuing.ps1' @{ Step = 'Sign' }
    $global:Lab.SubmitExitCode = 0
    Assert-Command 'ceremony, even if a held request returns a nonzero code' $log @(
        'certutil -dump D:\RootCA\CSR\SUBCA.req'
        'certreq -submit -f -config ROOTCA\CatSnackJack Root CA D:\RootCA\CSR\SUBCA.req D:\RootCA\Certs\SUBCA.cer'
        'certutil -resubmit 3'
        'certreq -retrieve -f -config ROOTCA\CatSnackJack Root CA 3 D:\RootCA\Certs\SUBCA.cer D:\RootCA\Certs\SUBCAchain.p7b'
        'certutil -crl'
    )
    Assert-Stop 'install needs the certificate to have been carried' 'Carry SubExport' { Invoke-Phase 'SUBCA' 'Invoke-PkiIssuing.ps1' @{ Step = 'Install' } }
    Copy-ByHand '' 'RootExport/*' 'SUBCA' 'PKI/Certs/Root'
    Copy-ByHand '' 'SubExport/*' 'SUBCA' 'PKI/Certs/Sub'
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiIssuing.ps1' @{ Step = 'Install' }
    Assert-Command 'install' $log @(
        'certutil -addstore -f Root D:\PKI\Certs\Root\ROOTCA_CatSnackJack Root CA.crt'
        'certutil -addstore -f Root D:\PKI\Certs\Root\CatSnackJack Root CA.crl'
        'certutil -dspublish -f D:\PKI\Certs\Root\ROOTCA_CatSnackJack Root CA.crt RootCA'
        'certutil -dspublish -f D:\PKI\Certs\Root\CatSnackJack Root CA.crl ROOTCA CatSnackJack Root CA'
        'certutil -verify -urlfetch D:\PKI\Certs\Sub\SUBCA.cer'
        'certutil -installCert D:\PKI\Certs\Sub\SUBCAchain.p7b'
        'Start-Service certsvc'
        'certutil -store -enterprise NTAuth'
        'certutil -setreg CA\ValidityPeriodUnits 1'
        'certutil -setreg CA\ValidityPeriod Years'
        'certutil -setreg CA\CRLPeriodUnits 1'
        'certutil -setreg CA\CRLPeriod Weeks'
        'certutil -setreg CA\CRLOverlapUnits 3'
        'certutil -setreg CA\CRLOverlapPeriod Days'
        'certutil -setreg CA\CRLDeltaPeriodUnits 0'
        'certutil -setreg CA\AuditFilter 127'
        'auditpol /set /subcategory:{0CCE9221-69AE-11D9-BED3-505054503030} /success:enable /failure:enable'
        'certutil -setreg CA\CRLPublicationURLs 65:D:\PKI\CDP\%3%8%9.crl\n65:\\PKI-WEB01\PKI\%3%8%9.crl\n65:\\PKI-WEB02\PKI\%3%8%9.crl\n6:http://pki.catsnackjack.com/pki/%3%8%9.crl\n79:ldap:///CN=%7%8,CN=%2,CN=CDP,CN=Public Key Services,CN=Services,%6%10'
        'certutil -setreg CA\CACertPublicationURLs 1:C:\Windows\system32\CertSrv\CertEnroll\%1_%3%4.crt\n2:http://pki.catsnackjack.com/pki/%1_%3%4.crt\n2:ldap:///CN=%7,CN=AIA,CN=Public Key Services,CN=Services,%6%11'
        'Stop-Service certsvc'
        'Start-Service certsvc'
        'certutil -crl'
    )
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase Issuing 6>$null)
    $bad = @($result | Where-Object Result -eq 'Fail')
    Assert-That 'verify phase passes' (-not $bad -and $result.Count -gt 12) (($bad | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ')

    Write-Host '[P 5.1] Templates'
    $log = Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Groups' }
    Assert-Command 'groups' $log 'New-ADGroup GRP-PKI-WebServer-Enroll Global Security OU=Groups,DC=catsnackjack,DC=com', 'New-ADGroup GRP-PKI-WebServerShared-Enroll Global Security OU=Groups,DC=catsnackjack,DC=com'
    $builtIn = @($global:Lab.Ad | Where-Object { $_.Name -in 'Workstation', 'User', 'KerberosAuthentication', 'WebServer' })
    Assert-Stop 'export needs the templates to exist' 'is not in this forest' { Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Export' } }
    Assert-Stop 'import needs the exported files' 'Nothing was imported' { Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Import' } }
    $global:Lab.Ad.Clear()
    Assert-Stop 'create needs the built-in templates' 'Nothing was created' { Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Create' } }
    Assert-That 'and creates nothing without them' ($global:Lab.Ad.Count -eq 0)
    foreach ($object in $builtIn) { $global:Lab.Ad.Add($object) }

    $made = @(
        'New-ADObject pKICertificateTemplate CSJComputerAuthentication'
        'Grant CN=CSJComputerAuthentication Domain Computers Read+Enroll+Autoenroll'
        'Grant CN=CSJComputerAuthentication SUBCA$ Read'
        'New-ADObject pKICertificateTemplate CSJUserAuthentication'
        'Grant CN=CSJUserAuthentication Domain Users Read+Enroll+Autoenroll'
        'New-ADObject pKICertificateTemplate CSJDomainController'
        'Grant CN=CSJDomainController Domain Controllers Read+Enroll+Autoenroll'
        'Grant CN=CSJDomainController S-1-5-9 Read+Enroll+Autoenroll'
        'New-ADObject pKICertificateTemplate CSJWebServer'
        'Grant CN=CSJWebServer GRP-PKI-WebServer-Enroll Read+Enroll'
        'New-ADObject pKICertificateTemplate CSJWebServerShared'
        'Grant CN=CSJWebServerShared GRP-PKI-WebServerShared-Enroll Read+Enroll'
    )
    $global:Lab.RightsFail = $true
    Assert-Stop 'a create that cannot set permissions stops' 'refused' { Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Create' } }
    $global:Lab.RightsFail = $false
    $log = @(Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Create' })
    Assert-That 'and the next one finishes that template first' ($log[0] -like 'Grant CN=CSJComputerAuthentication*' -and -not ($log -like 'New-ADObject pKICertificateTemplate CSJComputerAuthentication')) "$($log[0])"
    @($global:Lab.Ad | Where-Object { $_.Name -like 'CSJ*' -or $_.Type -like '*Oid' }) | ForEach-Object { [void]$global:Lab.Ad.Remove($_) }
    Assert-Command 'create, from the built-in templates' (Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Create' }) $made

    # What [P 5.1] steps 2 to 5 ask for, written out here and not read from the scripts.
    $year = 365 * [TimeSpan]::TicksPerDay
    foreach ($want in @(
            @{ Name = 'CSJComputerAuthentication'; Flags = 0x20260; Names = 0x8000000; Enrol = 0x28; Key = 0x6060000; Usage = 'A0'; Limit = 16777215; Purposes = '1.3.6.1.5.5.7.3.2' }
            # Directory name in the subject and user principal name in the alternative name.
            @{ Name = 'CSJUserAuthentication'; Flags = 0x2023A; Names = [int]::MinValue + 0x2000000; Enrol = 0x28; Key = 0x6060000; Usage = '80'; Limit = 2; Purposes = '1.3.6.1.5.5.7.3.2' }
            @{ Name = 'CSJDomainController'; Flags = 0x20060; Names = 0x8400000; Enrol = 0x28; Key = 0x6060000; Usage = 'A0'; Limit = 16777215; Purposes = '1.3.6.1.5.5.7.3.2 1.3.6.1.5.5.7.3.1 1.3.6.1.4.1.311.20.2.2 1.3.6.1.5.2.3.5' }
            @{ Name = 'CSJWebServer'; Flags = 0x20241; Names = 1; Enrol = 0; Key = 0x6060000; Usage = 'A0'; Limit = 16777215; Purposes = '1.3.6.1.5.5.7.3.1' }
            @{ Name = 'CSJWebServerShared'; Flags = 0x20241; Names = 1; Enrol = 2; Key = 0x6060010; Usage = 'A0'; Limit = 16777215; Purposes = '1.3.6.1.5.5.7.3.1' }
        )) {
        $t   = $global:Lab.Ad | Where-Object Name -eq $want.Name
        $bad = @(
            if ($t.flags -ne $want.Flags) { 'flags' }
            if ($t.'msPKI-Certificate-Name-Flag' -ne $want.Names) { 'names' }
            if ($t.'msPKI-Enrollment-Flag' -ne $want.Enrol) { 'enrolment' }
            if ($t.'msPKI-Private-Key-Flag' -ne $want.Key) { 'private key' }
            if ('{0:X2}' -f $t.pKIKeyUsage[0] -ne $want.Usage) { 'key usage' }
            if ("$($t.pKIExtendedKeyUsage)" -ne $want.Purposes -or "$($t.'msPKI-Certificate-Application-Policy')" -ne $want.Purposes) { 'purposes' }
            if ("$($t.'msPKI-RA-Application-Policies')" -ne "msPKI-Asymmetric-Algorithm``PZPWSTR``RSA``msPKI-Hash-Algorithm``PZPWSTR``SHA256``msPKI-Key-Usage``DWORD``$($want.Limit)``") { 'algorithms' }
            if ([BitConverter]::ToInt64($t.pKIExpirationPeriod, 0) -ne -$year) { 'validity' }
            if ([BitConverter]::ToInt64($t.pKIOverlapPeriod, 0) -ne -42 * [TimeSpan]::TicksPerDay) { 'renewal' }
            if ($t.'msPKI-Template-Schema-Version' -ne 4 -or $t.'msPKI-Minimal-Key-Size' -ne 2048 -or $t.'msPKI-RA-Signature' -ne 0) { 'version, key size or signatures' }
            if ("$($t.pKIDefaultCSPs)" -ne '1,Microsoft Software Key Storage Provider') { 'provider' }
        )
        Assert-That "$($want.Name) has the settings in the sheet" ($bad.Count -eq 0) ($bad -join ', ')
    }
    Assert-That 'the built-in templates were not touched' (($global:Lab.Ad | Where-Object Name -eq 'User').'msPKI-Certificate-Name-Flag' -eq -1509949440)

    Write-Host '        and the other way, export and import'
    Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Export' } | Out-Null
    $files = @(Get-ChildItem (Join-Path $kit 'templates') -Filter *.json)
    Assert-That 'export writes five files' ($files.Count -eq 5)
    Assert-That 'no identifier from the source forest is in them' (-not (Select-String -Path $files.FullName -Pattern 'Cert-Template-OID' -SimpleMatch))

    $original = @{}
    foreach ($object in $global:Lab.Ad) { $original[$object.Name] = $object }
    $global:Lab.Ad.Clear()
    $web  = Join-Path $kit 'templates/CSJWebServer.json'
    $text = Get-Content $web -Raw
    $edit = $text | ConvertFrom-Json
    $edit.Attributes.pKIExtendedKeyUsage = @('1.3.6.1.5.5.7.3.1', '1.3.6.1.5.5.7.3.2')
    $edit | ConvertTo-Json -Depth 5 | Set-Content $web
    Assert-Stop 'import refuses a tampered web server template' 'become anyone' { Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Import' } }
    Assert-That 'and creates none of the others' ($global:Lab.Ad.Count -eq 0)
    $text | Set-Content $web
    Assert-Command 'import' (Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Import' }) $made
    $lost = @(foreach ($copy in $global:Lab.Ad | Where-Object Type -eq 'pKICertificateTemplate') {
            foreach ($property in $original[$copy.Name].PSObject.Properties | Where-Object { $_.Name -match 'PKI' -and $_.Name -ne 'msPKI-Cert-Template-OID' }) {
                if ("$($property.Value)" -ne "$($copy.($property.Name))" -or ($property.Value).GetType() -ne ($copy.($property.Name)).GetType()) { "$($copy.Name) $($property.Name)" }
            }
        })
    Assert-That 'every attribute survives export and import, type included' ($lost.Count -eq 0) ($lost -join ', ')
    Assert-That 'each has a new identifier under this forest' (@($global:Lab.Ad | Where-Object Type -eq 'pKICertificateTemplate' | Where-Object { $_.'msPKI-Cert-Template-OID' -like '1.3.6.1.4.1.311.21.8.1.2.3.*' }).Count -eq 5)
    Assert-That 'a second import changes nothing' (@(Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Import' }).Count -eq 0)
    foreach ($object in $builtIn) { $global:Lab.Ad.Add($object) }
    Assert-That 'nor does create after it' (@(Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Create' }).Count -eq 0)
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiTemplates.ps1' @{ Step = 'Publish' }
    Assert-That 'publishes exactly five' ($log.Count -eq 5 -and $global:Lab.Published.Count -eq 5)
    $log = Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'AutoEnroll' }
    Assert-Command 'automatic enrolment' $log @(
        'New-GPO PKI - Certificate Autoenrollment'
        'Set-GPRegistryValue HKLM\SOFTWARE\Policies\Microsoft\Cryptography\AutoEnrollment AEPolicy=7'
        'Set-GPRegistryValue HKCU\SOFTWARE\Policies\Microsoft\Cryptography\AutoEnrollment AEPolicy=7'
        'New-GPLink PKI - Certificate Autoenrollment DC=catsnackjack,DC=com'
    )
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase Templates 6>$null)
    Assert-That 'verify phase passes' (-not ($result | Where-Object Result -eq 'Fail') -and $result.Count -eq 11) (($result | Where-Object Result -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ')
    $open = $global:Lab.Ad | Where-Object Name -eq 'CSJWebServer'
    $open.Rules.Add([pscustomobject]@{ AccessControlType = 'Allow'; ActiveDirectoryRights = 0x100; ObjectType = [guid]'0e10c968-78fb-11d2-90d4-00c04f79dc55'; IdentityReference = [pscustomobject]@{ Value = 'S-1-5-11' } })
    $global:Lab.Published += 'User'
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase Templates 6>$null | Where-Object Result -eq 'Fail')
    Assert-That 'verify catches enrolment opened to everyone, and an extra template' ($result.Count -eq 2) (($result | ForEach-Object { $_.Detail }) -join '; ')
    $open.Rules.RemoveAt($open.Rules.Count - 1)
    $system = { $global:Lab.Ad | Where-Object { $_.Name -like 'CSJ*' -and ($_.Rules | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-18' }) } }
    Assert-That 'SYSTEM is on none of the five, so no computer enrols unless it may' (@(& $system).Count -eq 0)
    $many = $open.Rules.Count
    $open.Rules.Add([pscustomobject]@{ AccessControlType = 'Allow'; ActiveDirectoryRights = 0xF01FF; ObjectType = [guid]::Empty; IdentityReference = [pscustomobject]@{ Value = 'S-1-5-18' } })
    $global:Lab.Published = @($global:Lab.Published | Where-Object { $_ -ne 'User' })
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase Templates 6>$null | Where-Object Result -eq 'Fail')
    Assert-That 'verify catches a template that SYSTEM can use' ($result.Count -eq 1 -and $result[0].Detail -like 'SYSTEM can*') (($result | ForEach-Object { $_.Detail }) -join '; ')
    Invoke-Phase 'ADMIN01' 'Invoke-PkiTemplates.ps1' @{ Step = 'Create' } | Out-Null
    Assert-That 'and create again takes SYSTEM off and nothing else' (@(& $system).Count -eq 0 -and $open.Rules.Count -eq $many)

    Write-Host '[P 6.1] Operations'
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiOperations.ps1' @{ Step = 'Trust' }
    Assert-Command 'trust' $log @(
        'New-GPO PKI - Root and Issuing CA Trust'
        'Set-GPPrefRegistryValue Computer Update HKLM\SOFTWARE\Microsoft\SystemCertificates\ROOT\Certificates\<thumbprint> Blob Binary'
        'Set-GPPrefRegistryValue Computer Update HKLM\SOFTWARE\Microsoft\SystemCertificates\CA\Certificates\<thumbprint> Blob Binary'
        'New-GPLink PKI - Root and Issuing CA Trust DC=catsnackjack,DC=com'
    )
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiOperations.ps1' @{ Step = 'BackupIssuing' }
    Assert-Command 'issuing CA backup' $log 'Backup-CARoleService C:\CA-Backup protected=True', 'reg export HKLM\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration C:\CA-Backup\CertSvc-Configuration.reg /y'
    Assert-That 'the Database folder survives the copy' (Test-Path "B:\pki`$\SUBCA\$(Get-Date -Format yyyy-MM-dd)\Database\certbkxp.dat")
    $log = Invoke-Phase 'ROOTCA' 'Invoke-PkiOperations.ps1' @{ Step = 'BackupRoot' }
    Assert-Command 'root backup' $log 'Backup-CARoleService D:\RootCA\Backup protected=True', 'reg export HKLM\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration D:\RootCA\Backup\CertSvc-Configuration.reg /y'
    Assert-Command 'yearly root list' (Invoke-Phase 'ROOTCA' 'Invoke-PkiOperations.ps1' @{ Step = 'RootCrl' }) 'certutil -crl'
    $log = Invoke-Phase 'ADMIN01' 'Invoke-PkiOperations.ps1' @{ Step = 'PublishRootCrl' }
    Assert-Command 'and its publication' $log 'certutil -dspublish -f E:\RootExport\CatSnackJack Root CA.crl ROOTCA CatSnackJack Root CA'
    Enter-LabMachine 'SUBCA'
    $result = @(& (Join-Path $kit 'Test-PkiEstate.ps1') -Phase Operations 6>$null)
    Assert-That 'verify phase passes' (-not ($result | Where-Object Result -eq 'Fail') -and $result.Count -gt 10) (($result | Where-Object Result -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ')

    Write-Host '[P 6.2] Renewal'
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiRenewal.ps1' @{ Step = 'Request' }
    Assert-Command 'request, existing key' $log 'certutil -CAInfo', 'Stop-Service certsvc', 'certutil -renewCert ReuseKeys'
    Copy-ByHand 'SUBCA' 'PKI/CSR/SUBCA-renewal.req' 'ROOTCA' 'RootCA/CSR'
    $log = Invoke-Phase 'ROOTCA' 'Invoke-PkiRenewal.ps1' @{ Step = 'Sign' }
    Assert-Command 'ceremony' $log @(
        'certreq -submit -f -config ROOTCA\CatSnackJack Root CA D:\RootCA\CSR\SUBCA-renewal.req D:\RootCA\Certs\SUBCA-renewal.cer'
        'certutil -resubmit 4'
        'certreq -retrieve -f -config ROOTCA\CatSnackJack Root CA 4 D:\RootCA\Certs\SUBCA-renewal.cer D:\RootCA\Certs\SUBCA-renewalchain.p7b'
        'certutil -crl'
    )
    Copy-ByHand '' 'RootExport/*' 'SUBCA' 'PKI/Certs/Root'
    Copy-ByHand '' 'SubExport/*' 'SUBCA' 'PKI/Certs/Sub'
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiRenewal.ps1' @{ Step = 'Install' }
    Assert-Command 'install' $log 'certutil -installCert D:\PKI\Certs\Sub\SUBCA-renewal.cer', 'Start-Service certsvc', 'certutil -CAInfo'
    $log = Invoke-Phase 'SUBCA' 'Invoke-PkiRenewal.ps1' @{ Step = 'Publish' }
    Assert-Command 'publish' $log 'certutil -dspublish -f D:\PKI\Certs\Sub\SUBCA-renewal.cer SubCA', 'certutil -store -enterprise NTAuth', 'certutil -crl'
    $log = @(Invoke-Phase 'SUBCA' 'Invoke-PkiOperations.ps1' @{ Step = 'Trust' }) -match '^Set-GPPref|^New-'
    Assert-That 'trust again adds only the renewed certificate' ($log.Count -eq 1 -and $log[0] -match '\\CA\\') ($log -join '; ')
    foreach ($server in 'PKI-WEB01', 'PKI-WEB02') {
        $served = @(Get-ChildItem (Join-Path $labDir "$server/P/PKI") -Filter 'SUBCA*.crt')
        Assert-That "$server has the old and the new certificate file" ($served.Count -eq 2) ($served.Name -join ', ')
    }
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    foreach ($letter in 'P', 'Q', 'W', 'S', 'B') { Remove-PSDrive $letter -Force -Scope Global -ErrorAction SilentlyContinue }
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures) { Write-Host "$script:failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'The offline run passed. Nothing here touched a real certificate authority.' -ForegroundColor Green
exit 0
