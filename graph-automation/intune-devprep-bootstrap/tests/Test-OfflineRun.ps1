<#
.SYNOPSIS
Executes the package end to end against an offline Microsoft Graph double.

.DESCRIPTION
No network call is made and no tenant is contacted. A stand-in
Microsoft.Graph.Authentication module keeps an in-memory tenant, seeded with a
reduced copy of the live Device Preparation settings template, so the whole
control path runs: configuration validation, template loading, scope
selection, creation, the device group link, drift detection on a second pass,
and summary export.
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'The offline Graph double is a module and shares its tenant state with this harness through the global scope. Nothing in the package itself uses global variables.')]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$packageRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $packageRoot 'Invoke-IntuneDevPrepBootstrap.ps1'
$configurationPath = Join-Path $packageRoot 'IntuneDevPrepBootstrap.psd1'
$configuration = Import-PowerShellDataFile -LiteralPath $configurationPath
$supportPath = Join-Path $PSScriptRoot 'support'
$fixture = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures/devprep-template-70d256b3.json') -Raw | ConvertFrom-Json
$tenantId = '11111111-2222-3333-4444-555555555555'
$templatePath = "deviceManagement/configurationPolicyTemplates/$($configuration.Graph.DevicePreparationTemplateId)/settingTemplates"
$prefix = 'enrollment_autopilot_dpp_'
$spAppId = $configuration.IntuneProvisioningClient.AppId

$env:PSModulePath = $supportPath + [System.IO.Path]::PathSeparator + $env:PSModulePath

$failures = [System.Collections.Generic.List[string]]::new()
$passes = [System.Collections.Generic.List[string]]::new()

function Assert-RunTest {
    param([Parameter(Mandatory)][bool]$Condition, [Parameter(Mandatory)][string]$Name)
    if ($Condition) { $passes.Add($Name) | Out-Null } else { $failures.Add($Name) | Out-Null }
}

function Initialize-OfflineTenant {
    param([AllowEmptyCollection()][hashtable[]]$Seed = @())
    $global:OfflineGraphStore = @{ $templatePath = @($fixture.value) }
    foreach ($entry in @($Seed)) { $global:OfflineGraphStore[$entry.Path] = @($entry.Value) }
    $global:OfflineGraphLinkFails = $false
    $global:OfflineGraphLinkThrows = $false
    $global:OfflineGraphLinkWrapped = $false
    $global:OfflineGraphPageSize = 0
}

function Invoke-OfflineScenario {
    param([switch]$Apply, [string]$Configuration = $configurationPath)

    $global:OfflineGraphLog = [System.Collections.Generic.List[object]]::new()
    $logDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('dpb-offline-' + [guid]::NewGuid().ToString('n'))
    $thrown = $null
    try {
        if ($Apply) {
            & $scriptPath -TenantId $tenantId -Apply -Confirm:$false -LogDirectory $logDirectory -ConfigurationPath $Configuration *>&1 | Out-Null
        }
        else {
            & $scriptPath -TenantId $tenantId -ReportOnly -LogDirectory $logDirectory -ConfigurationPath $Configuration *>&1 | Out-Null
        }
    }
    catch { $thrown = $_.Exception.Message }

    $summary = @()
    $summaryFile = Get-ChildItem -LiteralPath $logDirectory -Filter '*-summary.json' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($summaryFile) { $summary = @(Get-Content -LiteralPath $summaryFile.FullName -Raw | ConvertFrom-Json) }
    Remove-Item -LiteralPath $logDirectory -Recurse -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Summary = $summary; Log = @($global:OfflineGraphLog); Error = $thrown }
}

function Get-Row {
    param([object]$Run, [string]$Type)
    return @($Run.Summary | Where-Object Type -eq $Type)
}

function Export-VariantConfiguration {
    param([Parameter(Mandatory)][scriptblock]$Edit)
    $text = Get-Content -LiteralPath $configurationPath -Raw
    $text = & $Edit $text
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('dpb-config-' + [guid]::NewGuid().ToString('n') + '.psd1')
    Set-Content -LiteralPath $path -Value $text -Encoding utf8
    return $path
}

function Find-Setting {
    param([object[]]$Settings, [string]$ShortId)
    foreach ($setting in $Settings) {
        $instance = $setting.settingInstance
        if ($instance.settingDefinitionId -eq "$prefix$ShortId") { return $instance }
    }
    return $null
}

$sp = [pscustomobject]@{ id = 'sp-provisioning'; appId = $spAppId; displayName = 'Intune Provisioning Client' }

# --- Scenario 1: empty tenant, report-only -----------------------------------
Initialize-OfflineTenant
$empty = Invoke-OfflineScenario

Assert-RunTest -Condition ($null -eq $empty.Error) -Name "Report-only on an empty tenant completes (was: $($empty.Error))"
Assert-RunTest -Condition ($empty.Summary.Count -eq 7) -Name 'Report-only on an empty tenant evaluates seven objects'
Assert-RunTest -Condition (@($empty.Summary | Where-Object Status -ne 'Missing').Count -eq 0) -Name 'Report-only on an empty tenant reports every object Missing'
Assert-RunTest -Condition (@($empty.Log | Where-Object Method -ne 'GET').Count -eq 0) -Name 'Report-only wrote nothing'
Assert-RunTest -Condition (@($empty.Log | Where-Object { $_.Uri -like "*/beta/$templatePath*" }).Count -eq 1) -Name 'The settings template is read from beta on every run'
Assert-RunTest -Condition ($global:OfflineGraphScopes -notcontains 'DeviceManagementApps.Read.All') -Name 'App read permission is not requested when no apps are configured'

# --- Scenario 2: apply against a greenfield tenant ---------------------------
Initialize-OfflineTenant
$applied = Invoke-OfflineScenario -Apply

Assert-RunTest -Condition ($null -eq $applied.Error) -Name "Apply on an empty tenant completes (was: $($applied.Error))"
Assert-RunTest -Condition (@($applied.Summary | Where-Object Status -ne 'Created').Count -eq 0) -Name 'Apply reports every object Created'
Assert-RunTest -Condition ($applied.Summary.Count -eq 7) -Name 'Apply touches seven objects'

$spWrite = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/servicePrincipals' })
Assert-RunTest -Condition ($spWrite.Count -eq 1 -and (($spWrite[0].Body | ConvertFrom-Json).appId -eq $spAppId)) -Name 'Apply creates the Intune Provisioning Client by app ID'

$groupWrites = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/v1.0/groups' } | ForEach-Object { $_.Body | ConvertFrom-Json })
Assert-RunTest -Condition ($groupWrites.Count -eq 2) -Name 'Apply creates two groups'
Assert-RunTest -Condition (@($groupWrites | Where-Object { $null -ne $_.PSObject.Properties['groupTypes'] }).Count -eq 0) -Name 'Both groups are assigned, not dynamic'
Assert-RunTest -Condition (@($groupWrites | Where-Object { $_.isAssignableToRole -eq $false -and $_.securityEnabled -eq $true }).Count -eq 2) -Name 'Both groups are security groups that cannot hold roles'

$ownerWrite = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/owners/$ref' })
Assert-RunTest -Condition ($ownerWrite.Count -eq 1) -Name 'Apply adds exactly one group owner'
$deviceGroupId = @($global:OfflineGraphStore['groups'] | Where-Object displayName -eq $configuration.Naming.DeviceGroup)[0].id
Assert-RunTest -Condition ($ownerWrite.Count -eq 1 -and $ownerWrite[0].Uri -like "*/groups/$deviceGroupId/owners/*") -Name 'The owner is added to the device group, not the user group'
$ownerReads = @($applied.Log | Where-Object { $_.Method -eq 'GET' -and $_.Uri -like '*/owners*' })
Assert-RunTest -Condition ($ownerReads.Count -ge 1 -and @($ownerReads | Where-Object { $_.Uri -notlike '*/owners/microsoft.graph.servicePrincipal*' }).Count -eq 0) -Name 'Owner readback uses the servicePrincipal cast, which a live tenant needs'

$policyWrite = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/configurationPolicies' })
Assert-RunTest -Condition ($policyWrite.Count -eq 1 -and $policyWrite[0].Uri -like '*/beta/*') -Name 'Apply writes one policy to the beta endpoint'
$policyBody = $policyWrite[0].Body | ConvertFrom-Json
Assert-RunTest -Condition ($policyBody.technologies -eq 'enrollment' -and $policyBody.platforms -eq 'windows10') -Name 'Policy is a Windows enrollment policy'
Assert-RunTest -Condition ($policyBody.templateReference.templateId -eq '70d256b3-6120-4f88-9e00-0972ec64fc83_1') -Name 'Policy uses the current Device Preparation template'

$settings = @($policyBody.settings)
$account = Find-Setting -Settings $settings -ShortId 'accountype'
Assert-RunTest -Condition ($account.choiceSettingValue.value -eq "$($prefix)accountype_1") -Name 'User account type is Standard User'
Assert-RunTest -Condition ($account.settingInstanceTemplateReference.settingInstanceTemplateId -eq 'd4f2a840-86d5-4162-9a08-fa8cc608b94e') -Name 'Instance template IDs come from the live template'
Assert-RunTest -Condition ((Find-Setting -Settings $settings -ShortId 'allowskip').choiceSettingValue.value -eq "$($prefix)allowskip_0") -Name 'Skip after failure is off'
Assert-RunTest -Condition ((Find-Setting -Settings $settings -ShortId 'timeout').simpleSettingValue.value -eq 60) -Name 'Timeout is 60 minutes'
Assert-RunTest -Condition ((Find-Setting -Settings $settings -ShortId 'skipeula').choiceSettingValue.value -eq "$($prefix)skipeula_1") -Name 'Licence terms are hidden'
Assert-RunTest -Condition ((Find-Setting -Settings $settings -ShortId 'language').choiceSettingValue.value -eq "$($prefix)language_0") -Name 'Language resolves by option name'
$rename = Find-Setting -Settings $settings -ShortId 'applydevicerenametemplate'
Assert-RunTest -Condition ($rename.choiceSettingValue.value -eq "$($prefix)applydevicerenametemplate_1" -and @($rename.choiceSettingValue.children)[0].simpleSettingValue.value -eq '%SERIAL%') -Name 'Device name template is written as a child setting'
Assert-RunTest -Condition ($null -eq (Find-Setting -Settings $settings -ShortId 'allowedappids')) -Name 'An empty app list is not written'
Assert-RunTest -Condition ($null -eq (Find-Setting -Settings $settings -ShortId 'devicesecuritygroupids')) -Name 'The device group is not written as a setting'
Assert-RunTest -Condition ((Find-Setting -Settings $settings -ShortId 'enablecue').choiceSettingValue.value -eq "$($prefix)enablecue_0") -Name 'Desktop onboarding is off by default'

$link = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/setEnrollmentTimeDeviceMembershipTarget' })
Assert-RunTest -Condition ($link.Count -eq 1) -Name 'Apply links the device group once'
Assert-RunTest -Condition ($link.Count -eq 1 -and $link[0].Uri -like "*/configurationPolicies('*')/setEnrollmentTimeDeviceMembershipTarget") -Name 'The link uses the quoted-key URL form proven in the lab'
$linkTarget = @(($link[0].Body | ConvertFrom-Json).enrollmentTimeDeviceMembershipTargets)[0]
Assert-RunTest -Condition ($linkTarget.targetType -eq 'staticSecurityGroup' -and $linkTarget.targetId -eq $deviceGroupId) -Name 'The link targets the device group as a static security group'
Assert-RunTest -Condition (@($applied.Log | Where-Object { $_.Uri -like '*JustInTime*' }).Count -eq 0) -Name 'The retired just-in-time actions are never called'

$assign = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like "*/configurationPolicies('*')/assign" })
$userGroupId = @($global:OfflineGraphStore['groups'] | Where-Object displayName -eq $configuration.Naming.UserGroup)[0].id
Assert-RunTest -Condition ($assign.Count -eq 1 -and @(($assign[0].Body | ConvertFrom-Json).assignments)[0].target.groupId -eq $userGroupId) -Name 'The policy is assigned to the user group'

$filterWrite = @($applied.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/assignmentFilters' } | ForEach-Object { $_.Body | ConvertFrom-Json })
Assert-RunTest -Condition ($filterWrite.Count -eq 1 -and $filterWrite[0].rule -eq "(device.enrollmentProfileName -eq `"$($configuration.Naming.Policy)`")") -Name 'Filter rule is generated from the policy name'

# --- Scenario 3: report-only after the apply ---------------------------------
$second = Invoke-OfflineScenario
Assert-RunTest -Condition ($null -eq $second.Error) -Name "A second report-only pass completes (was: $($second.Error))"
Assert-RunTest -Condition (@($second.Summary | Where-Object { $_.Type -ne 'DeviceGroupLink' -and $_.Status -ne 'Exists' }).Count -eq 0) -Name 'Second pass reports every readable object Exists, with no false drift'
Assert-RunTest -Condition ((Get-Row $second 'DeviceGroupLink')[0].Status -eq 'Unverified') -Name 'Second pass reports the device group link as Unverified, not Exists'
Assert-RunTest -Condition (@($second.Log | Where-Object Method -ne 'GET').Count -eq 0) -Name 'Second pass wrote nothing'

# --- Scenario 4: device group without the right owner ------------------------
Initialize-OfflineTenant -Seed @(
    @{ Path = 'servicePrincipals'; Value = @($sp) },
    @{ Path = 'groups'; Value = @([pscustomobject]@{ id = 'grp-dev'; displayName = $configuration.Naming.DeviceGroup; description = ''; groupTypes = @(); securityEnabled = $true; mailEnabled = $false; isAssignableToRole = $false }) }
)
$ownerless = Invoke-OfflineScenario -Apply
Assert-RunTest -Condition ((Get-Row $ownerless 'DeviceGroup')[0].Status -eq 'Drift') -Name 'A device group without the provisioning client as owner is Drift'
Assert-RunTest -Condition ($ownerless.Error -like '*Fix it before the policy is created*') -Name 'Apply refuses to create a policy on an unusable device group'
Assert-RunTest -Condition (@($ownerless.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/configurationPolicies' }).Count -eq 0) -Name 'No policy is written when the device group is unusable'
Assert-RunTest -Condition (@($ownerless.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/owners/$ref' }).Count -eq 0) -Name 'An existing group is never given a new owner'

# --- Scenario 5: Intune rejects the device group link ------------------------
Initialize-OfflineTenant
$global:OfflineGraphLinkFails = $true
$rejected = Invoke-OfflineScenario -Apply
Assert-RunTest -Condition ($rejected.Error -like '*rejected the device group*securityGroupNotFound*') -Name 'A rejected link stops the run and names the error code'
Assert-RunTest -Condition ((Get-Row $rejected 'DeviceGroupLink')[0].Status -eq 'Failed') -Name 'A rejected link is recorded as Failed in the summary'

# --- Scenario 6: an existing policy whose settings differ --------------------
Initialize-OfflineTenant
$null = Invoke-OfflineScenario -Apply
$policyId = @($global:OfflineGraphStore['deviceManagement/configurationPolicies'])[0].id
$settingsKey = "deviceManagement/configurationPolicies/$policyId/settings"
foreach ($setting in @($global:OfflineGraphStore[$settingsKey])) {
    if ($setting.settingInstance.settingDefinitionId -eq "$($prefix)accountype") { $setting.settingInstance.choiceSettingValue.value = "$($prefix)accountype_0" }
}
$drifted = Invoke-OfflineScenario
$policyRow = (Get-Row $drifted 'DevicePreparationPolicy')[0]
Assert-RunTest -Condition ($policyRow.Status -eq 'Drift' -and $policyRow.Notes -like '*accountype*accountype_0*') -Name 'A changed setting on an existing policy is reported as Drift and named'
Assert-RunTest -Condition (@($drifted.Log | Where-Object Method -ne 'GET').Count -eq 0) -Name 'Drift is reported, never corrected'

# --- Scenario 7: provisioning client under its other name --------------------
Initialize-OfflineTenant -Seed @(@{ Path = 'servicePrincipals'; Value = @([pscustomobject]@{ id = 'sp-x'; appId = $spAppId; displayName = 'Intune Autopilot ConfidentialClient' }) })
$aliased = Invoke-OfflineScenario
$spRow = (Get-Row $aliased 'ServicePrincipal')[0]
Assert-RunTest -Condition ($spRow.Status -eq 'Exists' -and $spRow.Notes -like '*ConfidentialClient*') -Name 'The provisioning client is matched by app ID whatever its name'

# --- Scenario 8: configuration the template would refuse ---------------------
Initialize-OfflineTenant
$badName = Export-VariantConfiguration { param($t) $t.Replace("DeviceNameTemplate        = '%SERIAL%'", "DeviceNameTemplate        = 'BAD NAME %SERIAL%'") }
$badRun = Invoke-OfflineScenario -Apply -Configuration $badName
Assert-RunTest -Condition ($badRun.Error -like '*naming rule*') -Name 'A device name template that breaks the template rule stops the run'
Assert-RunTest -Condition (@($badRun.Log | Where-Object Method -ne 'GET').Count -eq 0) -Name 'A rejected name template is caught before anything is written'

$badTimeout = Export-VariantConfiguration { param($t) $t.Replace('TimeoutMinutes           = 60', 'TimeoutMinutes           = 5') }
$timeoutRun = Invoke-OfflineScenario -Apply -Configuration $badTimeout
Assert-RunTest -Condition ($timeoutRun.Error -like '*outside the template*') -Name 'A timeout below the template minimum stops the run'

$badLanguage = Export-VariantConfiguration { param($t) $t.Replace("Language                  = 'Operating system default'", "Language                  = 'Klingon'") }
$languageRun = Invoke-OfflineScenario -Configuration $badLanguage
Assert-RunTest -Condition ($languageRun.Error -like '*no single option named*Klingon*') -Name 'An unknown language option stops the run'

$reserved = Export-VariantConfiguration { param($t) $t.Replace("Policy      = 'DP-W11-UD-Standard'", "Policy      = 'OfflineAutopilotprofile-x'") }
$reservedRun = Invoke-OfflineScenario -Configuration $reserved
Assert-RunTest -Condition ($reservedRun.Error -like '*reserved OfflineAutopilotprofile- prefix*') -Name 'The reserved OfflineAutopilotprofile- prefix is refused'

$onboardingWithoutApps = Export-VariantConfiguration { param($t) $t.Replace('EnableDesktopOnboarding  = $false', 'EnableDesktopOnboarding  = $true') }
$onboardingRun = Invoke-OfflineScenario -Configuration $onboardingWithoutApps
Assert-RunTest -Condition ($onboardingRun.Error -like '*EnableDesktopOnboarding requires Company Portal*') -Name 'Desktop onboarding without an allowed Company Portal is refused'

# --- Scenario 9: essential applications by display name ----------------------
$apps = @(
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; id = 'app-cp'; displayName = 'Company Portal' },
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.winGetApp'; id = 'app-m365'; displayName = 'Microsoft 365 Apps' },
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; id = 'app-dup-1'; displayName = 'Duplicate' },
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; id = 'app-dup-2'; displayName = 'Duplicate' }
)
$withApps = Export-VariantConfiguration { param($t) $t.Replace('AllowedAppDisplayNames   = @()', "AllowedAppDisplayNames   = @('Company Portal', 'Microsoft 365 Apps')") }
Initialize-OfflineTenant -Seed @(@{ Path = 'deviceAppManagement/mobileApps'; Value = $apps })
$appRun = Invoke-OfflineScenario -Apply -Configuration $withApps
Assert-RunTest -Condition ($null -eq $appRun.Error) -Name "Apply with essential apps completes (was: $($appRun.Error))"
$appPolicy = @($appRun.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/configurationPolicies' })[0].Body | ConvertFrom-Json
$appSetting = Find-Setting -Settings @($appPolicy.settings) -ShortId 'allowedappids'
$appValues = @($appSetting.simpleSettingCollectionValue | ForEach-Object { $_.value })
Assert-RunTest -Condition ($appValues -contains '{"id":"app-cp","type":"#microsoft.graph.win32LobApp"}') -Name 'Each app is written as the compact JSON reference the admin center uses'
Assert-RunTest -Condition ($appValues.Count -eq 2) -Name 'Both essential apps are written'
Assert-RunTest -Condition ($global:OfflineGraphScopes -contains 'DeviceManagementApps.Read.All') -Name 'App read permission is requested only when apps are configured'
$appSecond = Invoke-OfflineScenario -Configuration $withApps
Assert-RunTest -Condition ((Get-Row $appSecond 'DevicePreparationPolicy')[0].Status -eq 'Exists') -Name 'Essential apps read back without false drift'

$withDuplicate = Export-VariantConfiguration { param($t) $t.Replace('AllowedAppDisplayNames   = @()', "AllowedAppDisplayNames   = @('Duplicate')") }
Initialize-OfflineTenant -Seed @(@{ Path = 'deviceAppManagement/mobileApps'; Value = $apps })
$dupRun = Invoke-OfflineScenario -Apply -Configuration $withDuplicate
Assert-RunTest -Condition ($dupRun.Error -like '*matched 2 Windows applications*') -Name 'An app name matching two apps stops the run'
Assert-RunTest -Condition (@($dupRun.Log | Where-Object Method -ne 'GET').Count -eq 0) -Name 'An ambiguous app name is caught before anything is written'

Remove-Item -LiteralPath $badName, $badTimeout, $badLanguage, $reserved, $onboardingWithoutApps, $withApps, $withDuplicate -Force -ErrorAction SilentlyContinue


# --- Scenario 10: re-apply after Intune rejected the device group link --------
Initialize-OfflineTenant
$global:OfflineGraphLinkFails = $true
$null = Invoke-OfflineScenario -Apply
$global:OfflineGraphLinkFails = $false
$reapply = Invoke-OfflineScenario -Apply
$policyWrites = @($reapply.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*configurationPolicies*' })
Assert-RunTest -Condition ($policyWrites.Count -eq 0) -Name 'Re-applying after a rejected link writes nothing to the existing policy'
$reRow = (Get-Row $reapply 'PolicyAssignment')[0]
Assert-RunTest -Condition ($reRow.Status -eq 'Missing' -and $reRow.Notes -like '*assign it by hand*') -Name 'An existing unassigned policy is reported, not assigned'
Assert-RunTest -Condition ((Get-Row $reapply 'DeviceGroupLink')[0].Status -eq 'Unverified') -Name 'Re-applying reports the unreadable link as Unverified'

# --- Scenario 11: the link call itself fails ---------------------------------
Initialize-OfflineTenant
$global:OfflineGraphLinkThrows = $true
$thrownLink = Invoke-OfflineScenario -Apply
Assert-RunTest -Condition ($thrownLink.Error -like '*Linking the device group*failed*') -Name 'A failed link request stops the run with a clear message'
Assert-RunTest -Condition ((Get-Row $thrownLink 'DevicePreparationPolicy')[0].Status -eq 'Created' -and (Get-Row $thrownLink 'DeviceGroupLink')[0].Status -eq 'Failed') -Name 'A failed link still records the created policy and the failed link'
Assert-RunTest -Condition (@($thrownLink.Log | Where-Object { $_.Uri -like '*/assign' }).Count -eq 0) -Name 'No assignment is made after a failed link'

# --- Scenario 12: link result wrapped in value -------------------------------
Initialize-OfflineTenant
$global:OfflineGraphLinkWrapped = $true
$wrapped = Invoke-OfflineScenario -Apply
Assert-RunTest -Condition ($null -eq $wrapped.Error -and (Get-Row $wrapped 'DeviceGroupLink')[0].Status -eq 'Created') -Name 'A link result wrapped in value, as in Learn, is also read correctly'

# --- Scenario 13: user group excluded rather than included -------------------
Initialize-OfflineTenant
$null = Invoke-OfflineScenario -Apply
$pid13 = @($global:OfflineGraphStore['deviceManagement/configurationPolicies'])[0].id
$ug13 = @($global:OfflineGraphStore['groups'] | Where-Object displayName -eq $configuration.Naming.UserGroup)[0].id
$global:OfflineGraphStore["deviceManagement/configurationPolicies/$pid13/assignments"] = @([pscustomobject]@{ id = 'x'; target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.exclusionGroupAssignmentTarget'; groupId = $ug13 } })
$excluded = Invoke-OfflineScenario
$exRow = (Get-Row $excluded 'PolicyAssignment')[0]
Assert-RunTest -Condition ($exRow.Status -eq 'Drift' -and $exRow.Notes -like '*excluded*') -Name 'An exclusion of the user group is Drift, not Exists'

# --- Scenario 14: Microsoft 365 group as the device group --------------------
Initialize-OfflineTenant -Seed @(
    @{ Path = 'servicePrincipals'; Value = @($sp) },
    @{ Path = 'groups'; Value = @([pscustomobject]@{ id = 'grp-m365'; displayName = $configuration.Naming.DeviceGroup; description = ''; groupTypes = @('Unified'); securityEnabled = $true; mailEnabled = $true; isAssignableToRole = $false }) },
    @{ Path = 'groups/grp-m365/owners/microsoft.graph.servicePrincipal'; Value = @($sp) }
)
$m365 = Invoke-OfflineScenario -Apply
Assert-RunTest -Condition ((Get-Row $m365 'DeviceGroup')[0].Notes -like '*Microsoft 365 group*' -and $m365.Error -like '*Fix it before the policy is created*') -Name 'A Microsoft 365 group is refused as the device group'

# --- Scenario 15: an app name shared across platforms ------------------------
$crossPlatform = @(
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.iosStoreApp'; id = 'cp-ios'; displayName = 'Company Portal' },
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.androidManagedStoreApp'; id = 'cp-android'; displayName = 'Company Portal' },
    [pscustomobject]@{ '@odata.type' = '#microsoft.graph.winGetApp'; id = 'cp-win'; displayName = 'Company Portal' }
)
$cpOnly = Export-VariantConfiguration { param($t) $t.Replace('AllowedAppDisplayNames   = @()', "AllowedAppDisplayNames   = @('Company Portal')") }
Initialize-OfflineTenant -Seed @(@{ Path = 'deviceAppManagement/mobileApps'; Value = $crossPlatform })
$cpRun = Invoke-OfflineScenario -Apply -Configuration $cpOnly
$cpBody = @($cpRun.Log | Where-Object { $_.Method -eq 'POST' -and $_.Uri -like '*/configurationPolicies' })[0].Body | ConvertFrom-Json
$cpValue = @((Find-Setting -Settings @($cpBody.settings) -ShortId 'allowedappids').simpleSettingCollectionValue)[0].value
Assert-RunTest -Condition ($null -eq $cpRun.Error -and $cpValue -like '*cp-win*') -Name 'An app name shared with iOS and Android resolves to the Windows app'

# --- Scenario 16: paged collections ------------------------------------------
$manyApps = @(1..7 | ForEach-Object { [pscustomobject]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; id = "filler-$_"; displayName = "Filler $_" } }) + @($crossPlatform[2])
Initialize-OfflineTenant -Seed @(@{ Path = 'deviceAppManagement/mobileApps'; Value = $manyApps })
$global:OfflineGraphPageSize = 3
$paged = Invoke-OfflineScenario -Apply -Configuration $cpOnly
Assert-RunTest -Condition ($null -eq $paged.Error) -Name "Apply completes when every collection is paged (was: $($paged.Error))"
Assert-RunTest -Condition (@($paged.Log | Where-Object { $_.Uri -like '*offlineskip=*' }).Count -gt 0) -Name 'Paging follows @odata.nextLink'
$pagedSecond = Invoke-OfflineScenario -Configuration $cpOnly
Assert-RunTest -Condition (@($pagedSecond.Summary | Where-Object { $_.Type -ne 'DeviceGroupLink' -and $_.Status -ne 'Exists' }).Count -eq 0) -Name 'A paged second pass finds every object'

# --- Scenario 17: an unexpected setting on an existing policy ---------------
Initialize-OfflineTenant
$null = Invoke-OfflineScenario -Apply
$pid17 = @($global:OfflineGraphStore['deviceManagement/configurationPolicies'])[0].id
$k17 = "deviceManagement/configurationPolicies/$pid17/settings"
$global:OfflineGraphStore[$k17] = @($global:OfflineGraphStore[$k17]) + [pscustomobject]@{ id = 'extra'; settingInstance = [pscustomobject]@{ settingDefinitionId = "$($prefix)devicesecuritygroupids"; simpleSettingValue = [pscustomobject]@{ value = 'some-group' } } }
$extraRun = Invoke-OfflineScenario
Assert-RunTest -Condition ((Get-Row $extraRun 'DevicePreparationPolicy')[0].Notes -like '*Unexpected setting devicesecuritygroupids*') -Name 'A setting the package does not write is reported as drift'

Remove-Item -LiteralPath $cpOnly -Force -ErrorAction SilentlyContinue


# --- Scenario 18: -Apply -WhatIf --------------------------------------------
Initialize-OfflineTenant
$global:OfflineGraphLog = [System.Collections.Generic.List[object]]::new()
$whatIfDir = Join-Path ([System.IO.Path]::GetTempPath()) ('dpb-whatif-' + [guid]::NewGuid().ToString('n'))
& $scriptPath -TenantId $tenantId -Apply -WhatIf -LogDirectory $whatIfDir *>&1 | Out-Null
Assert-RunTest -Condition (@($global:OfflineGraphLog | Where-Object Method -ne 'GET').Count -eq 0) -Name '-Apply -WhatIf writes nothing to the tenant'
Assert-RunTest -Condition (@(Get-ChildItem -LiteralPath $whatIfDir -Filter '*-summary.json' -ErrorAction SilentlyContinue).Count -eq 1) -Name '-Apply -WhatIf still writes its summary'
Remove-Item -LiteralPath $whatIfDir -Recurse -Force -ErrorAction SilentlyContinue

foreach ($pass in $passes) { Write-Host "PASS  $pass" -ForegroundColor Green }
foreach ($failure in $failures) { Write-Host "FAIL  $failure" -ForegroundColor Red }

Write-Host ''
Write-Host "$($passes.Count) passed; $($failures.Count) failed."
if ($failures.Count -gt 0) { exit 1 }
