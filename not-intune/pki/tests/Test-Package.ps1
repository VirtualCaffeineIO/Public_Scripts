<#
.SYNOPSIS
    Parses every file, then checks the shared functions on their own: the estate file rules,
    the template rules and the revocation list reader.

.DESCRIPTION
    Runs anywhere PowerShell does. The two revocation list fixtures were made with OpenSSL for
    a throwaway CA, so the reader is tested against a file it had no part in making.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$package = Split-Path -Parent $PSScriptRoot
. (Join-Path $package 'PkiCommon.ps1')
$script:failures = 0

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { Write-Host "  ok    $Name" } else { $script:failures++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}
function Get-FreshEstate { Import-PowerShellDataFile -LiteralPath (Join-Path $package 'PkiEstate.psd1') }

Write-Host "Parse, on PowerShell $($PSVersionTable.PSVersion)"
foreach ($file in Get-ChildItem -Path $package -Recurse -File -Include '*.ps1', '*.psd1') {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    $plain = [IO.File]::ReadAllText($file.FullName) -notmatch '[^\x00-\x7F]'
    Assert-That $file.Name ($errors.Count -eq 0 -and $plain) (($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
}

Write-Host 'Estate file'
$found = @(Get-PkiEstateProblem -Estate (Get-FreshEstate))
Assert-That 'the shipped file is valid' ($found.Count -eq 0) ($found -join ' ')
$cases = @(
    @{ Name = 'a missing section'; Edit = { param($e) $e.Remove('Web') }; Match = 'Section Web' }
    @{ Name = 'an empty value'; Edit = { param($e) $e.Web.PkiHost = '' }; Match = 'PkiHost' }
    @{ Name = 'a 2048 bit CA key'; Edit = { param($e) $e.Crypto.KeyLength = 2048 }; Match = 'KeyLength' }
    @{ Name = 'an unknown key type'; Edit = { param($e) $e.Crypto.KeyType = 'ECDSA' }; Match = 'Crypto.KeyType' }
    @{ Name = 'automatic enrolment from an ML-DSA hierarchy'; Edit = { param($e) $e.Crypto.KeyType = 'ML-DSA' }; Match = 'nothing enrols from it by itself' }
    @{ Name = 'an ML-DSA key that would have to encrypt'; Edit = { param($e) $e.Crypto.KeyType = 'ML-DSA' }; Match = 'can only sign' }
    @{ Name = 'SHA-1'; Edit = { param($e) $e.Crypto.Hash = 'SHA1' }; Match = 'Crypto.Hash' }
    @{ Name = 'an issuing CA that outlives the root'; Edit = { param($e) $e.IssuingCA.ValidityYears = 25 }; Match = 'shorter than RootCA' }
    @{ Name = 'a DNS record that does not make the PKI host name'; Edit = { param($e) $e.Dns.Record = 'crl' }; Match = 'which is not Web.PkiHost' }
    @{ Name = 'a bad address'; Edit = { param($e) $e.Web.Servers[0].Address = '10.10.10.300' }; Match = 'address' }
    @{ Name = 'a quote inside the policy notice'; Edit = { param($e) $e.Organisation.PolicyNotice = 'a "b"' }; Match = 'PolicyNotice' }
    @{ Name = 'autoenrol with a subject from the requester'; Edit = { param($e) $e.Templates[3].Rights[0].Rights = @('Read', 'Autoenroll') }; Match = 'never belong together' }
    @{ Name = 'a template with no purpose'; Edit = { param($e) $e.Templates[0].Purposes = @() }; Match = 'has no Purposes' }
    @{ Name = 'a template with no base'; Edit = { param($e) $e.Templates[0].Remove('Base') }; Match = 'needs a Base' }
    @{ Name = 'an unknown right'; Edit = { param($e) $e.Templates[0].Rights[0].Rights = @('Write') }; Match = 'unknown right' }
)
foreach ($case in $cases) {
    $estate = Get-FreshEstate
    & $case.Edit $estate
    $found = @(Get-PkiEstateProblem -Estate $estate)
    Assert-That "refuses $($case.Name)" ([bool]($found -match [regex]::Escape($case.Match))) ($found -join ' ')
}

Write-Host 'Azure section'
function Get-FreshAzureEstate {
    $estate = Get-FreshEstate
    $estate.Azure.SubscriptionId = '00000000-0000-0000-0000-000000000001'
    $estate
}
$found = @(Get-PkiAzureProblem -Estate (Get-FreshAzureEstate) -NewTestForest)
Assert-That 'the shipped values work for a test forest once a subscription is named' ($found.Count -eq 0) ($found -join ' ')
$estate = Get-FreshAzureEstate
$estate.Azure.VmSize = 'Standard_B2as_v2'
Assert-That 'the second generation of the B sizes is accepted' (@(Get-PkiAzureProblem -Estate $estate -NewTestForest).Count -eq 0)
$cases = @(
    @{ Name = 'an existing domain with no subnet'; Edit = { }; Existing = $true; Match = 'Azure.SubnetId' }
    @{ Name = 'a size with a temporary disk'; Edit = { param($e) $e.Azure.VmSize = 'Standard_D2ds_v5' }; Match = 'VmSize' }
    @{ Name = 'an old B size with a temporary disk'; Edit = { param($e) $e.Azure.VmSize = 'Standard_B2ms' }; Match = 'VmSize' }
    @{ Name = 'the root in the same resource group'; Edit = { param($e) $e.Azure.RootResourceGroup = $e.Azure.ResourceGroup }; Match = 'different group' }
    @{ Name = 'an address Azure keeps for itself'; Edit = { param($e) $e.Azure.IssuingAddress = '10.10.10.3' }; Match = 'cannot be used' }
    @{ Name = 'an address outside the network'; Edit = { param($e) $e.Web.Servers[1].Address = '10.10.11.52' }; Match = 'cannot be used' }
    @{ Name = 'one address twice'; Edit = { param($e) $e.Azure.IssuingAddress = '10.10.10.51' }; Match = 'address of 2 machines' }
    @{ Name = 'a load balancer it does not build'; Edit = { param($e) $e.Dns.Mode = 'LoadBalancer' }; Match = 'RoundRobin' }
)
foreach ($case in $cases) {
    $estate = Get-FreshAzureEstate
    & $case.Edit $estate
    $found = @(Get-PkiAzureProblem -Estate $estate -NewTestForest:(-not $case.Existing))
    Assert-That "refuses $($case.Name)" ([bool]($found -match [regex]::Escape($case.Match))) ($found -join ' ')
}

Write-Host 'Revocation list dates'
foreach ($case in @(
        @{ File = 'crl-utctime.pem'; This = '2026-01-02T03:04:05'; Next = '2027-02-03T04:05:06' }
        @{ File = 'crl-generalizedtime.pem'; This = '2049-01-02T03:04:05'; Next = '2060-02-03T04:05:06' }
    )) {
    $pem   = Join-Path (Join-Path $PSScriptRoot 'support') $case.File
    $dates = Get-PkiCrlDate -Path $pem
    Assert-That "$($case.File) as text" ($dates.ThisUpdate.ToString('s') -eq $case.This -and $dates.NextUpdate.ToString('s') -eq $case.Next) "$($dates.ThisUpdate) $($dates.NextUpdate)"
    $der = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllBytes($der, [Convert]::FromBase64String(((Get-Content $pem) -notmatch '^-----') -join ''))
        $dates = Get-PkiCrlDate -Path $der
        Assert-That "$($case.File) as bytes" ($dates.ThisUpdate.ToString('s') -eq $case.This -and $dates.NextUpdate.ToString('s') -eq $case.Next)
    } finally { Remove-Item $der }
}

Write-Host 'Template rules'
function New-TestDefinition {
    param([hashtable]$Change = @{})
    $year = [Convert]::ToBase64String([BitConverter]::GetBytes([long](-365 * [TimeSpan]::TicksPerDay)))
    $attributes = @{
        flags = 131680; pKIExpirationPeriod = $year; pKIOverlapPeriod = $year; pKIKeyUsage = 'oAA='
        'msPKI-Certificate-Name-Flag' = 0x8000000; 'msPKI-Enrollment-Flag' = 32; 'msPKI-Private-Key-Flag' = 0
        'msPKI-Minimal-Key-Size' = 2048; 'msPKI-Template-Schema-Version' = 4; pKIExtendedKeyUsage = @('1.3.6.1.5.5.7.3.2')
    }
    foreach ($key in $Change.Keys) { $attributes[$key] = $Change[$key] }
    # Through JSON, because that is how the scripts read it.
    [pscustomobject]@{ SchemaVersion = 1; Name = 'CSJTest'; DisplayName = 'CSJTest'; Attributes = $attributes } | ConvertTo-Json -Depth 5 | ConvertFrom-Json
}
$plain    = @{ Name = 'CSJTest'; Purposes = @('1.3.6.1.5.5.7.3.2'); SubjectSupplied = $false; Exportable = $false; ManagerApproval = $false }
$supplied = @{ Name = 'CSJTest'; Purposes = @('1.3.6.1.5.5.7.3.1'); SubjectSupplied = $true; Exportable = $false; ManagerApproval = $false }
$found = @(Get-PkiTemplateProblem -Expected $plain -Definition (New-TestDefinition))
Assert-That 'a correct definition passes' ($found.Count -eq 0) ($found -join ' ')
$found = @(Get-PkiTemplateProblem -Expected $supplied -Definition (New-TestDefinition @{ 'msPKI-Certificate-Name-Flag' = 1; pKIExtendedKeyUsage = @('1.3.6.1.5.5.7.3.1') }))
Assert-That 'a correct web server definition passes' ($found.Count -eq 0) ($found -join ' ')
$cases = @(
    @{ Name = 'subject supplied with client authentication'; Expected = $supplied; Change = @{ 'msPKI-Certificate-Name-Flag' = 1 }; Match = 'become anyone' }
    @{ Name = 'subject supplied with no purpose at all'; Expected = $supplied; Change = @{ 'msPKI-Certificate-Name-Flag' = 1; pKIExtendedKeyUsage = @() }; Match = 'become anyone' }
    @{ Name = 'an exportable key the estate file does not allow'; Expected = $plain; Change = @{ 'msPKI-Private-Key-Flag' = 0x10 }; Match = 'Private key export is True' }
    @{ Name = 'manager approval the estate file does not ask for'; Expected = $plain; Change = @{ 'msPKI-Enrollment-Flag' = 34 }; Match = 'Manager approval is True' }
    @{ Name = 'the security extension switched off'; Expected = $plain; Change = @{ 'msPKI-Enrollment-Flag' = 0x80000 }; Match = 'would not map' }
    @{ Name = 'a purpose the estate file does not list'; Expected = $plain; Change = @{ pKIExtendedKeyUsage = @('1.3.6.1.5.5.7.3.2', '1.3.6.1.5.5.7.3.4') }; Match = 'The purposes are' }
    @{ Name = 'a small key'; Expected = $plain; Change = @{ 'msPKI-Minimal-Key-Size' = 1024 }; Match = 'minimum key size' }
    @{ Name = 'a two year certificate'; Expected = $plain; Change = @{ pKIExpirationPeriod = [Convert]::ToBase64String([BitConverter]::GetBytes([long](-730 * [TimeSpan]::TicksPerDay))) }; Match = 'will not sign for more' }
    @{ Name = 'an incomplete file'; Expected = $plain; Change = @{ pKIKeyUsage = $null }; Match = 'not a complete export' }
)
foreach ($case in $cases) {
    $found = @(Get-PkiTemplateProblem -Expected $case.Expected -Definition (New-TestDefinition $case.Change))
    Assert-That "refuses $($case.Name)" ([bool]($found -match [regex]::Escape($case.Match))) ($found -join ' ')
}

Write-Host 'Keys of the templates'
$base = [pscustomobject]@{ Name = 'Workstation'; displayName = 'Workstation'; flags = 66144; pKIKeyUsage = [byte[]](0xA0, 0); 'msPKI-Certificate-Name-Flag' = 0x8000000; pKIExtendedKeyUsage = @('1.3.6.1.5.5.7.3.2') }
$small = @{ Name = 'CSJTest'; Purposes = @('1.3.6.1.5.5.7.3.2'); KeyUsage = 'Signature'; PublishToDirectory = $true; SubjectSupplied = $false; Exportable = $false; ManagerApproval = $false; Rights = @(@{ Account = 'Domain Computers'; Rights = @('Read', 'Enroll') }) }
foreach ($case in @(
        @{ KeyType = 'RSA'; Size = 2048; Text = 'msPKI-Asymmetric-Algorithm`PZPWSTR`RSA`msPKI-Hash-Algorithm`PZPWSTR`SHA256`msPKI-Key-Usage`DWORD`2`'; Other = 'ML-DSA' }
        @{ KeyType = 'ML-DSA'; Size = 15616; Text = 'msPKI-Asymmetric-Algorithm`PZPWSTR`ML-DSA:65`msPKI-Hash-Algorithm`PZPWSTR`NoHash`msPKI-Key-Usage`DWORD`2`'; Other = 'RSA' }
    )) {
    $made  = New-PkiTemplateDefinition -Template $small -BaseObject $base -KeyType $case.KeyType
    $found = @(Get-PkiTemplateProblem -Expected $small -Definition $made -KeyType $case.KeyType)
    $text  = "$($made.Attributes.'msPKI-RA-Application-Policies')"
    Assert-That "$($case.KeyType) keys, for signing only and without automatic enrolment" ($found.Count -eq 0 -and $text -ceq $case.Text -and $made.Attributes.'msPKI-Minimal-Key-Size' -eq $case.Size -and $made.Attributes.pKIKeyUsage -eq 'gAA=' -and $made.Attributes.'msPKI-Enrollment-Flag' -eq 8) "$text $($found -join ' ')"
    Assert-That "and refused where $($case.Other) is expected" ([bool](@(Get-PkiTemplateProblem -Expected $small -Definition $made -KeyType $case.Other) -match 'Crypto.KeyType is')) ''
}

Write-Host 'Native command failures'
$failed = $false
$shell  = (Get-Process -Id $PID).Path
try { Invoke-PkiNative -Command $shell -Arguments '-NoProfile', '-Command', 'exit 3' } catch { $failed = $_.Exception.Message -match 'exit code 3' }
Assert-That 'a nonzero exit code stops the run' $failed

if ($script:failures) { Write-Host "$script:failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All package checks passed.' -ForegroundColor Green
# The last check above leaves a nonzero exit code behind on purpose.
exit 0
