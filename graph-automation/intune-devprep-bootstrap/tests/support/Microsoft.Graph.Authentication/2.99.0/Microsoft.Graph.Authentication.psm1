# Offline stand-in for Microsoft.Graph.Authentication.
#
# The real module is never installed by the offline tests and no network call is
# made. The double keeps a small in-memory tenant so an apply run can be
# exercised end to end: a POST to a collection adds an object to that
# collection, and a later GET returns it, which is what the package's
# consistency polling waits for.
#
# Beyond plain collections it models the four device preparation calls that are
# not ordinary creates: adding a group owner by reference, a configuration
# policy's settings, the assign action, and setEnrollmentTimeDeviceMembershipTarget.
#
# $global:OfflineGraphSeed        pre-existing tenant state, as @{ Path = '...'; Value = @(...) }
# $global:OfflineGraphLog         every request, so a test can assert endpoints and bodies
# $global:OfflineGraphStore       the live collection store
# $global:OfflineGraphLinkFails   when set, the device group link reports validation failure
# $global:OfflineGraphLinkThrows  when set, the device group link call fails with an error
# $global:OfflineGraphLinkWrapped when set, the link result is wrapped in value, as in Learn's example
# $global:OfflineGraphPageSize    when set, collections are paged with @odata.nextLink

function Connect-MgGraph {
    [CmdletBinding()]
    param(
        [string]$TenantId,
        [string[]]$Scopes,
        [string]$ContextScope,
        [switch]$NoWelcome,
        [switch]$UseDeviceAuthentication
    )
    $global:OfflineGraphTenantId = $TenantId
    $global:OfflineGraphScopes = @($Scopes)
}

function Disconnect-MgGraph { [CmdletBinding()] param() }

function Get-MgContext {
    [CmdletBinding()] param()
    return [pscustomobject]@{
        TenantId = $global:OfflineGraphTenantId
        Account  = 'offline.operator@example.invalid'
        Scopes   = @($global:OfflineGraphScopes)
    }
}

function Get-OfflineCollectionKey {
    param([string]$Uri)
    $path = ($Uri -split '\?')[0]
    # Collapse the API version so a v1.0 and a beta call to the same collection
    # share state. A test that cares about the version reads the request log.
    $path = $path -replace 'https://graph\.microsoft\.com/(v1\.0|beta)/', ''
    # configurationPolicies('id') and configurationPolicies/id address the same
    # object; store both under the slash form.
    return ($path -replace "\('([^']+)'\)", '/$1')
}

function Get-OfflineCollection {
    param([string]$Key)
    if (-not $global:OfflineGraphStore.ContainsKey($Key)) { $global:OfflineGraphStore[$Key] = @() }
    return @($global:OfflineGraphStore[$Key])
}

function Invoke-MgGraphRequest {
    [CmdletBinding()]
    param(
        [string]$Method,
        [string]$Uri,
        [object]$Body,
        [string]$ContentType,
        [string]$OutputType
    )

    if (-not $global:OfflineGraphLog) { $global:OfflineGraphLog = [System.Collections.Generic.List[object]]::new() }
    $global:OfflineGraphLog.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body }) | Out-Null

    $key = Get-OfflineCollectionKey -Uri $Uri
    $payload = if ($Body -is [string]) { $Body | ConvertFrom-Json } else { $Body }

    if ($Method -eq 'POST') {
        if ($key -match '^groups/([^/]+)/owners/\$ref$') {
            $groupId = $Matches[1]
            $ownerId = ($payload.'@odata.id' -split '/')[-1]
            $owner = @(Get-OfflineCollection -Key 'servicePrincipals') | Where-Object id -eq $ownerId | Select-Object -First 1
            if (-not $owner) { $owner = [pscustomobject]@{ id = $ownerId } }
            # Modelled on a live tenant: a service principal owner is visible
            # only through the servicePrincipal cast, not the plain owners list.
            $ownerKey = if ($owner.PSObject.Properties['appId']) { "groups/$groupId/owners/microsoft.graph.servicePrincipal" } else { "groups/$groupId/owners" }
            $global:OfflineGraphStore[$ownerKey] = @(Get-OfflineCollection -Key $ownerKey) + $owner
            return $null
        }
        if ($key -match '^(deviceManagement/configurationPolicies/[^/]+)/assign$') {
            $base = $Matches[1]
            $global:OfflineGraphStore["$base/assignments"] = @($payload.assignments | ForEach-Object {
                [pscustomobject]@{ id = 'offline-assignment'; target = $_.target }
            })
            return [pscustomobject]@{ value = @($global:OfflineGraphStore["$base/assignments"]) }
        }
        if ($key -match '/setEnrollmentTimeDeviceMembershipTarget$') {
            if ($global:OfflineGraphLinkThrows) { throw 'Offline double: the link request failed.' }
            $targetId = @($payload.enrollmentTimeDeviceMembershipTargets)[0].targetId
            $ok = -not $global:OfflineGraphLinkFails
            $result = [pscustomobject]@{
                validationSucceeded = $ok
                enrollmentTimeDeviceMembershipTargetValidationStatuses = @(
                    [pscustomobject]@{ targetId = $targetId; validationSucceeded = $ok; targetValidationErrorCode = $(if ($ok) { 'unknown' } else { 'securityGroupNotFound' }) }
                )
            }
            if ($global:OfflineGraphLinkWrapped) { return [pscustomobject]@{ value = $result } }
            return $result
        }

        $object = [ordered]@{ id = 'offline-' + ([string]($global:OfflineGraphLog.Count)) }
        foreach ($property in @($payload.PSObject.Properties)) { $object[$property.Name] = $property.Value }
        $created = [pscustomobject]$object
        $global:OfflineGraphStore[$key] = @(Get-OfflineCollection -Key $key) + $created

        # A configuration policy's settings are readable as their own collection.
        if ($key -eq 'deviceManagement/configurationPolicies') {
            $global:OfflineGraphStore["$key/$($created.id)/settings"] = @($payload.settings | ForEach-Object {
                [pscustomobject]@{ id = 'offline-setting'; settingInstance = $_.settingInstance }
            })
        }
        return $created
    }

    if ($Method -ne 'GET') { return [pscustomobject]@{ id = 'offline-noop' } }

    $items = @(Get-OfflineCollection -Key $key)

    # Honour only the filter shapes the package actually sends.
    if ($Uri -match "displayName\+?eq\+?'([^']*)'" -or $Uri -match "displayName%20eq%20'([^']*)'") {
        $wanted = [uri]::UnescapeDataString($Matches[1])
        $items = @($items | Where-Object { $_.displayName -eq $wanted })
    }
    elseif ($Uri -match "appId\+?eq\+?'([^']*)'" -or $Uri -match "appId%20eq%20'([^']*)'") {
        $wanted = [uri]::UnescapeDataString($Matches[1])
        $items = @($items | Where-Object { $_.appId -eq $wanted })
    }

    $size = [int]$global:OfflineGraphPageSize
    if ($size -gt 0) {
        $skip = 0
        if ($Uri -match 'offlineskip=(\d+)') { $skip = [int]$Matches[1] }
        $page = @($items | Select-Object -Skip $skip -First $size)
        $response = [ordered]@{ value = $page }
        if ($skip + $size -lt $items.Count) {
            $base = $Uri -replace '[?&]offlineskip=\d+', ''
            $joiner = if ($base.Contains('?')) { '&' } else { '?' }
            $response['@odata.nextLink'] = "$base$($joiner)offlineskip=$($skip + $size)"
        }
        return [pscustomobject]$response
    }
    return [pscustomobject]@{ value = $items }
}

Export-ModuleMember -Function Connect-MgGraph, Disconnect-MgGraph, Get-MgContext, Invoke-MgGraphRequest
