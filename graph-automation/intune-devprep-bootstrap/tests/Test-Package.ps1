<#
.SYNOPSIS
Offline contract checks for the device preparation bootstrap package.

.DESCRIPTION
Parses the script and configuration without contacting a tenant and asserts the
decisions recorded in docs/DESIGN-DECISIONS.md: names, safety switches, the
template and endpoints in use, safe defaults, and the absence of anything that
would update or delete an existing object.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$packageRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $packageRoot 'Invoke-IntuneDevPrepBootstrap.ps1'
$configurationPath = Join-Path $packageRoot 'IntuneDevPrepBootstrap.psd1'
$source = Get-Content -LiteralPath $scriptPath -Raw
$configuration = Import-PowerShellDataFile -LiteralPath $configurationPath
$failures = [System.Collections.Generic.List[string]]::new()
$passes = [System.Collections.Generic.List[string]]::new()

function Assert-PackageTest {
    param([Parameter(Mandatory)][bool]$Condition, [Parameter(Mandatory)][string]$Name)
    if ($Condition) { $passes.Add($Name) | Out-Null } else { $failures.Add($Name) | Out-Null }
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
Assert-PackageTest -Condition ($parseErrors.Count -eq 0) -Name 'Main script parses without errors'
Assert-PackageTest -Condition ($configuration.SchemaVersion -eq '1.0') -Name 'Configuration schema is 1.0'
Assert-PackageTest -Condition ((Get-Content -LiteralPath (Join-Path $packageRoot 'VERSION') -Raw).Trim() -eq '1.0.0') -Name 'VERSION is 1.0.0'

# Names follow the naming convention in the [4.8.1] build sheet, with the
# device class as the suffix on every object.
$class = $configuration.Class
$expectedNames = @{
    Policy      = "DP-W11-UD-$class"
    DeviceGroup = "GRP-DEV-DP-W11-UD-$class"
    UserGroup   = "GRP-USR-DP-W11-UD-$class"
    Filter      = "FLT-W11-DP-UD-$class"
}
foreach ($key in $expectedNames.Keys) {
    Assert-PackageTest -Condition ($configuration.Naming[$key] -ceq $expectedNames[$key]) -Name "Canonical name: $key"
}

$parameterNames = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
Assert-PackageTest -Condition ($parameterNames -contains 'TenantId') -Name 'TenantId parameter exists'
Assert-PackageTest -Condition ($parameterNames -contains 'Apply') -Name 'Apply parameter exists'
Assert-PackageTest -Condition ($source.Contains("DefaultParameterSetName = 'Report'")) -Name 'Report-only parameter set is the default'
Assert-PackageTest -Condition ($source.Contains('SupportsShouldProcess') -and $source.Contains("ConfirmImpact = 'High'")) -Name 'ShouldProcess is enabled at high impact'
Assert-PackageTest -Condition ($source.Contains('does not match requested tenant')) -Name 'Authenticated tenant is checked against the requested tenant'

# Nothing in the package updates or deletes. Drift is reported, never corrected.
Assert-PackageTest -Condition (-not ($source -match "-Method\s+(PATCH|DELETE|PUT)")) -Name 'No PATCH, PUT or DELETE request is ever sent'
Assert-PackageTest -Condition ($source.Contains("[ValidateSet('GET','POST')][string]`$Method")) -Name 'The request helper accepts only GET and POST'

# The device preparation surface, as confirmed against a live tenant.
Assert-PackageTest -Condition ($configuration.Graph.DevicePreparationTemplateId -eq '70d256b3-6120-4f88-9e00-0972ec64fc83_1') -Name 'Current Device Preparation template is configured'
Assert-PackageTest -Condition ($configuration.IntuneProvisioningClient.AppId -eq 'f1346770-5b25-470b-88bd-d5744ab7952c') -Name 'Intune Provisioning Client app ID is correct'
Assert-PackageTest -Condition ($source.Contains("technologies = 'enrollment'")) -Name 'Policy is written as an enrollment policy'
Assert-PackageTest -Condition ($source.Contains('/setEnrollmentTimeDeviceMembershipTarget')) -Name 'Device group is linked with setEnrollmentTimeDeviceMembershipTarget'
Assert-PackageTest -Condition ($source.Contains("targetType = 'staticSecurityGroup'")) -Name 'Device group is linked as a static security group'
Assert-PackageTest -Condition ($source.Contains("configurationPolicies('`$PolicyId')") -and -not ($source -match 'configurationPolicies/\$\(\$[Pp]olicy\.id\)')) -Name 'Policy-scoped calls use the quoted-key URL form'
Assert-PackageTest -Condition (-not $source.Contains('assignJustInTimeConfiguration') -and -not $source.Contains('retrieveJustInTimeConfiguration')) -Name 'The retired just-in-time actions are not used'
Assert-PackageTest -Condition ($source.Contains("-Status 'Unverified'")) -Name 'An unreadable device group link is reported as Unverified'
Assert-PackageTest -Condition (-not ($source -match 'configurationPolicies[^"]*"[^\n]*GraphV1') -and $source.Contains('$script:GraphBeta/deviceManagement/configurationPolicies')) -Name 'Configuration policies use the beta endpoint'
Assert-PackageTest -Condition ($source.Contains('configurationPolicyTemplates/$templateId/settingTemplates')) -Name 'Setting template IDs are read from the live template'
Assert-PackageTest -Condition (-not ($source -match "settingInstanceTemplateId\s*=\s*'[0-9a-f]{8}-")) -Name 'No setting template GUID is hardcoded in the script'

# Safe defaults.
Assert-PackageTest -Condition ($configuration.Policy.UserAccountType -eq 'Standard User') -Name 'Default user account type is Standard User'
Assert-PackageTest -Condition (-not $configuration.Policy.AllowSkipAfterFailure) -Name 'Skip after failure is off by default'
Assert-PackageTest -Condition (-not $configuration.Policy.EnableDesktopOnboarding) -Name 'Desktop onboarding is off by default'
Assert-PackageTest -Condition (@($configuration.Policy.AllowedAppDisplayNames).Count -eq 0) -Name 'Default essential app list is empty'
Assert-PackageTest -Condition ([int]$configuration.Policy.TimeoutMinutes -ge 15 -and [int]$configuration.Policy.TimeoutMinutes -le 720) -Name 'Default timeout is inside 15 to 720 minutes'
Assert-PackageTest -Condition ($source.Contains("OfflineAutopilotprofile-*")) -Name 'The reserved OfflineAutopilotprofile- prefix is refused'
Assert-PackageTest -Condition ($source.Contains("isAssignableToRole = `$false")) -Name 'Groups are created without role assignment'
Assert-PackageTest -Condition (-not ($source -match "groupTypes\s*=\s*@\('DynamicMembership'\)")) -Name 'No dynamic group is created'

# No tenant-specific identifiers. The only GUIDs allowed are Microsoft's own
# first-party app ID and template ID, and the documentation placeholder.
$allowed = @('f1346770-5b25-470b-88bd-d5744ab7952c', '70d256b3-6120-4f88-9e00-0972ec64fc83', '80d33118-b7b4-40d8-b15f-81be745e053f', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee')
$packageText = @(Get-ChildItem -LiteralPath $packageRoot -Recurse -File -Include '*.ps1', '*.psd1', '*.md' |
    Where-Object { $_.FullName -notlike '*fixtures*' -and $_.FullName -notlike '*support*' -and $_.Name -ne 'Test-OfflineRun.ps1' } |
    ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })
$guids = @($packageText | ForEach-Object { [regex]::Matches($_, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value.ToLowerInvariant() } } | Sort-Object -Unique)
$unexpected = @($guids | Where-Object { $_ -notin $allowed })
Assert-PackageTest -Condition ($unexpected.Count -eq 0) -Name "No tenant-specific GUIDs in package source or docs (found: $($unexpected -join ', '))"

# House style for every file in the package.
$dashFiles = @(Get-ChildItem -LiteralPath $packageRoot -Recurse -File | Where-Object {
    $text = [System.IO.File]::ReadAllText($_.FullName)
    $text.Contains([char]0x2014) -or $text.Contains([char]0x2013)
})
Assert-PackageTest -Condition ($dashFiles.Count -eq 0) -Name "No em or en dashes in any package file (found in: $(($dashFiles | ForEach-Object { $_.Name }) -join ', '))"

foreach ($pass in $passes) { Write-Host "PASS  $pass" -ForegroundColor Green }
foreach ($failure in $failures) { Write-Host "FAIL  $failure" -ForegroundColor Red }

Write-Host ''
Write-Host "$($passes.Count) passed; $($failures.Count) failed."
if ($failures.Count -gt 0) { exit 1 }
