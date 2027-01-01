<#
.SYNOPSIS
    The verify phase. Reads, reports, changes nothing.

.DESCRIPTION
    Repeats the end-to-end test of each build sheet in the On-Prem PKI series on
    virtualcaffeine.io, against the values in PkiEstate.psd1.

      -Phase Config      Any machine. The estate file, and any template JSON files.
      -Phase Readiness   Before anything is built, on a domain member with the ActiveDirectory
                         module, as the account that will do the building.
      -Phase Root        On the root. [P 2.1]
      -Phase WebServer   On a domain machine that is not a web server. [P 3.1]
      -Phase Issuing     On the issuing CA. [P 4.1], and [P 6.2] after a renewal.
      -Phase Templates   Where the ActiveDirectory module is. [P 5.1]
      -Phase Client      On an ordinary domain member. [P 5.1] and [P 6.1]
      -Phase Operations  On the issuing CA, monthly. [P 6.1]

    Each check returns an object with Phase, Check, Result and Detail. Result is Pass, Fail,
    or Look, which means a person has to decide. Exit code is 1 when anything failed.

    It reads certificates and revocation lists itself instead of searching certutil's
    output, which changes with the language of the server.

    Two things it cannot tell you: that a revocation reaches a client, and that a backup
    restores. The sheets have a test for each.

    Every phase but Config has run for real, on the Azure builds README.md lists.

.PARAMETER Phase
    Config, Readiness, Root, WebServer, Issuing, Templates, Client or Operations.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER TemplatePath
    Folder that holds the exported template JSON files. Used by -Phase Config.

.EXAMPLE
    .\Test-PkiEstate.ps1 -Phase Issuing

.EXAMPLE
    .\Test-PkiEstate.ps1 -Phase Operations | Where-Object Result -ne 'Pass'
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Config', 'Readiness', 'Root', 'WebServer', 'Issuing', 'Templates', 'Client', 'Operations')]
    [string]$Phase,

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1'),

    [string]$TemplatePath = (Join-Path $PSScriptRoot 'templates')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')

$script:PkiResult = New-Object System.Collections.Generic.List[object]

function Add-PkiResult {
    param([string]$Check, [ValidateSet('Pass', 'Fail', 'Look')][string]$Result, [string]$Detail)
    $script:PkiResult.Add([pscustomobject]@{ Phase = $Phase; Check = $Check; Result = $Result; Detail = $Detail })
}

function Test-PkiItem {
    # Runs one check. The script block returns nothing when all is well, or one string per
    # problem. An error is a failed check, not the end of the run.
    param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][scriptblock]$Test, [string]$Detail)
    try { $problems = @(& $Test | Where-Object { $_ }) } catch { $problems = @($_.Exception.Message) }
    if ($problems) { Add-PkiResult $Check 'Fail' ($problems -join ' ') } else { Add-PkiResult $Check 'Pass' $Detail }
}

function Test-PkiCaSetting {
    param([Parameter(Mandatory)][string]$CommonName, [Parameter(Mandatory)][System.Collections.IDictionary]$Expected)
    Test-PkiItem 'Registry settings' {
        foreach ($name in $Expected.Keys) {
            $actual = Get-PkiCaValue -CommonName $CommonName -Name $name
            if ("$actual" -ne "$($Expected[$name])") { "$name is '$actual', not '$($Expected[$name])'." }
        }
    }
}

function Test-PkiKey {
    param([Parameter(Mandatory)]$Certificate, [Parameter(Mandatory)][string]$Authority)
    Test-PkiItem 'Key and signature' {
        $key  = Get-PkiKeySetting -Estate $estate -Authority $Authority
        $size = 0
        # Identifiers, because the friendly names are not the same on every version of Windows.
        if ($Certificate.PublicKey.Oid.Value -ne $key.KeyOid) { "The key type is $($Certificate.PublicKey.Oid.Value), and $($key.Text) is $($key.KeyOid)." }
        elseif ($key.KeyOid -ne '1.2.840.113549.1.1.1') { $size = 8 * $Certificate.PublicKey.EncodedKeyValue.RawData.Length }
        # Counted from the modulus. PowerShell cannot always read KeySize on the class Windows
        # hands back.
        else { $size = 8 * [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($Certificate).ExportParameters($false).Modulus.Length }
        if ($size -and $size -ne $key.KeyLength) { "The key is $size bit, not $($key.KeyLength)." }
        if ($Certificate.SignatureAlgorithm.Value -ne $key.SignatureOid) { "The signature algorithm is $($Certificate.SignatureAlgorithm.Value), not $($key.SignatureOid)." }
    }
}

function Test-PkiCrlFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Label, [int]$ExpectedDays)
    Test-PkiItem "$Label is current" {
        $dates = Get-PkiCrlDate -Path $Path
        $now   = (Get-Date).ToUniversalTime()
        if ($dates.ThisUpdate -gt $now) { "It starts at $($dates.ThisUpdate.ToString('u')), which has not come yet." }
        if (-not $dates.NextUpdate) { 'It has no NextUpdate.'; return }
        if ($dates.NextUpdate -le $now) { "It expired at $($dates.NextUpdate.ToString('u'))." }
        # The CA dates a list slightly early, so allow a day either way.
        if ($ExpectedDays -and [math]::Abs(($dates.NextUpdate - $dates.ThisUpdate).TotalDays - $ExpectedDays) -gt 1.5) {
            "It lasts $([math]::Round(($dates.NextUpdate - $dates.ThisUpdate).TotalDays)) days, not $ExpectedDays."
        }
    } -Detail $(try { "NextUpdate $((Get-PkiCrlDate -Path $Path).NextUpdate.ToString('yyyy-MM-dd'))" } catch { '' })
}

function Test-PkiAudit {
    Test-PkiItem 'Audit policy' {
        # Column 5 of the CSV is the setting. Its text is in the language of the machine, so
        # anything but the English words for it is shown for a person to read.
        $rows = @(& auditpol.exe /get '/subcategory:{0CCE9221-69AE-11D9-BED3-505054503030}' /r | Where-Object { $_ -match '0CCE9221' })
        if ($LASTEXITCODE -ne 0 -or -not $rows) { 'The Certification Services audit setting could not be read. Run this elevated.'; return }
        $setting = ($rows[0] -split ',')[4]
        if ("$setting".Trim() -eq 'Success and Failure') { return }
        Add-PkiResult 'Audit policy setting' 'Look' "Certification Services reads '$setting'. It must include success and failure."
    }
}

function Get-PkiPublishedFile {
    # Fetches one file over HTTP and returns the local copy.
    param([Parameter(Mandatory)][string]$Server, [Parameter(Mandatory)][string]$Name)
    $url  = "$(Get-PkiBaseUrl -Estate $estate -Server $Server)/$([uri]::EscapeDataString($Name))"
    $file = Join-Path $script:PkiDownload "$Server-$Name"
    Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing
    $file
}

function Test-PkiPublished {
    # Each web server on its own, then the shared name. One bad server behind a name that
    # still answers is the state two servers can hide.
    param([Parameter(Mandatory)][string[]]$Name)
    foreach ($item in $Name) {
        $hashes = @{}
        foreach ($server in @($estate.Web.Servers | ForEach-Object { $_.Name }) + $estate.Web.PkiHost) {
            Test-PkiItem "$server serves $item" { $hashes[$server] = (Get-FileHash -LiteralPath (Get-PkiPublishedFile -Server $server -Name $item)).Hash }
        }
        Test-PkiItem "Every server has the same $item" {
            if (@($hashes.Values | Select-Object -Unique).Count -ne 1) { 'The copies differ, or none was served.' }
        }
        if ($item -like '*.crl') {
            $copy = Join-Path $script:PkiDownload "$($estate.Web.PkiHost)-$item"
            if (Test-Path -LiteralPath $copy) { Test-PkiCrlFile -Path $copy -Label $item }
        }
    }
}

function Test-PkiChain {
    param([Parameter(Mandatory)]$Certificate, [string]$Label)
    Test-PkiItem "$Label builds a chain with revocation checking" { Get-PkiChainProblem -Estate $estate -Certificate $Certificate }
}

function Test-PkiConfigPhase {
    $problems = @(Get-PkiEstateProblem -Estate (Import-PowerShellDataFile -LiteralPath $ConfigPath))
    foreach ($problem in $problems) { Add-PkiResult 'Estate file' 'Fail' $problem }
    if ($problems) { return }
    Add-PkiResult 'Estate file' 'Pass' $ConfigPath
    if ($estate.Organisation.PolicyOid -eq '1.2.3.4.1455.67.89.5') {
        Add-PkiResult 'Policy identifier' 'Look' 'Still the Microsoft sample number. Use one under your own arc in production.'
    }
    if ($estate.Azure.SubscriptionId) {
        $test = -not $estate.Azure.SubnetId
        Test-PkiItem 'Azure section' { Get-PkiAzureProblem -Estate $estate -NewTestForest:$test } -Detail $(if ($test) { 'For a new test forest, because SubnetId is empty.' } else { 'For an existing domain.' })
    }
    foreach ($template in $estate.Templates) {
        $file = Join-Path $TemplatePath "$($template.Name).json"
        if (-not (Test-Path -LiteralPath $file)) { Add-PkiResult "Template $($template.Name)" 'Look' 'Not exported yet.'; continue }
        Test-PkiItem "Template $($template.Name)" {
            Get-PkiTemplateProblem -Expected $template -KeyType $keyType -MaxYears $estate.IssuingCA.MaxIssuedYears `
                -Definition (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json)
        }
    }
}

function Test-PkiReadinessPhase {
    Assert-PkiMachine -Estate $estate -Membership Domain
    Import-Module ActiveDirectory
    Test-PkiItem 'Rights to build an enterprise CA' {
        # Microsoft documents both groups for installing an enterprise CA.
        $groups = @(Get-PkiTokenGroupSid)
        if (-not ($groups -match '^S-1-5-21-\d+-\d+-\d+-519$')) { 'This account is not in Enterprise Admins.' }
        if (-not ($groups -match '^S-1-5-21-\d+-\d+-\d+-512$')) { 'This account is not in Domain Admins.' }
    }
    # Here and not only when the CA is made, because the root is built and signed for in between.
    if ($keyType -eq 'ML-DSA') { Test-PkiItem 'Windows can do ML-DSA' { Confirm-PkiKeySupport -Estate $estate } }
    Test-PkiItem 'Forest root' {
        $actual = (Get-ADRootDSE).rootDomainNamingContext
        if ($actual -ne $estate.Directory.ForestRootDN) { "The forest root is $actual. The estate file says $($estate.Directory.ForestRootDN)." }
    }
    # Changes are written to the nearest domain controller and read from it. A machine in no
    # site, or in a site with no domain controller, can be sent to one across the world.
    $near = Get-PkiDomainController -Which Nearest
    if ($near.OwnSite -and $near.OwnSite -eq $near.Site) { Add-PkiResult 'Nearest domain controller' 'Pass' "$($near.Name), in site $($near.Site)" }
    elseif ($near.OwnSite) { Add-PkiResult 'Nearest domain controller' 'Look' "$($near.Name) is in site $($near.Site) and this machine is in $($near.OwnSite). If there is a domain controller in Azure, give its site this subnet in Active Directory Sites and Services." }
    else { Add-PkiResult 'Nearest domain controller' 'Look' "It uses $($near.Name), but its subnet belongs to no site. Add the subnet in Active Directory Sites and Services, or changes may go to a distant domain controller." }
    foreach ($item in @(@{ Check = 'Folder for the enrolment groups'; DN = $estate.Directory.GroupPath }, @{ Check = 'Where the policies are linked'; DN = $estate.Directory.GpoLinkTarget })) {
        Test-PkiItem $item.Check {
            if (-not (Get-ADObject -LDAPFilter '(objectClass=*)' -SearchBase $item.DN -SearchScope Base)) { "$($item.DN) does not exist." }
        } -Detail $item.DN
    }
    $others = @(Get-ADObject -LDAPFilter '(objectClass=pKIEnrollmentService)' -SearchBase "CN=Enrollment Services,$(Get-PkiServicesDN -Estate $estate)" |
            ForEach-Object { $_.Name } | Where-Object { $_ -ne $estate.IssuingCA.CommonName })
    if ($others) { Add-PkiResult 'Other certificate authorities' 'Look' "This forest already has $($others -join ', '). The new authority is added beside it, and automatic enrolment applies to everything the policy reaches." }
    else { Add-PkiResult 'Other certificate authorities' 'Pass' 'None.' }
    $wanted = @($estate.Web.Servers | ForEach-Object { $_.Address })
    $actual = @(Resolve-DnsName -Name $estate.Web.PkiHost -Type A -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress } | ForEach-Object { $_.IPAddress })
    $wrong  = @($actual | Where-Object { $_ -notin $wanted })
    if ($wrong) { Add-PkiResult 'Distribution name' 'Look' "$($estate.Web.PkiHost) already points at $($wrong -join ', '). The new records are added beside it, which breaks revocation checking for some clients." }
    else { Add-PkiResult 'Distribution name' 'Pass' "$($estate.Web.PkiHost) is free or already right." }
    if (Test-Path $estate.Backup.Share) { Add-PkiResult 'Backup share' 'Pass' $estate.Backup.Share }
    else { Add-PkiResult 'Backup share' 'Look' "$($estate.Backup.Share) cannot be reached, so the issuing CA cannot be backed up." }
}

function Test-PkiRootPhase {
    $root = $estate.RootCA
    Assert-PkiMachine -Estate $estate -ComputerName $root.ComputerName -Membership Workgroup
    $certificate = Get-PkiCaCertificate -CommonName $root.CommonName
    Test-PkiItem 'Root certificate' {
        if ($certificate.GetNameInfo('SimpleName', $false) -ne $root.CommonName) { "The subject is '$($certificate.Subject)'." }
        if ([math]::Abs(($certificate.NotBefore.AddYears($root.ValidityYears) - $certificate.NotAfter).TotalDays) -gt 2) { "It ends $($certificate.NotAfter), not after $($root.ValidityYears) years." }
        if (@($certificate.Extensions | Where-Object { $_.Oid.Value -in '2.5.29.31', '1.3.6.1.5.5.7.1.1' })) { 'It carries a distribution point extension. The root''s own certificate should have none.' }
    } -Detail "NotAfter $($certificate.NotAfter.ToString('yyyy-MM-dd'))"
    Test-PkiKey -Certificate $certificate -Authority Root
    Test-PkiCaSetting -CommonName $root.CommonName -Expected ([ordered]@{
            DSConfigDN          = "CN=Configuration,$($estate.Directory.ForestRootDN)"
            ValidityPeriodUnits = $estate.IssuingCA.ValidityYears; ValidityPeriod = 'Years'
            CRLPeriodUnits      = $root.CrlPeriodWeeks; CRLPeriod = 'Weeks'
            CRLOverlapUnits     = $root.CrlOverlapWeeks; CRLOverlapPeriod = 'Weeks'
            CRLDeltaPeriodUnits = 0
            AuditFilter         = 127
        })
    Test-PkiAudit
    foreach ($file in Get-PkiFile -Folder "$($root.Folder)\CDP" -Filter '*.crl') {
        Test-PkiCrlFile -Path $file.FullName -Label $file.Name -ExpectedDays (7 * ($root.CrlPeriodWeeks + $root.CrlOverlapWeeks))
    }
    Test-PkiItem 'Files ready to carry' {
        foreach ($filter in '*.crt', '*.crl') { Get-PkiFile -Folder $estate.Transfer.RootExport -Filter $filter | Out-Null }
    }
}

function Test-PkiWebServerPhase {
    Test-PkiItem "$($estate.Web.PkiHost) resolves" {
        $expected = @($estate.Web.Servers | ForEach-Object { $_.Address })
        if ($estate.Dns.Mode -eq 'LoadBalancer') { $expected = @($estate.Dns.LoadBalancerAddress) }
        $actual = @(Resolve-DnsName -Name $estate.Web.PkiHost -Type A | Where-Object { $_.IPAddress } | ForEach-Object { $_.IPAddress })
        foreach ($address in $expected) { if ($address -notin $actual) { "$address is missing." } }
        foreach ($address in $actual) { if ($address -notin $expected) { "$address is not in the estate file." } }
    }
    $names = "$($estate.RootCA.ComputerName)_$($estate.RootCA.CommonName).crt", "$($estate.RootCA.CommonName).crl"
    Test-PkiPublished -Name $names
    Test-PkiItem 'The served list was signed by the served root' {
        $crt, $crl = $names | ForEach-Object { Join-Path $script:PkiDownload "$($estate.Web.PkiHost)-$_" }
        & certutil.exe -verify $crl $crt | Out-Null
        if ($LASTEXITCODE -ne 0) { "certutil -verify returned $LASTEXITCODE." }
    }
}

function Test-PkiIssuingPhase {
    $issuing = $estate.IssuingCA
    Assert-PkiMachine -Estate $estate -ComputerName $issuing.ComputerName -Membership Domain
    Test-PkiItem 'Certificate services is running' { if ((Get-Service certsvc).Status -ne 'Running') { 'It is not.' } }
    $certificate = Get-PkiCaCertificate -CommonName $issuing.CommonName
    Test-PkiItem 'Issuing CA certificate' { Get-PkiIssuedCaProblem -Estate $estate -Certificate $certificate } -Detail "NotAfter $($certificate.NotAfter.ToString('yyyy-MM-dd'))"
    Test-PkiKey -Certificate $certificate -Authority Issuing
    Test-PkiChain -Certificate $certificate -Label 'Issuing CA certificate'
    Test-PkiItem 'Published for logon (NTAuth)' {
        if (-not (Get-PkiRegistryValue -Path "HKLM:\SOFTWARE\Microsoft\EnterpriseCertificates\NTAuth\Certificates\$($certificate.Thumbprint)" -Name Blob)) { 'The certificate is not in the NTAuth store on this machine. Run gpupdate and look again.' }
    }
    Test-PkiCaSetting -CommonName $issuing.CommonName -Expected ([ordered]@{
            ValidityPeriodUnits = $issuing.MaxIssuedYears; ValidityPeriod = 'Years'
            CRLPeriodUnits      = $issuing.CrlPeriodWeeks; CRLPeriod = 'Weeks'
            CRLOverlapUnits     = $issuing.CrlOverlapDays; CRLOverlapPeriod = 'Days'
            CRLDeltaPeriodUnits = 0
            AuditFilter         = 127
        })
    Test-PkiAudit
    foreach ($file in Get-PkiFile -Folder "$($issuing.Folder)\CDP" -Filter '*.crl') {
        Test-PkiCrlFile -Path $file.FullName -Label $file.Name -ExpectedDays (7 * $issuing.CrlPeriodWeeks + $issuing.CrlOverlapDays)
    }
    $names = @(Get-PkiFile -Folder "$env:windir\System32\CertSrv\CertEnroll" -Filter '*.crt') +
             @(Get-PkiFile -Folder "$($issuing.Folder)\CDP" -Filter '*.crl') | ForEach-Object { $_.Name }
    Test-PkiPublished -Name $names

    # Half the certificate's life, less whatever it signs for, is when renewal is due.
    $half = $certificate.NotBefore.AddDays(($certificate.NotAfter - $certificate.NotBefore).TotalDays / 2)
    $state = 'Pass'
    if ((Get-Date) -ge $half.AddDays(-90)) { $state = 'Look' }
    if ((Get-Date) -ge $certificate.NotAfter.AddYears(-$issuing.MaxIssuedYears)) { $state = 'Fail' }
    Add-PkiResult 'Renewal date' $state "Renew the issuing CA by $($half.ToString('yyyy-MM-dd')). [P 6.2]"
}

function Test-PkiTemplatesPhase {
    Import-Module ActiveDirectory
    $services = Get-PkiServicesDN -Estate $estate
    Test-PkiItem 'Published templates' {
        $ca = Get-ADObject -Identity "CN=$($estate.IssuingCA.CommonName),CN=Enrollment Services,$services" -Properties certificateTemplates
        $wanted = @($estate.Templates | ForEach-Object { $_.Name })
        foreach ($name in $wanted) { if ($name -notin $ca.certificateTemplates) { "$name is not published." } }
        foreach ($name in $ca.certificateTemplates) { if ($name -notin $wanted) { "$name is published and is not in the estate file." } }
    }
    foreach ($template in $estate.Templates) {
        $object = Get-PkiDirectoryTemplate -Estate $estate -TemplateName $template.Name
        if (-not $object) { Add-PkiResult "Template $($template.Name)" 'Fail' 'Not in the directory.'; continue }
        Test-PkiItem "Template $($template.Name)" {
            Get-PkiTemplateProblem -Expected $template -KeyType $keyType -MaxYears $estate.IssuingCA.MaxIssuedYears -Definition (ConvertTo-PkiTemplateDefinition -TemplateObject $object)
        }
        Test-PkiItem "Who can enrol for $($template.Name)" {
            $wanted = @($template.Rights | Where-Object { 'Enroll' -in $_.Rights } | ForEach-Object { (Resolve-PkiAccount -Estate $estate -Account $_.Account).Value })
            $actual = @(Get-PkiTemplateEnroller -TemplateObject $object)
            foreach ($sid in $wanted) { if ($sid -notin $actual) { "$sid should be able to and cannot." } }
            foreach ($sid in $actual) {
                # Computers do automatic enrolment as SYSTEM and weigh these permissions themselves.
                if ($sid -eq 'S-1-5-18') { 'SYSTEM can, so every computer asks for a certificate by itself. Run Invoke-PkiTemplates.ps1 -Step Create again, which takes that away.'; continue }
                # Domain Admins and Enterprise Admins hold full control by default.
                if ($sid -notin $wanted -and $sid -notmatch '^S-1-5-21-.+-(512|519)$') { "$sid can and is not in the estate file." }
            }
        }
    }
}

function Test-PkiClientPhase {
    Assert-PkiMachine -Estate $estate -Membership Domain
    $byName = { param($Store, $CommonName) @(Get-PkiStoreCertificate -Store $Store | Where-Object { $_.GetNameInfo('SimpleName', $false) -eq $CommonName }) }
    Test-PkiItem 'Root is trusted' { if (-not (& $byName 'Root' $estate.RootCA.CommonName)) { 'It is not in the Trusted Root store.' } }
    Test-PkiItem 'Issuing CA is known' { if (-not (& $byName 'CA' $estate.IssuingCA.CommonName)) { 'It is not in the Intermediate store.' } }
    if ($keyType -ne 'ML-DSA') {
        Test-PkiItem 'Automatic enrolment policy' {
            $value = Get-PkiRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Cryptography\AutoEnrollment' -Name AEPolicy
            if ($value -ne 7) { "AEPolicy is '$value', not 7." }
        }
    }
    $own = @(Get-PkiStoreCertificate -Store My | Where-Object { $_.GetNameInfo('SimpleName', $true) -eq $estate.IssuingCA.CommonName -and $_.NotAfter -gt (Get-Date) })
    Test-PkiItem 'This computer has a certificate' { if (-not $own) { "None from $($estate.IssuingCA.CommonName) in the computer store.$(if ($keyType -eq 'ML-DSA') { ' With ML-DSA nothing arrives by itself. Request one first: certreq -enroll -machine, then the name of a computer template.' })" } }
    foreach ($certificate in $own) { Test-PkiChain -Certificate $certificate -Label "Certificate $($certificate.Thumbprint.Substring(0, 8))" }
}

function Test-PkiOperationsPhase {
    Assert-PkiMachine -Estate $estate -ComputerName $estate.IssuingCA.ComputerName -Membership Domain
    Test-PkiItem 'Newest off-machine backup' {
        $newest = Get-ChildItem "$($estate.Backup.Share)\$($estate.IssuingCA.ComputerName)" -Directory |
            Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' } | Sort-Object Name -Descending | Select-Object -First 1
        if (-not $newest) { 'There is none.'; return }
        $age = [int]((Get-Date).Date - [datetime]::ParseExact($newest.Name, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).TotalDays
        if ($age -gt 7) { "It is $age days old. The calendar in [P 6.1] says weekly." }
        if (-not (Get-ChildItem $newest.FullName -Filter '*.p12')) { "$($newest.Name) has no key." }
        if (-not (Test-Path "$($newest.FullName)\Database")) { "$($newest.Name) has no Database folder." }
        if (-not (Get-ChildItem $newest.FullName -Filter '*.reg')) { "$($newest.Name) has no registry export." }
    }
    Test-PkiItem 'Local folder does not hold the only copy' { if (-not (Test-Path $estate.Backup.Share)) { "$($estate.Backup.Share) cannot be reached." } }

    # The root's list and the issuing CA's list, from both servers and the shared name.
    Test-PkiPublished -Name "$($estate.RootCA.CommonName).crl", "$($estate.IssuingCA.CommonName).crl"
    $copy = Join-Path $script:PkiDownload "$($estate.Web.PkiHost)-$($estate.RootCA.CommonName).crl"
    if (Test-Path -LiteralPath $copy) {
        $days  = [int]((Get-PkiCrlDate -Path $copy).NextUpdate - (Get-Date).ToUniversalTime()).TotalDays
        $state = 'Pass'
        # Inside the overlap plus two weeks, the yearly ceremony has to be booked.
        if ($days -le 7 * ($estate.RootCA.CrlOverlapWeeks + 2)) { $state = 'Look' }
        Add-PkiResult 'Root revocation list, days left' $state "$days"
    }
    Add-PkiResult 'Requests waiting for approval' 'Look' 'Check the Pending Requests folder in certsrv.msc.'
}

if ($Phase -ne 'Config') { $estate = Import-PkiEstate -Path $ConfigPath }
else { $estate = Import-PowerShellDataFile -LiteralPath $ConfigPath }
$keyType = 'RSA'
if ($estate.Crypto.KeyType) { $keyType = $estate.Crypto.KeyType }

$script:PkiDownload = Join-Path ([IO.Path]::GetTempPath()) "pki-check-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $script:PkiDownload | Out-Null
try {
    & "Test-Pki${Phase}Phase"
} finally { Remove-Item -LiteralPath $script:PkiDownload -Recurse -Force }

$script:PkiResult
$failed = @($script:PkiResult | Where-Object { $_.Result -eq 'Fail' }).Count
$look   = @($script:PkiResult | Where-Object { $_.Result -eq 'Look' }).Count
Write-Host ''
Write-Host "$($script:PkiResult.Count) checks, $failed failed, $look to look at." -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
if ($failed) { exit 1 }
