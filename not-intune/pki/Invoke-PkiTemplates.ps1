<#
.SYNOPSIS
    Phase 4. Certificate templates, enrolment groups and automatic enrolment.

.DESCRIPTION
    Follows [P 5.1] Build Sheet: The Template Set, Autoenrollment, and Manual Enrollment on
    virtualcaffeine.io. Values come from PkiEstate.psd1.

      -Step Groups      Creates the web server enrolment groups. Sheet step 1.
      -Step Create      Creates the five templates. Each is a copy of a built-in template with
                        the settings from the estate file, which are the ones in sheet steps
                        2 to 5. With ML-DSA their keys are ML-DSA:65, for signing only. This is what the console does when you duplicate one.
      -Step Publish     On the issuing CA. Makes the templates available. Sheet step 6.
      -Step AutoEnroll  Creates and links the automatic enrolment policy. Sheet step 7. Does
                        nothing with ML-DSA.

    Two more, for carrying templates you edited in one forest to another:

      -Step Export      Writes the templates in this forest to JSON, one file each.
      -Step Import      Creates them from those files, in place of -Step Create.

    Microsoft documents every setting used here but has no cmdlet that creates a template, so
    Create and Import write the objects to the directory themselves. Both check a template
    first. They refuse one that disagrees with the estate file on who names the subject, the
    purposes, whether the key can be exported or whether a manager approves, and any template
    where the requester names the subject and the purpose is more than server authentication.

    Groups, Create, Export and Import need the ActiveDirectory module. AutoEnroll needs GroupPolicy.
    Create and Import need Enterprise Admins or a delegation on the Public Key Services container.

    Export and Import have not run for real. The other steps have. Run it in a lab first.

.PARAMETER Step
    Groups, Create, Publish or AutoEnroll. Also Export and Import.

.PARAMETER TemplatePath
    Folder that holds the JSON files. Default is the templates folder beside this script.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER Force
    Answers YES to every question. For a lab, or when a script has already asked.

.EXAMPLE
    .\Invoke-PkiTemplates.ps1 -Step Create

.EXAMPLE
    .\Invoke-PkiTemplates.ps1 -Step Create -WhatIf
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Groups', 'Create', 'Export', 'Import', 'Publish', 'AutoEnroll')]
    [string]$Step,

    [string]$TemplatePath = (Join-Path $PSScriptRoot 'templates'),

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'PkiEstate.psd1'),

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')
$script:PkiForce = [bool]$Force

$estate       = Import-PkiEstate -Path $ConfigPath
$services     = Get-PkiServicesDN -Estate $estate
$templateRoot = "CN=Certificate Templates,$services"
$oidRoot      = "CN=OID,$services"
# Files from before there was a choice do not have it.
$keyType      = 'RSA'
if ($estate.Crypto.KeyType) { $keyType = $estate.Crypto.KeyType }

function New-PkiEnrollGroup {
    Import-Module ActiveDirectory
    foreach ($template in $estate.Templates | Where-Object { $_.EnrollGroup }) {
        Invoke-PkiStep "[P 5.1] Step 1. Create $($template.EnrollGroup)" {
            if (Get-ADGroup -Filter "Name -eq '$($template.EnrollGroup)'") {
                Write-Host 'Already exists. Left as it is.'
            } else {
                New-ADGroup -Name $template.EnrollGroup -GroupScope Global -GroupCategory Security `
                    -Path $estate.Directory.GroupPath -Description $template.GroupDescription
                Write-Host "Created in $($estate.Directory.GroupPath)."
            }
        }
    }
}

function Export-PkiTemplate {
    Import-Module ActiveDirectory
    foreach ($template in $estate.Templates) {
        Invoke-PkiStep "Export $($template.Name)" {
            $found = Get-PkiDirectoryTemplate -Estate $estate -TemplateName $template.Name
            if (-not $found) { throw "$($template.Name) is not in this forest. Create it first, with -Step Create or in the Certificate Templates console." }
            $definition = ConvertTo-PkiTemplateDefinition -TemplateObject $found
            $problems   = @(Get-PkiTemplateProblem -Expected $template -Definition $definition -MaxYears $estate.IssuingCA.MaxIssuedYears -KeyType $keyType)
            if ($problems) { throw "$($template.Name) does not match the estate file, so it was not exported.`n  $($problems -join "`n  ")" }
            New-Item -ItemType Directory -Path $TemplatePath -Force | Out-Null
            $file = Join-Path $TemplatePath "$($template.Name).json"
            $definition | ConvertTo-Json -Depth 5 | Out-File -FilePath $file -Encoding UTF8
            Write-Host "Wrote $file"
        }
    }
}

function New-PkiTemplateOid {
    # A template carries an object identifier under the forest's own arc, and the directory
    # holds a matching object that gives the identifier its display name.
    param([Parameter(Mandatory)][string]$DisplayName)
    $arc = (Get-ADObject -Identity $oidRoot -Properties 'msPKI-Cert-Template-OID').'msPKI-Cert-Template-OID'
    if (-not $arc) { throw 'This forest has no identifier arc for templates yet. Open the Certificate Templates console once as an Enterprise Admin, then run this step again.' }
    do {
        $last = Get-Random -Minimum 10000000 -Maximum 99999999
        $oid  = "$arc.$(Get-Random -Minimum 1000000 -Maximum 99999999).$last"
    } while (Get-ADObject -LDAPFilter "(msPKI-Cert-Template-OID=$oid)" -SearchBase $services)
    New-ADObject -Name "$last.$([guid]::NewGuid().ToString('N').ToUpperInvariant())" -Type 'msPKI-Enterprise-Oid' -Path $oidRoot `
        -OtherAttributes @{ 'msPKI-Cert-Template-OID' = $oid; displayName = $DisplayName; flags = 1 }
    $oid
}

function Add-PkiTemplate {
    # Creates a set of checked definitions. A template that is already there is left alone.
    param([Parameter(Mandatory)][hashtable]$Definitions, [Parameter(Mandatory)][string]$How)
    # Resolved now, so a group that does not exist stops this before any template is made.
    foreach ($grant in $estate.Templates | ForEach-Object { $_.Rights }) { Resolve-PkiAccount -Estate $estate -Account $grant.Account | Out-Null }

    foreach ($template in $estate.Templates) {
        Invoke-PkiStep "[P 5.1] Steps 2 to 5. $How $($template.Name)" {
            $dn     = "CN=$($template.Name),$templateRoot"
            # The CA reads templates as itself.
            $grants = @($template.Rights) + @(@{ Account = "$($estate.IssuingCA.ComputerName)`$"; Rights = @('Read') })
            $found  = Get-PkiDirectoryTemplate -Estate $estate -TemplateName $template.Name
            if ($found) {
                $wanted = @($template.Rights | ForEach-Object { (Resolve-PkiAccount -Estate $estate -Account $_.Account).Value })
                $able   = @(Get-PkiTemplateEnroller -TemplateObject $found)
                if (($able | Where-Object { $_ -in $wanted }) -and 'S-1-5-18' -in $able) {
                    Write-Host 'Already in this forest, and SYSTEM can use it, so every computer asks for a certificate by itself. Taking that away and leaving the rest as it is.'
                    Add-PkiTemplateRight -Estate $estate -DistinguishedName $dn -Grants @()
                } elseif ($able | Where-Object { $_ -in $wanted }) {
                    Write-Host 'Already in this forest. Left as it is, permissions included.'
                } else {
                    Write-Host 'Already in this forest, and none of the accounts it is for can use it. An earlier run stopped here. Setting the permissions.'
                    Add-PkiTemplateRight -Estate $estate -DistinguishedName $dn -Grants $grants
                }
                return
            }
            $definition = $Definitions[$template.Name]
            $attributes = ConvertFrom-PkiTemplateDefinition -Definition $definition
            $attributes['msPKI-Cert-Template-OID'] = New-PkiTemplateOid -DisplayName $definition.DisplayName
            New-ADObject -Name $template.Name -DisplayName $definition.DisplayName -Type 'pKICertificateTemplate' `
                -Path $templateRoot -OtherAttributes $attributes
            Write-Host "Created with identifier $($attributes['msPKI-Cert-Template-OID'])"
            Add-PkiTemplateRight -Estate $estate -DistinguishedName $dn -Grants $grants
        }
    }
}

function Copy-PkiTemplate {
    # Every definition is made and checked before the first template is created, so a bad one
    # does not leave the forest with half a set.
    if ($WhatIfPreference) {
        foreach ($template in $estate.Templates) { Invoke-PkiStep "[P 5.1] Steps 2 to 5. Create $($template.Name) from $($template.Base)" { } }
        return
    }
    Import-Module ActiveDirectory
    Confirm-PkiDirectoryRight
    $definitions = @{}
    $problems    = @(foreach ($template in $estate.Templates) {
            $found = Get-PkiDirectoryTemplate -Estate $estate -TemplateName $template.Base
            if (-not $found) { "$($template.Name): the built-in template $($template.Base) is not in this forest. Setup of the issuing CA adds it. Opening the Certificate Templates console once as an Enterprise Admin does too."; continue }
            $definition = New-PkiTemplateDefinition -Template $template -BaseObject $found -Years $estate.IssuingCA.MaxIssuedYears -KeyType $keyType
            foreach ($problem in Get-PkiTemplateProblem -Expected $template -Definition $definition -MaxYears $estate.IssuingCA.MaxIssuedYears -KeyType $keyType) { "$($template.Name): $problem" }
            $definitions[$template.Name] = $definition
        })
    if ($problems) { throw "Nothing was created.`n  $($problems -join "`n  ")" }
    Add-PkiTemplate -Definitions $definitions -How 'Create'
}

function Import-PkiTemplate {
    # Every file is read and checked before the first template is created.
    $definitions = @{}
    $problems    = @(foreach ($template in $estate.Templates) {
            $file = Join-Path $TemplatePath "$($template.Name).json"
            if (-not (Test-Path -LiteralPath $file)) { "$($template.Name): $file is not there. Use -Step Create, or -Step Export in the forest that has the template."; continue }
            $definition = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
            foreach ($problem in Get-PkiTemplateProblem -Expected $template -Definition $definition -MaxYears $estate.IssuingCA.MaxIssuedYears -KeyType $keyType) { "$($template.Name): $problem" }
            $definitions[$template.Name] = $definition
        })
    if ($problems) { throw "Nothing was imported.`n  $($problems -join "`n  ")" }
    if ($WhatIfPreference) {
        foreach ($template in $estate.Templates) { Invoke-PkiStep "[P 5.1] Steps 2 to 5. Import $($template.Name)" { } }
        return
    }
    Import-Module ActiveDirectory
    Confirm-PkiDirectoryRight
    Add-PkiTemplate -Definitions $definitions -How 'Import'
}

function Publish-PkiTemplate {
    if (-not $WhatIfPreference) { Wait-PkiAuthority }
    $wanted = @($estate.Templates | ForEach-Object { $_.Name })
    foreach ($item in $wanted) {
        Invoke-PkiStep "[P 5.1] Step 6. Publish $item" {
            if (@(Get-CATemplate | ForEach-Object { $_.Name }) -contains $item) {
                Write-Host 'Already published.'
            } else {
                Add-CATemplate -Name $item -Force
                Write-Host 'Published.'
            }
        }
    }
    if (-not $WhatIfPreference) {
        $extra = @(Get-CATemplate | ForEach-Object { $_.Name } | Where-Object { $_ -notin $wanted })
        if ($extra) { Write-Warning "Also published, and not in the estate file: $($extra -join ', '). Each one is a standing grant. Not removed." }
    }
}

function New-PkiAutoEnrollPolicy {
    if ($keyType -eq 'ML-DSA') { Write-Host 'Nothing enrols by itself from an ML-DSA authority, so there is no policy for it.'; return }
    $policy = $estate.GroupPolicy.AutoEnrollName
    if (-not $WhatIfPreference) { Import-Module GroupPolicy }
    # 7 is enabled, plus both options the sheet asks for: renew expired, update pending and
    # remove revoked certificates, and update certificates that use templates.
    Invoke-PkiStep "[P 5.1] Step 7. Create '$policy' for computers and users" {
        if (Get-GPO -Name $policy -ErrorAction SilentlyContinue) { Write-Host 'The policy object already exists. Its values are set again.' }
        else { New-GPO -Name $policy -Comment 'Automatic certificate enrolment and renewal.' | Out-Null }
        foreach ($hive in 'HKLM', 'HKCU') {
            Set-GPRegistryValue -Name $policy -Key "$hive\SOFTWARE\Policies\Microsoft\Cryptography\AutoEnrollment" `
                -ValueName AEPolicy -Type DWord -Value 7 | Out-Null
        }
    }
    $target = $estate.Directory.GpoLinkTarget
    Invoke-PkiStep "[P 5.1] Step 7. Link it at $target" {
        if ((Get-GPInheritance -Target $target).GpoLinks | Where-Object { $_.DisplayName -eq $policy }) { Write-Host 'Already linked.' }
        else { New-GPLink -Name $policy -Target $target | Out-Null }
    }
}

if ($Step -eq 'Publish') { Assert-PkiMachine -Estate $estate -ComputerName $estate.IssuingCA.ComputerName -Membership Domain }
else { Assert-PkiMachine -Estate $estate -Membership Domain }

Start-PkiLog -Name "Templates-$Step"
try {
    switch ($Step) {
        'Groups' { New-PkiEnrollGroup }
        'Create' { Copy-PkiTemplate }
        'Export' { Export-PkiTemplate }
        'Import' { Import-PkiTemplate }
        'Publish' { Publish-PkiTemplate }
        'AutoEnroll' { New-PkiAutoEnrollPolicy }
    }
} finally { Stop-PkiLog }

Write-Host ''
switch ($Step) {
    'Groups' { Write-Host 'Next: -Step Create.' -ForegroundColor Green }
    'Create' { Write-Host 'Next: open each template in the console and compare it with [P 5.1]. Then -Step Publish on the issuing CA, once the directory has replicated.' -ForegroundColor Green }
    'Export' { Write-Host 'Next: review the JSON files before they are used anywhere else.' -ForegroundColor Green }
    'Import' { Write-Host 'Next: open each template in the console and compare it with [P 5.1]. Then -Step Publish on the issuing CA, once the directory has replicated.' -ForegroundColor Green }
    'Publish' { Write-Host 'Next: -Step AutoEnroll.' -ForegroundColor Green }
    'AutoEnroll' { Write-Host 'Next, on a test client: gpupdate /force, certutil -pulse, then .\Test-PkiEstate.ps1 -Phase Client' -ForegroundColor Green }
}
