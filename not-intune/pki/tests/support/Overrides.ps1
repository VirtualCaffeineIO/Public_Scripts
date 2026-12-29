
# Appended to a temporary copy of PkiCommon.ps1 by Test-OfflineRun.ps1. These are the few
# functions that reach the registry, a network share or the .NET directory classes directly.

$script:LabImportEstate = ${function:Import-PkiEstate}
function Import-PkiEstate {
    param([string]$Path)
    $estate = & $script:LabImportEstate -Path $Path
    $estate.Backup.Share = 'B:\pki$'
    $estate
}
function Get-PkiSharePath { param([hashtable]$Estate, [string]$Server) "S:\$Server\P\$($Estate.Web.Folder.Substring(3))" }
function Get-PkiRegistryValue {
    param([string]$Path, [string]$Name)
    if ($Name -eq 'Blob') { return [byte[]](1, 2, 3) }
    $global:Lab.Reg[$env:COMPUTERNAME][$Name]
}
function Get-PkiCaCertificate { param([string]$CommonName) $global:Lab.Ca[$env:COMPUTERNAME].Certificate }
function Get-PkiTokenGroupSid { if ($global:Lab.NotEnterpriseAdmin) { 'S-1-5-21-1-2-3-513' } else { 'S-1-5-21-1-2-3-519' } }
function Resolve-PkiAccount { param([hashtable]$Estate, [string]$Account) [pscustomobject]@{ Value = "SID($Account)" } }
function Add-PkiTemplateRight {
    param([hashtable]$Estate, [string]$DistinguishedName, [string]$Account, [string[]]$Right)
    Add-LabLog "Grant $(($DistinguishedName -split ',')[0]) $Account $($Right -join '+')"
    $object = $global:Lab.Ad | Where-Object { $DistinguishedName -like "CN=$($_.Name),*" }
    foreach ($item in $Right | Where-Object { $_ -ne 'Read' }) {
        $object.Rules.Add([pscustomobject]@{ AccessControlType = 'Allow'; ActiveDirectoryRights = 0x100; ObjectType = $script:PkiExtendedRight[$item]
                IdentityReference = [pscustomobject]@{ Value = "SID($Account)" } })
    }
}
function Out-Host { }
