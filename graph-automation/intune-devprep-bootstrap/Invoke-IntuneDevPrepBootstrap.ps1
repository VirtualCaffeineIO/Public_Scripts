<#
.SYNOPSIS
Creates or audits a Windows Autopilot device preparation foundation in Microsoft Intune.

.DESCRIPTION
Report-only is the default. Supply -Apply to create missing objects. Existing objects
are never updated or deleted: configuration drift is reported for administrator review.

The package creates or audits, for one device class:
- Intune Provisioning Client service principal
- Assigned device security group owned by that service principal (enrollment time grouping)
- Assigned user security group
- Windows Autopilot device preparation policy (user-driven, Microsoft Entra join)
- The policy's device group link and user group assignment
- Intune assignment filter keyed on the policy name

It does not associate devices, upload corporate identifiers, or block personal
enrollment. Those are per-device or tenant-wide decisions documented in the runbook.

.EXAMPLE
./Invoke-IntuneDevPrepBootstrap.ps1 -TenantId 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'

.EXAMPLE
./Invoke-IntuneDevPrepBootstrap.ps1 -TenantId 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' -Apply
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Report')]
param(
    [Parameter(Mandatory)]
    [guid]$TenantId,

    [Parameter(ParameterSetName = 'Report')]
    [switch]$ReportOnly,

    [Parameter(Mandatory, ParameterSetName = 'Apply')]
    [switch]$Apply,

    [Parameter()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$ConfigurationPath = (Join-Path $PSScriptRoot 'IntuneDevPrepBootstrap.psd1'),

    [switch]$UseDeviceCodeAuth,
    [switch]$InstallGraphModules,

    [string]$LogDirectory = (Join-Path ([System.IO.Path]::GetTempPath()) 'IntuneDevPrepBootstrapLogs')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Configuration = $null
$script:WriteMode = $Apply.IsPresent
$script:Summary = [System.Collections.Generic.List[object]]::new()
$script:TranscriptStarted = $false
$script:RunTimestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$script:GraphV1 = 'https://graph.microsoft.com/v1.0'
$script:GraphBeta = 'https://graph.microsoft.com/beta'
$script:SettingPrefix = 'enrollment_autopilot_dpp_'
$script:TemplateIndex = @{}
$script:ResolvedApps = @()
$script:ProvisioningClient = $null

function Write-InfoMessage { param([string]$Message) Write-Host "[INFO] $Message" -ForegroundColor Cyan }
function Write-OkMessage   { param([string]$Message) Write-Host "[OK]   $Message" -ForegroundColor Green }
function Write-WarnMessage { param([string]$Message) Write-Host "[WARN] $Message" -ForegroundColor Yellow }
function Write-FailMessage { param([string]$Message) Write-Host "[FAIL] $Message" -ForegroundColor Red }

function Add-Summary {
    param(
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string]$Status,
        [string]$Notes = ''
    )

    $script:Summary.Add([pscustomobject]@{
        Type = $Type
        Name = $Name
        Action = $Action
        Status = $Status
        Notes = $Notes
    }) | Out-Null
}

function ConvertTo-NormalizedText {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    return (([string]$Value -replace "`r`n", "`n") -replace "`r", "`n").Trim()
}

function Get-ObjectPropertyValue {
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function ConvertTo-ODataLiteral {
    param([Parameter(Mandatory)][string]$Value)
    return $Value.Replace("'", "''")
}

function Assert-UniqueName {
    param([Parameter(Mandatory)][string[]]$Names, [Parameter(Mandatory)][string]$Category)
    $duplicates = $Names | Group-Object | Where-Object Count -gt 1
    if ($duplicates) {
        throw "$Category contains duplicate names: $($duplicates.Name -join ', ')"
    }
    if ($Names | Where-Object { [string]::IsNullOrWhiteSpace($_) }) {
        throw "$Category contains an empty name."
    }
}

function Import-AndValidateConfiguration {
    Write-InfoMessage "Loading configuration: $ConfigurationPath"
    $script:Configuration = Import-PowerShellDataFile -LiteralPath $ConfigurationPath

    if ($script:Configuration.SchemaVersion -ne '1.0') {
        throw "Unsupported configuration schema [$($script:Configuration.SchemaVersion)]. Expected [1.0]."
    }

    $n = $script:Configuration.Naming
    Assert-UniqueName -Category 'Object names' -Names @($n.Policy, $n.DeviceGroup, $n.UserGroup, $n.Filter)
    Assert-UniqueName -Category 'Group names' -Names @($n.DeviceGroup, $n.UserGroup)

    # The policy name becomes enrollmentProfileName on every device it
    # provisions. A device enrolling through Autopilot for existing devices
    # reports OfflineAutopilotprofile-<correlator ID>, so a policy named with
    # that prefix could be impersonated and the filter below would follow it.
    if ($n.Policy -match '["\\]') {
        throw "Policy name [$($n.Policy)] contains a quote or backslash, which would break the generated filter rule."
    }
    if ($n.Policy -like 'OfflineAutopilotprofile-*') {
        throw "Policy name [$($n.Policy)] uses the reserved OfflineAutopilotprofile- prefix, which a device can impersonate by reporting a matching correlator ID."
    }

    $p = $script:Configuration.Policy
    $apps = @($p.AllowedAppDisplayNames)
    if ($apps.Count -gt 0) {
        Assert-UniqueName -Category 'Allowed application names' -Names $apps
    }
    if ($p.EnableDesktopOnboarding -and $apps.Count -eq 0) {
        throw 'EnableDesktopOnboarding requires Company Portal 11.2.2099.0 or later among AllowedAppDisplayNames, and no allowed applications are configured. The package cannot check the Company Portal version; that stays with the operator.'
    }

    $script:FilterDefinition = @{
        DisplayName = $n.Filter
        Description = "Devices provisioned by the [$($n.Policy)] device preparation policy"
        Platform = 'windows10AndLater'
        Rule = "(device.enrollmentProfileName -eq `"$($n.Policy)`")"
    }

    Write-OkMessage 'Configuration validation passed.'
}

function Test-PowerShellVersion {
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw "PowerShell 7 or later is required. Current version: $($PSVersionTable.PSVersion)"
    }
}

function Initialize-GraphAuthenticationModule {
    $minimum = [version]$script:Configuration.Graph.MinimumModuleVersion
    $installed = Get-Module -ListAvailable Microsoft.Graph.Authentication |
        Sort-Object Version -Descending | Select-Object -First 1

    if (-not $installed -or $installed.Version -lt $minimum) {
        if (-not $InstallGraphModules) {
            throw "Microsoft.Graph.Authentication $minimum or later is required. Rerun with -InstallGraphModules to install it for the current user."
        }
        Write-InfoMessage "Installing Microsoft.Graph.Authentication $minimum or later for the current user..."
        Install-Module Microsoft.Graph.Authentication -Scope CurrentUser -MinimumVersion $minimum -Force -AllowClobber
    }

    Import-Module Microsoft.Graph.Authentication -MinimumVersion $minimum -Force
    Write-OkMessage "Microsoft.Graph.Authentication $((Get-Module Microsoft.Graph.Authentication).Version) loaded."
}

function Start-PackageLogging {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only to the operator-supplied log directory; the tenant confirmation covers the run.')]
    param()

    # Logs are written even under -WhatIf; a what-if run is the one most worth keeping a record of.
    New-Item -ItemType Directory -Path $LogDirectory -Force -WhatIf:$false | Out-Null
    $transcriptPath = Join-Path $LogDirectory "IntuneDevPrepBootstrap-$script:RunTimestamp.log"
    try {
        Start-Transcript -LiteralPath $transcriptPath -Force -WhatIf:$false | Out-Null
        $script:TranscriptStarted = $true
        Write-InfoMessage "Transcript: $transcriptPath"
    }
    catch {
        Write-WarnMessage "Transcript could not be started: $($_.Exception.Message)"
    }
}

function Export-PackageSummary {
    if (-not (Test-Path -LiteralPath $LogDirectory)) { return }
    $base = Join-Path $LogDirectory "IntuneDevPrepBootstrap-$script:RunTimestamp-summary"
    @($script:Summary) | Export-Csv -LiteralPath "$base.csv" -Force -WhatIf:$false
    @($script:Summary) | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath "$base.json" -Encoding utf8 -WhatIf:$false
    Write-InfoMessage "Summary: $base.csv"
}

function Get-GraphScope {
    param([switch]$RequireApplicationWrite)

    $scopes = [System.Collections.Generic.List[string]]::new()
    if ($script:WriteMode) {
        $scopes.Add('Group.ReadWrite.All')
        $scopes.Add('DeviceManagementConfiguration.ReadWrite.All')
    }
    else {
        $scopes.Add('Group.Read.All')
        $scopes.Add('DeviceManagementConfiguration.Read.All')
    }

    if ($RequireApplicationWrite) { $scopes.Add('Application.ReadWrite.All') }
    else { $scopes.Add('Application.Read.All') }

    if (@($script:Configuration.Policy.AllowedAppDisplayNames).Count -gt 0) {
        $scopes.Add('DeviceManagementApps.Read.All')
    }

    return @($scopes | Sort-Object -Unique)
}

function Connect-ValidatedGraph {
    param([switch]$RequireApplicationWrite)

    if (Get-Command Disconnect-MgGraph -ErrorAction SilentlyContinue) {
        Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
    }
    $scopes = Get-GraphScope -RequireApplicationWrite:$RequireApplicationWrite
    Write-InfoMessage "Connecting to tenant [$TenantId]..."

    $parameters = @{
        TenantId = $TenantId.Guid
        Scopes = $scopes
        ContextScope = 'Process'
        NoWelcome = $true
    }
    if ($UseDeviceCodeAuth) { $parameters.UseDeviceAuthentication = $true }
    Connect-MgGraph @parameters

    $context = Get-MgContext
    if (-not $context) { throw 'Microsoft Graph authentication did not return a context.' }
    if ([guid]$context.TenantId -ne $TenantId) {
        throw "Authenticated tenant [$($context.TenantId)] does not match requested tenant [$TenantId]."
    }

    Write-OkMessage "Authenticated account: $($context.Account)"
    Write-OkMessage "Verified tenant ID: $($context.TenantId)"
    return $context
}

function Get-HttpStatusCode {
    param([Parameter(Mandatory)][object]$Exception)
    $response = Get-ObjectPropertyValue -InputObject $Exception -Name 'Response'
    foreach ($candidate in @(
        (Get-ObjectPropertyValue -InputObject $Exception -Name 'ResponseStatusCode'),
        (Get-ObjectPropertyValue -InputObject $response -Name 'StatusCode'),
        (Get-ObjectPropertyValue -InputObject $Exception -Name 'StatusCode')
    )) {
        if ($null -ne $candidate) {
            try { return [int]$candidate }
            catch { Write-Debug "Status code candidate was not an integer: $candidate" }
        }
    }
    return $null
}

function Get-RetryAfterDelay {
    param([Parameter(Mandatory)][object]$Exception)
    $response = Get-ObjectPropertyValue -InputObject $Exception -Name 'Response'
    $headers = Get-ObjectPropertyValue -InputObject $response -Name 'Headers'
    if ($null -eq $headers) { return $null }
    try {
        $values = $null
        if ($headers.TryGetValues('Retry-After', [ref]$values)) {
            foreach ($value in @($values)) {
                $parsed = 0
                if ([int]::TryParse([string]$value, [ref]$parsed) -and $parsed -gt 0) { return $parsed }
            }
        }
    }
    catch {
        Write-Debug "Retry-After header could not be read: $($_.Exception.Message)"
    }
    return $null
}

function Invoke-GraphRequestWithRetry {
    param(
        [Parameter(Mandatory)][ValidateSet('GET','POST')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [AllowNull()][object]$Body,
        # Status codes that mean "not visible yet" immediately after a create in
        # another service. Retried on the same backoff as throttling.
        [int[]]$AlsoRetryOn = @()
    )

    $maximum = [int]$script:Configuration.Graph.MaximumRetryCount
    $initial = [int]$script:Configuration.Graph.InitialRetrySeconds

    for ($attempt = 1; $attempt -le $maximum; $attempt++) {
        try {
            $parameters = @{
                Method = $Method
                Uri = $Uri
                OutputType = 'PSObject'
            }
            if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
                $parameters.Body = ($Body | ConvertTo-Json -Depth 40)
                $parameters.ContentType = 'application/json'
            }
            return Invoke-MgGraphRequest @parameters
        }
        catch {
            $status = Get-HttpStatusCode -Exception $_.Exception
            $retryable = $status -in (@(429, 500, 502, 503, 504) + $AlsoRetryOn)
            if (-not $retryable -or $attempt -eq $maximum) { throw }

            $delay = Get-RetryAfterDelay -Exception $_.Exception
            if ($null -eq $delay) {
                $delay = [math]::Min(60, ($initial * [math]::Pow(2, $attempt - 1)) + (Get-Random -Minimum 0 -Maximum 3))
            }
            $delay = [math]::Min(300, $delay)
            Write-WarnMessage "Graph returned HTTP $status. Retrying in $delay seconds (attempt $attempt of $maximum)."
            Start-Sleep -Seconds $delay
        }
    }

    throw "Graph request $Method $Uri exhausted $maximum attempts without a response."
}

function Get-GraphCollection {
    param([Parameter(Mandatory)][string]$Uri)
    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Uri
    while ($next) {
        $response = Invoke-GraphRequestWithRetry -Method GET -Uri $next
        foreach ($item in @(Get-ObjectPropertyValue -InputObject $response -Name 'value')) {
            if ($null -ne $item) { $items.Add($item) }
        }
        $next = Get-ObjectPropertyValue -InputObject $response -Name '@odata.nextLink'
    }
    return @($items)
}

function Wait-ForGraphObject {
    param(
        [Parameter(Mandatory)][scriptblock]$Lookup,
        [Parameter(Mandatory)][string]$Description
    )
    $deadline = (Get-Date).AddSeconds([int]$script:Configuration.Graph.ConsistencyTimeoutSeconds)
    do {
        $result = & $Lookup
        if ($null -ne $result) { return $result }
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    throw "Timed out waiting for Graph consistency: $Description"
}

function Select-UniqueByProperty {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][string]$Property,
        [Parameter(Mandatory)][string]$Value,
        [Parameter(Mandatory)][string]$ObjectType
    )
    $found = @($Items | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name $Property) -eq $Value })
    if ($found.Count -gt 1) {
        throw "Multiple $ObjectType objects use the name [$Value]. Resolve duplicates before continuing."
    }
    if ($found.Count -eq 1) { return $found[0] }
    return $null
}

function Get-UniqueGroupByDisplayName {
    param([Parameter(Mandatory)][string]$DisplayName)
    $safe = ConvertTo-ODataLiteral -Value $DisplayName
    $filter = [uri]::EscapeDataString("displayName eq '$safe'")
    $groups = @(Get-GraphCollection -Uri "$script:GraphV1/groups?`$filter=$filter&`$select=id,displayName,description,groupTypes,mailEnabled,securityEnabled,isAssignableToRole")
    return Select-UniqueByProperty -Items $groups -Property 'displayName' -Value $DisplayName -ObjectType 'group'
}

# --- Intune Provisioning Client ------------------------------------------------

function Get-ProvisioningClient {
    $appId = $script:Configuration.IntuneProvisioningClient.AppId
    $filter = [uri]::EscapeDataString("appId eq '$(ConvertTo-ODataLiteral -Value $appId)'")
    $found = @(Get-GraphCollection -Uri "$script:GraphV1/servicePrincipals?`$filter=$filter&`$select=id,appId,displayName")
    if ($found.Count -gt 1) { throw "Multiple service principals use appId [$appId]." }
    if ($found.Count -eq 1) { return $found[0] }
    return $null
}

function Initialize-ProvisioningClient {
    $definition = $script:Configuration.IntuneProvisioningClient
    $label = "$($definition.DisplayName) ($($definition.AppId))"
    $sp = Get-ProvisioningClient
    if ($sp) {
        # Some tenants carry this principal as Intune Autopilot ConfidentialClient.
        # The app ID is what matters, so a different display name is a note, not drift.
        $spName = Get-ObjectPropertyValue -InputObject $sp -Name 'displayName'
        $notes = if ($spName -and $spName -ne $definition.DisplayName) { "Present as [$spName]" } else { '' }
        Write-OkMessage "$label exists."
        Add-Summary -Type 'ServicePrincipal' -Name $label -Action 'Check' -Status 'Exists' -Notes $notes
        $script:ProvisioningClient = $sp
        return
    }

    if (-not $script:WriteMode) {
        Write-WarnMessage "$label is missing."
        Add-Summary -Type 'ServicePrincipal' -Name $label -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
        return
    }

    Write-InfoMessage 'Requesting Application.ReadWrite.All because the service principal is missing.'
    $null = Connect-ValidatedGraph -RequireApplicationWrite
    $null = Invoke-GraphRequestWithRetry -Method POST -Uri "$script:GraphV1/servicePrincipals" -Body @{ appId = $definition.AppId }
    $script:ProvisioningClient = Wait-ForGraphObject -Description $label -Lookup { Get-ProvisioningClient }
    Write-OkMessage "$label created."
    Add-Summary -Type 'ServicePrincipal' -Name $label -Action 'Create' -Status 'Created'
}

# --- Groups --------------------------------------------------------------------

function New-AssignedSecurityGroup {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called only in an apply run, after the single high-impact ShouldProcess confirmation for the whole tenant change.')]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Description)
    $mailNickname = (($Name.ToLowerInvariant() -replace '[^a-z0-9]', '') + 'group')
    if ($mailNickname.Length -gt 64) { $mailNickname = $mailNickname.Substring(0, 64) }
    $body = @{
        displayName = $Name
        description = $Description
        mailEnabled = $false
        mailNickname = $mailNickname
        securityEnabled = $true
        isAssignableToRole = $false
    }
    $null = Invoke-GraphRequestWithRetry -Method POST -Uri "$script:GraphV1/groups" -Body $body
    return Wait-ForGraphObject -Description $Name -Lookup { Get-UniqueGroupByDisplayName -DisplayName $Name }
}

function Get-GroupOwnerAppId {
    param([Parameter(Mandatory)][string]$GroupId)
    # The plain owners list on v1.0 can leave out the Intune Provisioning Client
    # even when it is an owner: in a live tenant it returned nothing while a
    # second add was refused as a duplicate. The servicePrincipal cast returns it.
    $owners = @(Get-GraphCollection -Uri "$script:GraphV1/groups/$GroupId/owners/microsoft.graph.servicePrincipal?`$select=id,appId")
    return @($owners | ForEach-Object { Get-ObjectPropertyValue -InputObject $_ -Name 'appId' } | Where-Object { $_ })
}

function Initialize-DeviceGroup {
    $name = $script:Configuration.Naming.DeviceGroup
    $appId = $script:Configuration.IntuneProvisioningClient.AppId
    Write-InfoMessage "Checking device group: $name"
    $group = Get-UniqueGroupByDisplayName -DisplayName $name

    if ($group) {
        $drift = @()
        if (@(Get-ObjectPropertyValue -InputObject $group -Name 'groupTypes') -contains 'DynamicMembership') { $drift += 'Group is dynamic; enrollment time grouping needs an assigned group' }
        if ((Get-ObjectPropertyValue -InputObject $group -Name 'securityEnabled') -eq $false) { $drift += 'Group is not security enabled' }
        if ((Get-ObjectPropertyValue -InputObject $group -Name 'mailEnabled') -eq $true -or @(Get-ObjectPropertyValue -InputObject $group -Name 'groupTypes') -contains 'Unified') { $drift += 'Group is a Microsoft 365 group; enrollment time grouping needs a security group' }
        if ((Get-ObjectPropertyValue -InputObject $group -Name 'isAssignableToRole') -eq $true) { $drift += 'Group is role-assignable' }
        if (@(Get-GroupOwnerAppId -GroupId $group.id) -notcontains $appId) {
            $drift += "Intune Provisioning Client ($appId) is not an owner"
        }
        $status = if ($drift.Count) { 'Drift' } else { 'Exists' }
        if ($drift.Count) { Write-WarnMessage "$name drift: $($drift -join '; ')" } else { Write-OkMessage "$name exists." }
        Add-Summary -Type 'DeviceGroup' -Name $name -Action 'Check' -Status $status -Notes ($drift -join '; ')
        return [pscustomobject]@{ Group = $group; Usable = ($drift.Count -eq 0) }
    }

    if (-not $script:WriteMode) {
        Write-WarnMessage "$name is missing."
        Add-Summary -Type 'DeviceGroup' -Name $name -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
        return $null
    }
    if (-not $script:ProvisioningClient) {
        throw "Cannot create [$name] without the Intune Provisioning Client service principal to own it."
    }

    $group = New-AssignedSecurityGroup -Name $name -Description "Enrollment time group for $($script:Configuration.Naming.Policy). Devices are added during setup. Do not add members."
    $ownerBody = @{ '@odata.id' = "$script:GraphV1/directoryObjects/$($script:ProvisioningClient.id)" }
    # A group that has just been created can briefly answer 404 to an owner
    # write. Treat that as not visible yet rather than as a failure.
    $null = Invoke-GraphRequestWithRetry -Method POST -Uri "$script:GraphV1/groups/$($group.id)/owners/`$ref" -Body $ownerBody -AlsoRetryOn @(404)
    $null = Wait-ForGraphObject -Description "$name owner" -Lookup {
        if (@(Get-GroupOwnerAppId -GroupId $group.id) -contains $appId) { $true } else { $null }
    }
    Write-OkMessage "$name created with the Intune Provisioning Client as owner."
    Add-Summary -Type 'DeviceGroup' -Name $name -Action 'Create' -Status 'Created' -Notes "Id: $($group.id)"
    return [pscustomobject]@{ Group = $group; Usable = $true }
}

function Initialize-UserGroup {
    $name = $script:Configuration.Naming.UserGroup
    Write-InfoMessage "Checking user group: $name"
    $group = Get-UniqueGroupByDisplayName -DisplayName $name

    if ($group) {
        $drift = @()
        if ((Get-ObjectPropertyValue -InputObject $group -Name 'securityEnabled') -eq $false) { $drift += 'Group is not security enabled' }
        $status = if ($drift.Count) { 'Drift' } else { 'Exists' }
        $membership = if (@(Get-ObjectPropertyValue -InputObject $group -Name 'groupTypes') -contains 'DynamicMembership') { 'Dynamic membership' } else { 'Assigned membership' }
        Add-Summary -Type 'UserGroup' -Name $name -Action 'Check' -Status $status -Notes ((@($membership) + $drift) -join '; ')
        if ($drift.Count) { Write-WarnMessage "$name drift: $($drift -join '; ')" } else { Write-OkMessage "$name exists ($membership)." }
        return $group
    }

    if (-not $script:WriteMode) {
        Write-WarnMessage "$name is missing."
        Add-Summary -Type 'UserGroup' -Name $name -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
        return $null
    }

    $group = New-AssignedSecurityGroup -Name $name -Description "Users who receive the $($script:Configuration.Naming.Policy) device preparation policy when they set up a device."
    Write-OkMessage "$name created. It has no members: add the users who will set up devices of this class."
    Add-Summary -Type 'UserGroup' -Name $name -Action 'Create' -Status 'Created' -Notes "Id: $($group.id). Created empty; add members."
    return $group
}

# --- Settings template ---------------------------------------------------------

function Import-PolicyTemplate {
    # Instance and value template IDs, option item IDs and value rules are read
    # from the live template on every run, never stored in the package. A
    # template Microsoft revises is detected here rather than written blind.
    $templateId = $script:Configuration.Graph.DevicePreparationTemplateId
    Write-InfoMessage "Reading device preparation template: $templateId"
    $entries = @(Get-GraphCollection -Uri "$script:GraphBeta/deviceManagement/configurationPolicyTemplates/$templateId/settingTemplates?`$expand=settingDefinitions")
    if ($entries.Count -eq 0) {
        throw "Device preparation template [$templateId] returned no setting templates. It may have been retired; check configurationPolicyTemplates for the current Device Preparation template."
    }

    $definitions = @{}
    foreach ($entry in $entries) {
        foreach ($definition in @(Get-ObjectPropertyValue -InputObject $entry -Name 'settingDefinitions')) {
            if ($null -ne $definition) { $definitions[$definition.id] = $definition }
        }
    }

    $index = @{}
    foreach ($entry in $entries) {
        $instance = Get-ObjectPropertyValue -InputObject $entry -Name 'settingInstanceTemplate'
        if ($null -eq $instance) { continue }
        $valueTemplate = $null
        foreach ($property in @('choiceSettingValueTemplate', 'simpleSettingValueTemplate', 'simpleSettingCollectionValueTemplate')) {
            $candidate = Get-ObjectPropertyValue -InputObject $instance -Name $property
            if ($null -ne $candidate) { $valueTemplate = $candidate; break }
        }
        $index[$instance.settingDefinitionId] = [pscustomobject]@{
            InstanceTemplateId = $instance.settingInstanceTemplateId
            ValueTemplateId = Get-ObjectPropertyValue -InputObject $valueTemplate -Name 'settingValueTemplateId'
            Definition = $definitions[$instance.settingDefinitionId]
        }
    }
    # Child settings have definitions but no instance template of their own.
    foreach ($id in $definitions.Keys) {
        if (-not $index.ContainsKey($id)) {
            $index[$id] = [pscustomobject]@{ InstanceTemplateId = $null; ValueTemplateId = $null; Definition = $definitions[$id] }
        }
    }

    $required = @('deploymentmode','deploymenttype','jointype','accountype','timeout','customerrormessage',
        'allowskip','allowdiagnostics','language','skipkeyboard','skipeula','skipexpress','forcedenrollment',
        'applydevicerenametemplate','devicerenametemplate','allowedappids','enablecue')
    $missing = @($required | Where-Object { -not $index.ContainsKey("$script:SettingPrefix$_") -or $null -eq $index["$script:SettingPrefix$_"].Definition })
    if ($missing.Count) {
        throw "Template [$templateId] does not define: $($missing -join ', '). The package was built against a template that carries every one of these; stop and revalidate."
    }

    $script:TemplateIndex = $index
    Write-OkMessage "Template loaded: $($entries.Count) setting templates."
}

function Get-TemplateEntry {
    param([Parameter(Mandatory)][string]$ShortId)
    return $script:TemplateIndex["$script:SettingPrefix$ShortId"]
}

function Resolve-ChoiceOption {
    param([Parameter(Mandatory)][string]$ShortId, [Parameter(Mandatory)][string]$DisplayName)
    $definition = (Get-TemplateEntry -ShortId $ShortId).Definition
    $found = @(@($definition.options) | Where-Object { $_.displayName -eq $DisplayName })
    if ($found.Count -ne 1) {
        $available = (@($definition.options) | Select-Object -First 12 | ForEach-Object { $_.displayName }) -join ', '
        throw "Setting [$ShortId] has no single option named [$DisplayName]. Options include: $available"
    }
    return $found[0].itemId
}

function ConvertTo-YesNo { param([bool]$Value) if ($Value) { 'Yes' } else { 'No' } }
function ConvertTo-HideShow { param([bool]$Value) if ($Value) { 'Hide' } else { 'Show' } }

function Get-ChoiceInstance {
    param([Parameter(Mandatory)][string]$ShortId, [Parameter(Mandatory)][string]$OptionName, [object[]]$Children = @())
    $entry = Get-TemplateEntry -ShortId $ShortId
    return @{
        '@odata.type' = '#microsoft.graph.deviceManagementConfigurationChoiceSettingInstance'
        settingDefinitionId = "$script:SettingPrefix$ShortId"
        settingInstanceTemplateReference = @{ settingInstanceTemplateId = $entry.InstanceTemplateId }
        choiceSettingValue = @{
            '@odata.type' = '#microsoft.graph.deviceManagementConfigurationChoiceSettingValue'
            value = Resolve-ChoiceOption -ShortId $ShortId -DisplayName $OptionName
            settingValueTemplateReference = @{ settingValueTemplateId = $entry.ValueTemplateId; useTemplateDefault = $false }
            children = @($Children)
        }
    }
}

function Get-SimpleInstance {
    param(
        [Parameter(Mandatory)][string]$ShortId,
        [Parameter(Mandatory)][object]$Value,
        [Parameter(Mandatory)][ValidateSet('Integer','String')][string]$ValueType,
        [switch]$Child
    )
    $entry = Get-TemplateEntry -ShortId $ShortId
    $value = @{
        '@odata.type' = "#microsoft.graph.deviceManagementConfiguration$($ValueType)SettingValue"
        value = $Value
    }
    $instance = @{
        '@odata.type' = '#microsoft.graph.deviceManagementConfigurationSimpleSettingInstance'
        settingDefinitionId = "$script:SettingPrefix$ShortId"
        simpleSettingValue = $value
    }
    # Child settings carry no template reference in policies the admin center
    # creates, so this package does not invent one.
    if (-not $Child) {
        $instance.settingInstanceTemplateReference = @{ settingInstanceTemplateId = $entry.InstanceTemplateId }
        $value.settingValueTemplateReference = @{ settingValueTemplateId = $entry.ValueTemplateId; useTemplateDefault = $false }
    }
    return $instance
}

function Assert-PolicyValue {
    $p = $script:Configuration.Policy
    $a = $script:Configuration.AssociatedDevicesOnly

    $timeout = (Get-TemplateEntry -ShortId 'timeout').Definition.valueDefinition
    $minimum = Get-ObjectPropertyValue -InputObject $timeout -Name 'minimumValue'
    $maximum = Get-ObjectPropertyValue -InputObject $timeout -Name 'maximumValue'
    if (($null -ne $minimum -and [int]$p.TimeoutMinutes -lt [int]$minimum) -or ($null -ne $maximum -and [int]$p.TimeoutMinutes -gt [int]$maximum)) {
        throw "TimeoutMinutes [$($p.TimeoutMinutes)] is outside the template's range [$minimum, $maximum]."
    }

    $message = (Get-TemplateEntry -ShortId 'customerrormessage').Definition.valueDefinition
    $maxLength = Get-ObjectPropertyValue -InputObject $message -Name 'maximumLength'
    if ($null -ne $maxLength -and ([string]$p.CustomErrorMessage).Length -gt [int]$maxLength) {
        throw "CustomErrorMessage is longer than the template allows ($maxLength characters)."
    }

    if (-not [string]::IsNullOrWhiteSpace($a.DeviceNameTemplate)) {
        $rule = Get-ObjectPropertyValue -InputObject (Get-TemplateEntry -ShortId 'devicerenametemplate').Definition.valueDefinition -Name 'inputValidationSchema'
        if ($rule -and ($a.DeviceNameTemplate -cnotmatch $rule)) {
            throw "DeviceNameTemplate [$($a.DeviceNameTemplate)] does not satisfy the template's naming rule."
        }
    }

    $maxApps = Get-ObjectPropertyValue -InputObject (Get-TemplateEntry -ShortId 'allowedappids').Definition -Name 'maximumCount'
    if ($null -ne $maxApps -and @($p.AllowedAppDisplayNames).Count -gt [int]$maxApps) {
        throw "AllowedAppDisplayNames lists $(@($p.AllowedAppDisplayNames).Count) apps; the template allows $maxApps."
    }

    # Resolving every choice now means a bad option name stops the run before
    # anything is written.
    $null = Get-ExpectedSetting
}

# --- Applications --------------------------------------------------------------

function Resolve-AllowedApplication {
    $names = @($script:Configuration.Policy.AllowedAppDisplayNames)
    if ($names.Count -eq 0) {
        $script:ResolvedApps = @()
        Write-OkMessage 'No essential applications are configured.'
        return
    }

    # The app types device preparation documents: line-of-business (MSI and
    # MSIX), Win32, Microsoft Store apps through WinGet, Microsoft 365 apps,
    # Enterprise App Catalog apps and their auto-update variant. Matching only
    # these keeps an iOS or Android app of the same name, Company Portal for
    # instance, from making a Windows name ambiguous.
    $supported = @(
        '#microsoft.graph.win32LobApp', '#microsoft.graph.windowsMobileMSI', '#microsoft.graph.windowsUniversalAppX',
        '#microsoft.graph.winGetApp', '#microsoft.graph.officeSuiteApp',
        '#microsoft.graph.win32CatalogApp', '#microsoft.graph.windowsAutoUpdateCatalogApp'
    )
    $apps = @(Get-GraphCollection -Uri "$script:GraphBeta/deviceAppManagement/mobileApps?`$select=id,displayName")
    $resolved = @()
    foreach ($name in $names) {
        $named = @($apps | Where-Object displayName -eq $name)
        $found = @($named | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name '@odata.type') -in $supported })
        if ($found.Count -ne 1) {
            $types = (@($named | ForEach-Object { Get-ObjectPropertyValue -InputObject $_ -Name '@odata.type' }) | Sort-Object -Unique) -join ', '
            throw "Essential application [$name] matched $($found.Count) Windows applications of a type device preparation supports; exactly one is required. Apps with this name: $($named.Count) ($types)."
        }
        $resolved += [pscustomobject]@{ id = $found[0].id; type = (Get-ObjectPropertyValue -InputObject $found[0] -Name '@odata.type'); displayName = $name }
    }
    $script:ResolvedApps = $resolved
    Write-OkMessage "Resolved $($resolved.Count) essential application(s)."
}

function ConvertTo-AppReference {
    param([Parameter(Mandatory)][object]$App)
    # The admin center stores each app as a compact JSON string with id first.
    return ([ordered]@{ id = $App.id; type = $App.type } | ConvertTo-Json -Compress)
}

# --- Policy --------------------------------------------------------------------

function Get-ExpectedSetting {
    $p = $script:Configuration.Policy
    $a = $script:Configuration.AssociatedDevicesOnly
    $settings = [System.Collections.Generic.List[object]]::new()

    $settings.Add((Get-ChoiceInstance -ShortId 'deploymentmode' -OptionName 'User-driven'))
    $settings.Add((Get-ChoiceInstance -ShortId 'deploymenttype' -OptionName 'Single user'))
    $settings.Add((Get-ChoiceInstance -ShortId 'jointype' -OptionName 'Microsoft Entra joined'))
    $settings.Add((Get-ChoiceInstance -ShortId 'accountype' -OptionName $p.UserAccountType))
    $settings.Add((Get-SimpleInstance -ShortId 'timeout' -Value ([int]$p.TimeoutMinutes) -ValueType Integer))
    $settings.Add((Get-SimpleInstance -ShortId 'customerrormessage' -Value ([string]$p.CustomErrorMessage) -ValueType String))
    $settings.Add((Get-ChoiceInstance -ShortId 'allowskip' -OptionName (ConvertTo-YesNo $p.AllowSkipAfterFailure)))
    $settings.Add((Get-ChoiceInstance -ShortId 'allowdiagnostics' -OptionName (ConvertTo-YesNo $p.ShowDiagnosticsLink)))
    $settings.Add((Get-ChoiceInstance -ShortId 'language' -OptionName $a.Language))
    $settings.Add((Get-ChoiceInstance -ShortId 'skipkeyboard' -OptionName (ConvertTo-YesNo $a.AutomaticallyConfigureKeyboard)))
    $settings.Add((Get-ChoiceInstance -ShortId 'skipeula' -OptionName (ConvertTo-HideShow $a.HideLicenseTerms)))
    $settings.Add((Get-ChoiceInstance -ShortId 'skipexpress' -OptionName (ConvertTo-HideShow $a.HidePrivacySettings)))
    $settings.Add((Get-ChoiceInstance -ShortId 'forcedenrollment' -OptionName (ConvertTo-HideShow $a.HideChangeAccountOptions)))

    if ([string]::IsNullOrWhiteSpace($a.DeviceNameTemplate)) {
        $settings.Add((Get-ChoiceInstance -ShortId 'applydevicerenametemplate' -OptionName 'No'))
    }
    else {
        $child = Get-SimpleInstance -ShortId 'devicerenametemplate' -Value ([string]$a.DeviceNameTemplate) -ValueType String -Child
        $settings.Add((Get-ChoiceInstance -ShortId 'applydevicerenametemplate' -OptionName 'Yes' -Children @($child)))
    }

    if (@($script:ResolvedApps).Count -gt 0) {
        $entry = Get-TemplateEntry -ShortId 'allowedappids'
        $settings.Add(@{
            '@odata.type' = '#microsoft.graph.deviceManagementConfigurationSimpleSettingCollectionInstance'
            settingDefinitionId = "$($script:SettingPrefix)allowedappids"
            settingInstanceTemplateReference = @{ settingInstanceTemplateId = $entry.InstanceTemplateId }
            simpleSettingCollectionValue = @($script:ResolvedApps | ForEach-Object {
                @{ '@odata.type' = '#microsoft.graph.deviceManagementConfigurationStringSettingValue'; value = (ConvertTo-AppReference -App $_) }
            })
        })
    }

    $settings.Add((Get-ChoiceInstance -ShortId 'enablecue' -OptionName (ConvertTo-YesNo $p.EnableDesktopOnboarding)))
    return @($settings)
}

function Get-PolicyBody {
    $n = $script:Configuration.Naming
    $p = $script:Configuration.Policy
    return @{
        name = $n.Policy
        description = $p.Description
        platforms = 'windows10'
        technologies = 'enrollment'
        roleScopeTagIds = @($p.RoleScopeTagIds)
        templateReference = @{ templateId = $script:Configuration.Graph.DevicePreparationTemplateId }
        settings = @(Get-ExpectedSetting | ForEach-Object {
            @{ '@odata.type' = '#microsoft.graph.deviceManagementConfigurationSetting'; settingInstance = $_ }
        })
    }
}

function ConvertTo-SettingMap {
    # Flattens setting instances to definitionId -> comparable string so a
    # policy read back from Graph and a policy this package would write can be
    # compared one setting at a time.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Instances)
    $map = @{}
    $queue = [System.Collections.Generic.Queue[object]]::new()
    foreach ($instance in $Instances) { $queue.Enqueue($instance) }
    while ($queue.Count -gt 0) {
        $instance = $queue.Dequeue()
        $id = Get-ObjectPropertyValue -InputObject $instance -Name 'settingDefinitionId'
        $choice = Get-ObjectPropertyValue -InputObject $instance -Name 'choiceSettingValue'
        $simple = Get-ObjectPropertyValue -InputObject $instance -Name 'simpleSettingValue'
        $collection = Get-ObjectPropertyValue -InputObject $instance -Name 'simpleSettingCollectionValue'
        if ($null -ne $choice) {
            $map[$id] = [string](Get-ObjectPropertyValue -InputObject $choice -Name 'value')
            foreach ($child in @(Get-ObjectPropertyValue -InputObject $choice -Name 'children')) {
                if ($null -ne $child) { $queue.Enqueue($child) }
            }
        }
        elseif ($null -ne $simple) {
            $map[$id] = ConvertTo-NormalizedText (Get-ObjectPropertyValue -InputObject $simple -Name 'value')
        }
        elseif ($null -ne $collection) {
            # Compare the referenced object IDs, not the JSON text, so key order
            # or spacing written by another client is not reported as drift.
            $ids = foreach ($item in @($collection)) {
                $text = [string](Get-ObjectPropertyValue -InputObject $item -Name 'value')
                try { ($text | ConvertFrom-Json).id } catch { $text }
            }
            $map[$id] = (@($ids | Sort-Object) -join ',')
        }
    }
    return $map
}

function Get-PolicyUri {
    # Address a configuration policy with the quoted-key form. Tested live on
    # 2026-12-09: setEnrollmentTimeDeviceMembershipTarget sent to
    # configurationPolicies/{id}/... was rejected with "The Settings field is
    # required", and an assign sent the same way answered 200 without the
    # assignment appearing. The configurationPolicies('{id}') form worked for both.
    param([Parameter(Mandatory)][string]$PolicyId)
    return "$script:GraphBeta/deviceManagement/configurationPolicies('$PolicyId')"
}

function Get-DevicePreparationPolicy {
    $name = $script:Configuration.Naming.Policy
    $policies = @(Get-GraphCollection -Uri "$script:GraphBeta/deviceManagement/configurationPolicies?`$select=id,name,description,technologies,platforms,templateReference,roleScopeTagIds")
    $enrollment = @($policies | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name 'technologies') -match 'enrollment' })
    return Select-UniqueByProperty -Items $enrollment -Property 'name' -Value $name -ObjectType 'device preparation policy'
}

function Get-LinkResult {
    # Read live on 2026-12-09, the action returns validationSucceeded at the top
    # level. Learn's generated example wraps it in value; accept either.
    param([AllowNull()][object]$Response)
    $wrapped = Get-ObjectPropertyValue -InputObject $Response -Name 'value'
    if ($null -ne $wrapped -and $null -ne (Get-ObjectPropertyValue -InputObject $wrapped -Name 'validationSucceeded')) { return $wrapped }
    return $Response
}

function Initialize-Policy {
    param([AllowNull()][object]$DeviceGroup)
    $name = $script:Configuration.Naming.Policy
    $linkLabel = "$name -> $($script:Configuration.Naming.DeviceGroup)"
    Write-InfoMessage "Checking device preparation policy: $name"
    $policy = Get-DevicePreparationPolicy

    if ($policy) {
        $drift = @()
        $templateId = Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $policy -Name 'templateReference') -Name 'templateId'
        if ($templateId -ne $script:Configuration.Graph.DevicePreparationTemplateId) { $drift += "Template is [$templateId]" }
        if ((Get-ObjectPropertyValue -InputObject $policy -Name 'platforms') -ne 'windows10') { $drift += 'Platform is not windows10' }
        if ((ConvertTo-NormalizedText (Get-ObjectPropertyValue -InputObject $policy -Name 'description')) -ne (ConvertTo-NormalizedText $script:Configuration.Policy.Description)) { $drift += 'Description differs' }
        $tags = @(Get-ObjectPropertyValue -InputObject $policy -Name 'roleScopeTagIds')
        if ((@($tags | Sort-Object) -join ',') -ne (@($script:Configuration.Policy.RoleScopeTagIds | Sort-Object) -join ',')) { $drift += "Scope tags are [$($tags -join ',')]" }

        $actualSettings = @(Get-GraphCollection -Uri "$(Get-PolicyUri -PolicyId $policy.id)/settings" |
            ForEach-Object { Get-ObjectPropertyValue -InputObject $_ -Name 'settingInstance' })
        $actual = ConvertTo-SettingMap -Instances $actualSettings
        $expected = ConvertTo-SettingMap -Instances @(Get-ExpectedSetting)
        # An empty app list is written as an absent setting, which reads back the same way.
        if (-not $expected.ContainsKey("$($script:SettingPrefix)allowedappids")) { $expected["$($script:SettingPrefix)allowedappids"] = '' }
        if (-not $actual.ContainsKey("$($script:SettingPrefix)allowedappids")) { $actual["$($script:SettingPrefix)allowedappids"] = '' }
        foreach ($key in ($expected.Keys | Sort-Object)) {
            $actualValue = if ($actual.ContainsKey($key)) { $actual[$key] } else { '<absent>' }
            if ($actualValue -ne $expected[$key]) {
                $drift += "$($key.Replace($script:SettingPrefix, '')) is [$actualValue], expected [$($expected[$key])]"
            }
        }
        foreach ($key in ($actual.Keys | Where-Object { -not $expected.ContainsKey($_) } | Sort-Object)) {
            $drift += "Unexpected setting $($key.Replace($script:SettingPrefix, '')) is [$($actual[$key])]"
        }

        $status = if ($drift.Count) { 'Drift' } else { 'Exists' }
        if ($drift.Count) { Write-WarnMessage "$name drift: $($drift -join '; ')" } else { Write-OkMessage "$name exists." }
        Add-Summary -Type 'DevicePreparationPolicy' -Name $name -Action 'Check' -Status $status -Notes ($drift -join '; ')

        # Graph documents retrieveEnrollmentTimeDeviceMembershipTarget but did
        # not route it when this package was built, so the link from an existing
        # policy to its device group cannot be read back. Say so; never assume.
        Add-Summary -Type 'DeviceGroupLink' -Name $linkLabel -Action 'Check' -Status 'Unverified' `
            -Notes 'Graph does not return this link. Open the policy in the Intune admin center and confirm its Device group.'
        Write-WarnMessage 'The device group link on an existing policy cannot be read through Graph. Confirm it in the admin center.'
        return [pscustomobject]@{ Policy = $policy; LinkedThisRun = $false }
    }

    if (-not $script:WriteMode) {
        Write-WarnMessage "$name is missing."
        Add-Summary -Type 'DevicePreparationPolicy' -Name $name -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
        Add-Summary -Type 'DeviceGroupLink' -Name $linkLabel -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
        return $null
    }

    # Intune refuses to link a device group it cannot use, and a policy left
    # without one never starts device preparation for its users. Check the
    # group before creating anything.
    if (-not $DeviceGroup -or -not $DeviceGroup.Usable) {
        throw "Device group [$($script:Configuration.Naming.DeviceGroup)] is missing or has drift. Fix it before the policy is created."
    }

    $created = Invoke-GraphRequestWithRetry -Method POST -Uri "$script:GraphBeta/deviceManagement/configurationPolicies" -Body (Get-PolicyBody)
    $policyId = Get-ObjectPropertyValue -InputObject $created -Name 'id'
    if ([string]::IsNullOrWhiteSpace($policyId)) { throw "Graph did not return an ID for the new policy [$name]." }
    # Record the creation before anything else can fail, so the summary always
    # names a policy that exists.
    Write-OkMessage "$name created."
    Add-Summary -Type 'DevicePreparationPolicy' -Name $name -Action 'Create' -Status 'Created' -Notes "Id: $policyId"

    $linkBody = @{
        enrollmentTimeDeviceMembershipTargets = @(
            @{ targetType = 'staticSecurityGroup'; targetId = $DeviceGroup.Group.id }
        )
    }
    try {
        $response = Invoke-GraphRequestWithRetry -Method POST -Uri "$(Get-PolicyUri -PolicyId $policyId)/setEnrollmentTimeDeviceMembershipTarget" -Body $linkBody -AlsoRetryOn @(404)
    }
    catch {
        Add-Summary -Type 'DeviceGroupLink' -Name $linkLabel -Action 'Create' -Status 'Failed' -Notes $_.Exception.Message
        throw "Linking the device group to [$name] failed: $($_.Exception.Message) The policy exists without a device group; see the runbook's recovery section."
    }
    $result = Get-LinkResult -Response $response
    if ((Get-ObjectPropertyValue -InputObject $result -Name 'validationSucceeded') -ne $true) {
        $codes = @(Get-ObjectPropertyValue -InputObject $result -Name 'enrollmentTimeDeviceMembershipTargetValidationStatuses') |
            ForEach-Object { "$(Get-ObjectPropertyValue -InputObject $_ -Name 'targetId'): $(Get-ObjectPropertyValue -InputObject $_ -Name 'targetValidationErrorCode')" }
        Add-Summary -Type 'DeviceGroupLink' -Name $linkLabel -Action 'Create' -Status 'Failed' -Notes ($codes -join '; ')
        throw "Intune rejected the device group for [$name]: $($codes -join '; '). The policy exists without a device group; see the runbook's recovery section."
    }
    Write-OkMessage "$linkLabel linked and validated by Intune."
    Add-Summary -Type 'DeviceGroupLink' -Name $linkLabel -Action 'Create' -Status 'Created' -Notes 'Validated by Intune'
    return [pscustomobject]@{ Policy = [pscustomobject]@{ id = $policyId; name = $name }; LinkedThisRun = $true }
}

function Initialize-PolicyAssignment {
    param([Parameter(Mandatory)][object]$PolicyState, [AllowNull()][object]$UserGroup)
    $label = "$($script:Configuration.Naming.Policy) -> $($script:Configuration.Naming.UserGroup)"
    if (-not $UserGroup) {
        Add-Summary -Type 'PolicyAssignment' -Name $label -Action 'Check' -Status 'Missing' -Notes 'User group does not exist'
        if ($script:WriteMode) { throw "User group [$($script:Configuration.Naming.UserGroup)] does not exist." }
        return
    }

    $policyId = $PolicyState.Policy.id
    $uri = "$(Get-PolicyUri -PolicyId $policyId)/assignments"
    $targets = @(Get-GraphCollection -Uri $uri | ForEach-Object { Get-ObjectPropertyValue -InputObject $_ -Name 'target' })
    $forGroup = @($targets | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name 'groupId') -eq $UserGroup.id })
    $included = @($forGroup | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name '@odata.type') -eq '#microsoft.graph.groupAssignmentTarget' })
    $excluded = @($forGroup | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name '@odata.type') -eq '#microsoft.graph.exclusionGroupAssignmentTarget' })

    if ($included.Count -ge 1 -or $excluded.Count -ge 1) {
        $notes = @()
        if ($excluded.Count) { $notes += 'The user group is excluded, not included' }
        $extra = @($targets | Where-Object { (Get-ObjectPropertyValue -InputObject $_ -Name 'groupId') -ne $UserGroup.id })
        if ($extra.Count) { $notes += "Other assignments present: $($extra.Count)" }
        $status = if ($notes.Count -or $included.Count -eq 0) { 'Drift' } else { 'Exists' }
        Add-Summary -Type 'PolicyAssignment' -Name $label -Action 'Check' -Status $status -Notes ($notes -join '; ')
        return
    }

    # Assign only a policy this run created and linked. A pre-existing policy
    # may have no device group (its link cannot be read), and assigning it
    # would start deployments that never reach their apps. The assign action
    # also replaces the whole assignment list, which would be an update to an
    # object this package did not create.
    if (-not $PolicyState.LinkedThisRun) {
        $note = if ($script:WriteMode) { 'Not assigned by this package: the policy existed before this run. Confirm its Device group in the admin center, then assign it by hand.' } else { 'Report-only mode' }
        Add-Summary -Type 'PolicyAssignment' -Name $label -Action 'Create' -Status 'Missing' -Notes $note
        if ($script:WriteMode) { Write-WarnMessage $note }
        return
    }

    $body = @{ assignments = @(@{ target = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $UserGroup.id } }) }
    $null = Invoke-GraphRequestWithRetry -Method POST -Uri "$(Get-PolicyUri -PolicyId $policyId)/assign" -Body $body -AlsoRetryOn @(404)
    $null = Wait-ForGraphObject -Description $label -Lookup {
        @(Get-GraphCollection -Uri $uri) | Where-Object { (Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $_ -Name 'target') -Name 'groupId') -eq $UserGroup.id } | Select-Object -First 1
    }
    Add-Summary -Type 'PolicyAssignment' -Name $label -Action 'Create' -Status 'Created'
}

# --- Assignment filter ---------------------------------------------------------

function Get-UniqueAssignmentFilterByName {
    param([Parameter(Mandatory)][string]$DisplayName)
    $filters = @(Get-GraphCollection -Uri "$script:GraphBeta/deviceManagement/assignmentFilters")
    return Select-UniqueByProperty -Items $filters -Property 'displayName' -Value $DisplayName -ObjectType 'assignment filter'
}

function Initialize-DeviceFilter {
    $definition = $script:FilterDefinition
    $name = $definition.DisplayName
    Write-InfoMessage "Checking assignment filter: $name"
    $filter = Get-UniqueAssignmentFilterByName -DisplayName $name
    if ($filter) {
        $drift = @()
        if ((ConvertTo-NormalizedText (Get-ObjectPropertyValue -InputObject $filter -Name 'description')) -ne (ConvertTo-NormalizedText $definition.Description)) { $drift += 'Description differs' }
        if ((Get-ObjectPropertyValue -InputObject $filter -Name 'platform') -ne $definition.Platform) { $drift += 'Platform differs' }
        if ((Get-ObjectPropertyValue -InputObject $filter -Name 'rule') -ne $definition.Rule) { $drift += 'Rule differs' }
        if ((Get-ObjectPropertyValue -InputObject $filter -Name 'assignmentFilterManagementType') -ne 'devices') { $drift += 'Management type differs' }
        $filterTags = @(Get-ObjectPropertyValue -InputObject $filter -Name 'roleScopeTags')
        if ((@($filterTags | Sort-Object) -join ',') -ne (@($script:Configuration.Policy.RoleScopeTagIds | Sort-Object) -join ',')) { $drift += "Scope tags are [$($filterTags -join ',')]" }
        $status = if ($drift.Count) { 'Drift' } else { 'Exists' }
        if ($drift.Count) { Write-WarnMessage "$name drift: $($drift -join '; ')" } else { Write-OkMessage "$name exists." }
        Add-Summary -Type 'DeviceFilter' -Name $name -Action 'Check' -Status $status -Notes ($drift -join '; ')
        return
    }

    if (-not $script:WriteMode) {
        Write-WarnMessage "$name is missing."
        Add-Summary -Type 'DeviceFilter' -Name $name -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
        return
    }
    $body = @{
        '@odata.type' = '#microsoft.graph.deviceAndAppManagementAssignmentFilter'
        displayName = $name
        description = $definition.Description
        platform = $definition.Platform
        rule = $definition.Rule
        assignmentFilterManagementType = 'devices'
        roleScopeTags = @($script:Configuration.Policy.RoleScopeTagIds)
    }
    $created = Invoke-GraphRequestWithRetry -Method POST -Uri "$script:GraphBeta/deviceManagement/assignmentFilters" -Body $body
    $null = Wait-ForGraphObject -Description $name -Lookup { Get-UniqueAssignmentFilterByName -DisplayName $name }
    Add-Summary -Type 'DeviceFilter' -Name $name -Action 'Create' -Status 'Created' -Notes "Id: $($created.id)"
}

# --- Run -----------------------------------------------------------------------

function Invoke-DevPrepBootstrap {
    param([Parameter(Mandatory)][scriptblock]$ConfirmApply)

    Test-PowerShellVersion
    Import-AndValidateConfiguration
    Initialize-GraphAuthenticationModule
    Start-PackageLogging

    $null = Connect-ValidatedGraph
    Import-PolicyTemplate
    Resolve-AllowedApplication
    Assert-PolicyValue

    if ($script:WriteMode) {
        $script:WriteMode = [bool](& $ConfirmApply)
        if (-not $script:WriteMode) {
            Write-WarnMessage 'Apply was not confirmed. Continuing as report-only.'
        }
    }

    Write-Host ''
    Write-Host '=== 1. Intune Provisioning Client service principal ===' -ForegroundColor Magenta
    Initialize-ProvisioningClient

    Write-Host ''
    Write-Host '=== 2. Device group (enrollment time grouping) ===' -ForegroundColor Magenta
    $deviceGroup = Initialize-DeviceGroup

    Write-Host ''
    Write-Host '=== 3. User group ===' -ForegroundColor Magenta
    $userGroup = Initialize-UserGroup

    Write-Host ''
    Write-Host '=== 4. Device preparation policy and device group link ===' -ForegroundColor Magenta
    $policyState = Initialize-Policy -DeviceGroup $deviceGroup

    Write-Host ''
    Write-Host '=== 5. Policy assignment ===' -ForegroundColor Magenta
    if ($policyState) { Initialize-PolicyAssignment -PolicyState $policyState -UserGroup $userGroup }
    else {
        Add-Summary -Type 'PolicyAssignment' -Name "$($script:Configuration.Naming.Policy) -> $($script:Configuration.Naming.UserGroup)" -Action 'Create' -Status 'Missing' -Notes 'Report-only mode'
    }

    Write-Host ''
    Write-Host '=== 6. Assignment filter ===' -ForegroundColor Magenta
    Initialize-DeviceFilter

    Write-Host ''
    Write-Host '=== Summary ===' -ForegroundColor Magenta
    $script:Summary | Format-Table -AutoSize -Wrap Type, Name, Status, Notes
    if ($script:WriteMode) { Write-OkMessage 'Apply run completed.' }
    else { Write-OkMessage 'Report-only run completed.' }
}

try {
    Invoke-DevPrepBootstrap -ConfirmApply {
        $PSCmdlet.ShouldProcess(
            "Microsoft tenant $TenantId",
            'Create missing device preparation service principal, groups, policy, link, assignment and filter'
        )
    }
}
catch {
    Write-FailMessage $_.Exception.Message
    throw
}
finally {
    try { Export-PackageSummary } catch { Write-WarnMessage "Summary export failed: $($_.Exception.Message)" }
    if (Get-Command Disconnect-MgGraph -ErrorAction SilentlyContinue) {
        Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
    }
    if ($script:TranscriptStarted) { Stop-Transcript | Out-Null }
}
