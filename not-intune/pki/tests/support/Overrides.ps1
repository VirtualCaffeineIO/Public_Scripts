
# Appended to a temporary copy of PkiCommon.ps1 by the offline tests. These are the few
# functions that reach the registry, a network share or the .NET directory classes directly.

$script:LabImportEstate = ${function:Import-PkiEstate}
function Import-PkiEstate {
    param([string]$Path)
    $estate = & $script:LabImportEstate -Path $Path
    $estate.Backup.Share = 'B:\pki$'
    if ($global:Lab.NoBackupShare) { $estate.Backup.Share = 'B:\missing' }
    $estate
}
# The certificates in the lab are RSA whatever was asked for, because not every .NET here can
# make ML-DSA ones. The machine test on Windows Server 2025 makes them for real.
$script:LabKeySetting = ${function:Get-PkiKeySetting}
function Get-PkiKeySetting {
    param([hashtable]$Estate, [string]$Authority)
    $key = & $script:LabKeySetting -Estate $Estate -Authority $Authority
    if ($Estate.Crypto.KeyType -eq 'ML-DSA') { $key.KeyLength = 4096; $key.KeyOid = '1.2.840.113549.1.1.1'; $key.SignatureOid = '1.2.840.113549.1.1.11' }
    $key
}
function Confirm-PkiKeySupport { param([hashtable]$Estate) if ($global:Lab.OldWindows) { throw 'Lab: no ML-DSA here (KB5087539).' } }
function Get-PkiSharePath { param([hashtable]$Estate, [string]$Server) "S:\$Server\P\$($Estate.Web.Folder.Substring(3))" }
function Get-PkiRegistryValue {
    param([string]$Path, [string]$Name)
    if ($Name -eq 'Blob') { return [byte[]](1, 2, 3) }
    if ($Name -eq 'AEPolicy') { if ($global:Lab.Gpo.ContainsKey('PKI - Certificate Autoenrollment')) { return 7 }; return }
    $global:Lab.Reg[$env:COMPUTERNAME][$Name]
}
function Get-PkiCaCertificate { param([string]$CommonName) $global:Lab.Ca[$env:COMPUTERNAME].Certificate }
function Get-PkiTokenGroupSid { if ($global:Lab.NotEnterpriseAdmin) { 'S-1-5-21-1-2-3-513' } else { 'S-1-5-21-1-2-3-512', 'S-1-5-21-1-2-3-519' } }
function Resolve-PkiAccount { param([hashtable]$Estate, [string]$Account) [pscustomobject]@{ Value = "SID($Account)" } }
function Add-PkiTemplateRight {
    param([hashtable]$Estate, [string]$DistinguishedName, [object[]]$Grants)
    if ($global:Lab.RightsFail) { throw 'the permissions were refused' }
    $object = $global:Lab.Ad | Where-Object { $DistinguishedName -like "CN=$($_.Name),*" }
    foreach ($rule in @($object.Rules | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-18' })) { [void]$object.Rules.Remove($rule) }
    foreach ($grant in $Grants) {
        Add-LabLog "Grant $(($DistinguishedName -split ',')[0]) $($grant.Account) $($grant.Rights -join '+')"
        foreach ($item in $grant.Rights | Where-Object { $_ -ne 'Read' }) {
            $object.Rules.Add([pscustomobject]@{ AccessControlType = 'Allow'; ActiveDirectoryRights = 0x100; ObjectType = $script:PkiExtendedRight[$item]
                    IdentityReference = [pscustomobject]@{ Value = "SID($($grant.Account))" } })
        }
    }
}
function Get-PkiDomainController { param([string]$Which) [pscustomobject]@{ Name = "$Which-DC"; Site = 'Azure'; OwnSite = $global:Lab.OwnSite } }
function Get-PkiChainProblem { param([hashtable]$Estate, $Certificate) }
function Get-PkiStoreCertificate {
    param([string]$Store)
    if ($Store -ne 'My') { return $global:Lab.Ca.Values | ForEach-Object { $_.Certificate } }
    # A machine has its own certificate once the templates are published.
    if (-not $global:Lab.Published) { return }
    $leaf = [pscustomobject]@{ NotAfter = (Get-Date).AddYears(1); Thumbprint = '0123456789ABCDEF' }
    $leaf | Add-Member -MemberType ScriptMethod -Name GetNameInfo -Value { 'CatSnackJack Issuing CA' } -PassThru
}
function Out-Host { }
