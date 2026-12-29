<#
.SYNOPSIS
    Phase 4. Certificate templates, enrolment groups and automatic enrolment.

.DESCRIPTION
    Follows [P 5.1] Build Sheet: The Template Set, Autoenrollment, and Manual Enrollment on
    virtualcaffeine.io. Values come from PkiEstate.psd1.

      -Step Groups      Creates the web server enrolment groups. Sheet step 1.
      -Step Export      Reads finished templates from the directory and writes one JSON file
                        each. Run it once, in the forest where they were built in the
                        Certificate Templates console from sheet steps 2 to 5.
      -Step Import      Creates the templates from those files in another forest, and grants
                        the rights listed in the estate file.
      -Step Publish     On the issuing CA. Makes the templates available. Sheet step 6.
      -Step AutoEnroll  Creates and links the automatic enrolment policy. Sheet step 7.

    No template settings are written in this code, and no JSON ships with it. The first set
    is built by hand in the console from the build sheet, then exported.

    Import refuses a file that disagrees with the estate file on who names the subject,
    whether the key can be exported, or whether a manager approves. It also refuses any
    template where the requester names the subject and the purpose is more than server
    authentication.

    Groups, Export and Import need the ActiveDirectory module. AutoEnroll needs GroupPolicy.
    Import needs Enterprise Admins or a delegation on the Public Key Services container.

    Not run on Windows. Run it in a lab first.

.PARAMETER Step
    Groups, Export, Import, Publish or AutoEnroll.

.PARAMETER TemplatePath
    Folder that holds the JSON files. Default is the templates folder beside this script.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 beside this script.

.PARAMETER Force
    Answers YES to every question. For a lab, or when a script has already asked.

.EXAMPLE
    .\Invoke-PkiTemplates.ps1 -Step Export

.EXAMPLE
    .\Invoke-PkiTemplates.ps1 -Step Import -WhatIf
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Groups', 'Export', 'Import', 'Publish', 'AutoEnroll')]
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
            if (-not $found) { throw "$($template.Name) is not in this forest. Build it in the Certificate Templates console first: [P 5.1] steps 2 to 5." }
            $definition = ConvertTo-PkiTemplateDefinition -TemplateObject $found
            $problems   = @(Get-PkiTemplateProblem -Expected $template -Definition $definition -MaxYears $estate.IssuingCA.MaxIssuedYears)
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

function Import-PkiTemplate {
    # Every file is read and checked before the first template is created, so a bad one does
    # not leave the forest with half a set.
    $definitions = @{}
    $problems    = @(foreach ($template in $estate.Templates) {
            $file = Join-Path $TemplatePath "$($template.Name).json"
            if (-not (Test-Path -LiteralPath $file)) { "$($template.Name): $file is not there. Run -Step Export where the templates were built."; continue }
            $definition = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
            foreach ($problem in Get-PkiTemplateProblem -Expected $template -Definition $definition -MaxYears $estate.IssuingCA.MaxIssuedYears) { "$($template.Name): $problem" }
            $definitions[$template.Name] = $definition
        })
    if ($problems) { throw "Nothing was imported.`n  $($problems -join "`n  ")" }

    if (-not $WhatIfPreference) {
        Import-Module ActiveDirectory
        Confirm-PkiDirectoryRight
        # Resolved now, so a group that does not exist stops this before any template is made.
        foreach ($grant in $estate.Templates | ForEach-Object { $_.Rights }) { Resolve-PkiAccount -Estate $estate -Account $grant.Account | Out-Null }
    }

    foreach ($template in $estate.Templates) {
        Invoke-PkiStep "[P 5.1] Steps 2 to 5. Import $($template.Name)" {
            if (Get-PkiDirectoryTemplate -Estate $estate -TemplateName $template.Name) {
                Write-Host 'Already in this forest. Left as it is, permissions included.'
                return
            }
            $definition = $definitions[$template.Name]
            $attributes = ConvertFrom-PkiTemplateDefinition -Definition $definition
            $attributes['msPKI-Cert-Template-OID'] = New-PkiTemplateOid -DisplayName $definition.DisplayName
            New-ADObject -Name $template.Name -DisplayName $definition.DisplayName -Type 'pKICertificateTemplate' `
                -Path $templateRoot -OtherAttributes $attributes
            Write-Host "Created with identifier $($attributes['msPKI-Cert-Template-OID'])"

            $dn = "CN=$($template.Name),$templateRoot"
            foreach ($grant in $template.Rights) { Add-PkiTemplateRight -Estate $estate -DistinguishedName $dn -Account $grant.Account -Right $grant.Rights }
            # The CA reads templates as itself.
            Add-PkiTemplateRight -Estate $estate -DistinguishedName $dn -Account "$($estate.IssuingCA.ComputerName)`$" -Right 'Read'
        }
    }
}

function Publish-PkiTemplate {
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
        'Export' { Export-PkiTemplate }
        'Import' { Import-PkiTemplate }
        'Publish' { Publish-PkiTemplate }
        'AutoEnroll' { New-PkiAutoEnrollPolicy }
    }
} finally { Stop-PkiLog }

Write-Host ''
switch ($Step) {
    'Groups' { Write-Host 'Next: -Step Import, or build the templates in the console if there is no export yet.' -ForegroundColor Green }
    'Export' { Write-Host 'Next: review the JSON files before they are used anywhere else.' -ForegroundColor Green }
    'Import' { Write-Host 'Next: open each template in the console and compare it with [P 5.1]. Then -Step Publish on the issuing CA, once the directory has replicated.' -ForegroundColor Green }
    'Publish' { Write-Host 'Next: -Step AutoEnroll.' -ForegroundColor Green }
    'AutoEnroll' { Write-Host 'Next, on a test client: gpupdate /force, certutil -pulse, then .\Test-PkiEstate.ps1 -Phase Client' -ForegroundColor Green }
}
