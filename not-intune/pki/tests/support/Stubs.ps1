# Stand-ins for the Windows commands the phase scripts call. They record what was asked for
# and produce real files (certificates signed with real keys, revocation lists with real
# dates), so the scripts' own checks have something to check. They prove the order and the
# wording of the commands. They do not prove what Windows does with them.
#
# Each machine gets its own folder tree. Drive letters are swapped so nothing here can touch
# a real one: P: stands for D:, Q: for the transfer drive E:, W: for C:.

$global:Lab = @{
    Root = $null; Machine = $null; Log = New-Object System.Collections.Generic.List[string]
    Reg = @{}; Ca = @{}; Requests = @{}; Shares = @{}; Dns = @(); VDirs = @{}
    Ad = New-Object System.Collections.Generic.List[object]; Groups = @(); Gpo = @{}; Links = @(); Published = @()
    Answers = New-Object System.Collections.Generic.List[string]; Domain = 'catsnackjack.com'; Service = @{}; Late = @{}
    SubmitExitCode = 0; IssueWrongUrl = $false; OwnTransfer = $false; OtherCa = @(); NoBackupShare = $false; OwnSite = 'Azure'
}

function global:Enter-LabMachine {
    param([string]$Name)
    $global:Lab.Machine = $Name
    $env:COMPUTERNAME   = $Name
    $letters = 'P', 'W'
    # With no shared transfer folder, a file only arrives if something carries it.
    if ($global:Lab.OwnTransfer) { $letters += 'Q' }
    foreach ($letter in $letters) {
        $folder = Join-Path (Join-Path $global:Lab.Root $Name) $letter
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        if (Get-PSDrive $letter -ErrorAction SilentlyContinue) { Remove-PSDrive $letter -Force -Scope Global }
        New-PSDrive -Name $letter -PSProvider FileSystem -Root $folder -Scope Global | Out-Null
    }
    New-Item -ItemType Directory -Path 'W:\Windows\System32\CertSrv\CertEnroll' -Force | Out-Null
    if (-not $global:Lab.Reg[$Name]) { $global:Lab.Reg[$Name] = @{} }
}

function global:Add-LabLog {
    param([string]$Line)
    # Back to the names the build sheets use.
    foreach ($machine in Get-ChildItem $global:Lab.Root -Directory) {
        $Line = $Line.Replace((Join-Path $machine.FullName 'P'), 'P:').Replace((Join-Path $machine.FullName 'W'), 'W:').Replace((Join-Path $machine.FullName 'Q'), 'Q:')
    }
    $Line = $Line.Replace((Join-Path $global:Lab.Root 'transfer'), 'Q:') -replace 'S:[\\/]([^\\/]+)[\\/]P[\\/]PKI', '\\$1\PKI'
    $Line = $Line -replace '\bP:', 'D:' -replace '\bQ:', 'E:' -replace '\bW:', 'C:'
    $global:Lab.Log.Add("$($global:Lab.Machine)> $Line")
}

#region DER, enough of it for a revocation list and a URL extension

function global:ConvertTo-Der {
    param([byte]$Tag, [byte[]]$Content)
    $length = $Content.Length
    if ($length -lt 128) { $head = @($length) }
    elseif ($length -lt 256) { $head = @(0x81, $length) }
    else { $head = @(0x82, [math]::Floor($length / 256), ($length % 256)) }
    [byte[]](@($Tag) + $head + $Content)
}

function global:New-LabCrlByte {
    param([datetime]$ThisUpdate, [datetime]$NextUpdate)
    $ascii = [Text.Encoding]::ASCII
    $algorithm = ConvertTo-Der 0x30 ([byte[]](0x06, 0x03, 0x2A, 0x03, 0x04))
    $issuer    = ConvertTo-Der 0x30 (ConvertTo-Der 0x31 (ConvertTo-Der 0x30 ([byte[]](0x06, 0x03, 0x55, 0x04, 0x03) + (ConvertTo-Der 0x0C $ascii.GetBytes('Lab')))))
    $time      = { param($d) ConvertTo-Der 0x17 $ascii.GetBytes($d.ToString('yyMMddHHmmss') + 'Z') }
    $body      = [byte[]]((ConvertTo-Der 0x02 ([byte[]](1))) + $algorithm + $issuer + (& $time $ThisUpdate) + (& $time $NextUpdate))
    ConvertTo-Der 0x30 ([byte[]]((ConvertTo-Der 0x30 $body) + $algorithm + (ConvertTo-Der 0x03 ([byte[]](0, 1, 2)))))
}

function global:New-LabUrlExtension {
    param([string]$Oid, [string]$Url)
    $name = ConvertTo-Der 0x86 ([Text.Encoding]::ASCII.GetBytes($Url))
    New-Object System.Security.Cryptography.X509Certificates.X509Extension $Oid, (ConvertTo-Der 0x30 $name), $false
}

#endregion

#region Certificate authority

function global:New-LabRequest {
    param([string]$CommonName, $Key)
    $request = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest "CN=$CommonName, DC=catsnackjack, DC=com", $Key,
        ([System.Security.Cryptography.HashAlgorithmName]::SHA256), ([System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $request.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension $true, $false, 0, $true))
    $request
}

function global:Save-LabCertificate { param($Certificate, [string]$Path) [IO.File]::WriteAllBytes((Join-Path (Convert-Path (Split-Path $Path)) (Split-Path $Path -Leaf)), $Certificate.RawData) }

function global:Install-AdcsCertificationAuthority {
    [CmdletBinding()]
    param($CAType, $CACommonName, $CryptoProviderName, $KeyLength, $HashAlgorithmName, $ValidityPeriod, $ValidityPeriodUnits, $DatabaseDirectory, $LogDirectory, $OutputCertRequestFile, [switch]$Force)
    $extra = "$ValidityPeriodUnits $ValidityPeriod$OutputCertRequestFile".Trim()
    Add-LabLog "Install-AdcsCertificationAuthority $CAType '$CACommonName' '$CryptoProviderName' $KeyLength $HashAlgorithmName $extra $DatabaseDirectory"
    if (-not (Test-Path 'W:\Windows\CAPolicy.inf')) { throw 'Lab: CAPolicy.inf must be written before the CA is configured.' }
    $key = [System.Security.Cryptography.RSA]::Create([int]$KeyLength)
    $ca  = @{ Name = $CACommonName; Key = $key; Renewals = 0; Type = $CAType; Certificate = $null }
    $global:Lab.Ca[$env:COMPUTERNAME] = $ca
    $global:Lab.Reg[$env:COMPUTERNAME]['Active'] = $CACommonName
    if ($CAType -eq 'StandaloneRootCA') {
        $now = [DateTimeOffset]::UtcNow
        $ca.Certificate = (New-LabRequest $CACommonName $key).CreateSelfSigned($now, $now.AddYears($ValidityPeriodUnits))
        Save-LabCertificate $ca.Certificate "W:\Windows\System32\CertSrv\CertEnroll\$($env:COMPUTERNAME)_$CACommonName.crt"
        $global:Lab.Service[$env:COMPUTERNAME] = 'Running'
    } else {
        Set-Content -Path $OutputCertRequestFile -Value "LAB REQUEST $env:COMPUTERNAME"
        New-LabBuiltInTemplate
        $global:Lab.Service[$env:COMPUTERNAME] = 'Stopped'
    }
}

function global:certutil.exe {
    # The service says it is running before the authority answers.
    if ($args[0] -eq '-pingadmin') {
        $global:LASTEXITCODE = 0
        if ($global:Lab.Service[$env:COMPUTERNAME] -ne 'Running') { $global:LASTEXITCODE = -2147023174 }
        elseif ($global:Lab.Late[$env:COMPUTERNAME]) { $global:Lab.Late[$env:COMPUTERNAME] = $false; $global:LASTEXITCODE = -2147023174 }
        return "CertUtil: -pingadmin $global:LASTEXITCODE"
    }
    Add-LabLog "certutil $($args -join ' ')"
    $global:LASTEXITCODE = 0
    $ca  = $global:Lab.Ca[$env:COMPUTERNAME]
    $reg = $global:Lab.Reg[$env:COMPUTERNAME]
    $verb = @($args | Where-Object { $_ -ne '-f' })[0]
    switch ($verb) {
        '-setreg' { $reg[($args[1] -replace '^CA\\', '')] = $args[2] }
        '-crl' {
            if ($global:Lab.Service[$env:COMPUTERNAME] -ne 'Running') { throw 'Lab: -crl needs the service running.' }
            if ($global:Lab.Late[$env:COMPUTERNAME]) { $global:LASTEXITCODE = -2147023174; return 'The RPC server is unavailable.' }
            $overlap = [int]$reg.CRLOverlapUnits
            if ($reg.CRLOverlapPeriod -eq 'Weeks') { $overlap *= 7 }
            $now = [datetime]::UtcNow.AddMinutes(-10)
            foreach ($entry in $reg.CRLPublicationURLs -split '\\n') {
                $flag, $target = $entry -split ':', 2
                if (-not ([int]$flag -band 1) -or $target -match '^(http|ldap):') { continue }
                $file = $target.Replace('%3', $ca.Name).Replace('%8', '').Replace('%9', '')
                [IO.File]::WriteAllBytes((Join-Path (Convert-Path (Split-Path $file)) (Split-Path $file -Leaf)), (New-LabCrlByte $now $now.AddDays(7 * [int]$reg.CRLPeriodUnits + $overlap)))
            }
        }
        # A list without a directory location in it needs to be told where it goes.
        '-dspublish' { if ($args[2] -like '*.crl' -and $args.Count -lt 5) { $global:LASTEXITCODE = -2147023728; return 'A required CRL extension is missing' } }
        '-resubmit' { $global:Lab.Requests[[int]$args[1]].Approved = $true }
        '-ca.cert' { Save-LabCertificate $ca.Certificate $args[-1] }
        '-renewCert' {
            if ($args[1] -ne 'ReuseKeys') { throw 'Lab: this renewal would have made a new key.' }
            if ($global:Lab.Service[$env:COMPUTERNAME] -eq 'Running') { throw 'Lab: the service was still running.' }
            Set-Content -Path "W:\SUBCA.catsnackjack.com_$($ca.Name).req" -Value "LAB REQUEST $env:COMPUTERNAME"
        }
        '-installCert' {
            $file = $args[1] -replace 'chain\.p7b$', '.cer'
            $ca.Certificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (Convert-Path $file)
            $suffix = ''
            if ($ca.Renewals) { $suffix = "($($ca.Renewals))" }
            $ca.Renewals++
            Save-LabCertificate $ca.Certificate "W:\Windows\System32\CertSrv\CertEnroll\$env:COMPUTERNAME.catsnackjack.com_$($ca.Name)$suffix.crt"
        }
    }
    "CertUtil: $verb command completed successfully."
}

function global:certreq.exe {
    Add-LabLog "certreq $($args -join ' ')"
    $global:LASTEXITCODE = 0
    switch ($args[0]) {
        '-submit' {
            $id = $global:Lab.Requests.Count + 2
            $global:Lab.Requests[$id] = @{ From = (Get-Content $args[4]) -replace 'LAB REQUEST ', ''; Approved = $false }
            $global:LASTEXITCODE = $global:Lab.SubmitExitCode
            "RequestId: $id"; "RequestId: `"$id`""; 'Certificate request is pending: Taken Under Submission (0)'
        }
        '-retrieve' {
            $entry = $global:Lab.Requests[[int]$args[4]]
            if (-not $entry.Approved) { throw 'Lab: retrieved before it was approved.' }
            $root = $global:Lab.Ca['ROOTCA']
            $sub  = $global:Lab.Ca[$entry.From]
            $reg  = $global:Lab.Reg['ROOTCA']
            $request = New-LabRequest $sub.Name $sub.Key
            foreach ($pair in @(@('2.5.29.31', 'CRLPublicationURLs'), @('1.3.6.1.5.5.7.1.1', 'CACertPublicationURLs'))) {
                $url = @($reg[$pair[1]] -split '\\n' | Where-Object { $_ -match '^\d+:http' })[0] -replace '^\d+:', ''
                $url = $url.Replace('%1', 'ROOTCA').Replace('%3', $root.Name) -replace '%\d', ''
                if ($global:Lab.IssueWrongUrl) { $url = $url -replace 'http://[^/]+', 'http://rootca' }
                $request.CertificateExtensions.Add((New-LabUrlExtension $pair[0] $url.Replace(' ', '%20')))
            }
            $now = [DateTimeOffset]::UtcNow.AddSeconds(5 * $global:Lab.Requests.Count)
            if ($sub.Certificate) { $now = $now.AddMinutes(5) }
            if ($now -lt $root.Certificate.NotBefore) { $now = [DateTimeOffset]$root.Certificate.NotBefore }
            $serial = [guid]::NewGuid().ToByteArray(); $serial[0] = $serial[0] -band 0x7F
            Save-LabCertificate $request.Create($root.Certificate, $now, $now.AddYears([int]$reg.ValidityPeriodUnits), $serial) $args[5]
            Set-Content $args[6] 'LAB CHAIN'
        }
    }
}

function global:auditpol.exe { Add-LabLog "auditpol $($args -join ' ')"; $global:LASTEXITCODE = 0; if ($args[0] -eq '/get') { "$env:COMPUTERNAME,System,Certification Services,{0CCE9221-69AE-11D9-BED3-505054503030},Success and Failure," } }
function global:icacls.exe { Add-LabLog "icacls $($args -join ' ')"; $global:LASTEXITCODE = 0; 'Successfully processed 1 files' }
function global:reg.exe { Add-LabLog "reg $($args -join ' ')"; $global:LASTEXITCODE = 0; Set-Content $args[2] 'LAB REG' }

function global:Backup-CARoleService {
    param([string]$Path, [securestring]$Password, [switch]$Force)
    Add-LabLog "Backup-CARoleService $Path protected=$($null -ne $Password)"
    Set-Content "$Path\$($global:Lab.Ca[$env:COMPUTERNAME].Name).p12" 'LAB KEY'
    New-Item -ItemType Directory "$Path\Database" -Force | Out-Null
    Set-Content "$Path\Database\certbkxp.dat" 'LAB DB'
}

function global:Get-CATemplate { $global:Lab.Published | ForEach-Object { [pscustomobject]@{ Name = $_ } } }
function global:Add-CATemplate { param([string]$Name, [switch]$Force) Add-LabLog "Add-CATemplate $Name"; $global:Lab.Published += $Name }

#endregion

#region Machine

function global:Get-CimInstance { param($ClassName) [pscustomobject]@{ PartOfDomain = ($env:COMPUTERNAME -ne 'ROOTCA'); Domain = $global:Lab.Domain } }
function global:Get-NetAdapter { [CmdletBinding()] param() }
function global:Install-WindowsFeature { param($Name, [switch]$IncludeManagementTools) Add-LabLog "Install-WindowsFeature $Name" }
function global:Start-Sleep { }
function global:Get-Service { param($Name) [pscustomobject]@{ Name = $Name; Status = $global:Lab.Service[$env:COMPUTERNAME] } }
function global:Start-Service { param($Name) Add-LabLog "Start-Service $Name"; $global:Lab.Service[$env:COMPUTERNAME] = 'Running'; $global:Lab.Late[$env:COMPUTERNAME] = $true }
function global:Stop-Service { param($Name) Add-LabLog "Stop-Service $Name"; $global:Lab.Service[$env:COMPUTERNAME] = 'Stopped' }
function global:Restart-Service { param($Name) Add-LabLog "Restart-Service $Name"; $global:Lab.Late[$env:COMPUTERNAME] = $true }
function global:Import-Module { }
function global:Read-Host {
    param($Prompt, [switch]$AsSecureString)
    if ($AsSecureString) {
        $secure = New-Object securestring
        foreach ($c in 'lab-only-not-a-secret'.ToCharArray()) { $secure.AppendChar($c) }
        return $secure
    }
    if ($global:Lab.Answers.Count) { $next = $global:Lab.Answers[0]; $global:Lab.Answers.RemoveAt(0); return $next }
    'YES'
}

#endregion

#region Web server and DNS

function global:Get-SmbShare { [CmdletBinding()] param($Name) if ($Name -eq 'SYSVOL') { $Name } else { $global:Lab.Shares[$env:COMPUTERNAME] } }
function global:New-SmbShare { param($Name, $Path, $Description, $FullAccess) Add-LabLog "New-SmbShare $Name $Path $($FullAccess -join ',')"; $global:Lab.Shares[$env:COMPUTERNAME] = $Name }
function global:Get-SmbShareAccess { param($Name) }
function global:Get-WebVirtualDirectory { [CmdletBinding()] param($Site, $Name) $global:Lab.VDirs[$env:COMPUTERNAME] }
function global:New-WebVirtualDirectory { param($Site, $Name, $PhysicalPath) Add-LabLog "New-WebVirtualDirectory $Site/$Name $PhysicalPath"; $global:Lab.VDirs[$env:COMPUTERNAME] = $Name }
function global:Set-WebConfigurationProperty { param($Filter, $Name, $Value, $PSPath, $Location) Add-LabLog "Set-WebConfigurationProperty $Filter $Name='$Value' $PSPath $Location".Trim() }
function global:Get-WebConfigurationProperty { param($Filter, $Name, $PSPath, $Location) [pscustomobject]@{ Value = '' } }
function global:Get-DnsServerZone { param($Name, $ComputerName) }
function global:Get-DnsServerResourceRecord { [CmdletBinding()] param($ZoneName, $Name, $RRType, $ComputerName) $global:Lab.Dns | ForEach-Object { [pscustomobject]@{ RecordData = [pscustomobject]@{ IPv4Address = $_ } } } }
function global:Add-DnsServerResourceRecordA { param($ZoneName, $Name, $IPv4Address, $TimeToLive, $ComputerName) Add-LabLog "Add-DnsServerResourceRecordA $Name.$ZoneName $IPv4Address $TimeToLive $ComputerName".Trim(); $global:Lab.Dns += $IPv4Address }
function global:Resolve-DnsName { [CmdletBinding()] param($Name, $Type) if ($Type -eq 'SRV') { return [pscustomobject]@{ NameTarget = 'dc01' } }; $global:Lab.Dns | ForEach-Object { [pscustomobject]@{ Name = $Name; IPAddress = $_ } } }
function global:Invoke-WebRequest {
    param($Uri, $OutFile, [switch]$UseBasicParsing)
    $url = [uri]$Uri
    if ($url.Host -eq 'localhost') { return [pscustomobject]@{ StatusCode = 200 } }
    $server = $url.Host
    if ($server -like '*.*') { $server = 'PKI-WEB01' }
    $file = Join-Path $global:Lab.Root "$($server.ToUpperInvariant())/P/PKI/$([uri]::UnescapeDataString($url.Segments[-1]))"
    if (-not (Test-Path -LiteralPath $file)) { throw "404 $Uri" }
    Copy-Item -LiteralPath $file -Destination $OutFile
}

#endregion

#region Directory and group policy

function global:Get-ADGroup { param($Filter) $name = $Filter -replace "^Name -eq '|'$", ''; $global:Lab.Groups | Where-Object { $_ -eq $name } }
function global:New-ADGroup { param($Name, $GroupScope, $GroupCategory, $Path, $Description) Add-LabLog "New-ADGroup $Name $GroupScope $GroupCategory $Path"; $global:Lab.Groups += $Name }
function global:Get-ADObject {
    param($LDAPFilter, $SearchBase, $Identity, $Properties, $SearchScope)
    if ($LDAPFilter -eq '(objectClass=*)') { return $SearchBase }
    if ($LDAPFilter -like '*pKIEnrollmentService*') { return $global:Lab.OtherCa | ForEach-Object { [pscustomobject]@{ Name = $_ } } }
    if ($Identity -like 'CN=OID,*') { return [pscustomobject]@{ 'msPKI-Cert-Template-OID' = '1.3.6.1.4.1.311.21.8.1.2.3' } }
    if ($Identity -like '*CN=Enrollment Services*') { return [pscustomobject]@{ certificateTemplates = $global:Lab.Published } }
    if ($LDAPFilter -match '\(cn=([^)]+)\)') { return $global:Lab.Ad | Where-Object { $_.Name -eq $Matches[1] } }
    if ($LDAPFilter -match 'OID=([^)]+)\)') { return $global:Lab.Ad | Where-Object { $_.'msPKI-Cert-Template-OID' -eq $Matches[1] } }
}
function global:New-ADObject {
    param($Name, $DisplayName, $Type, $Path, [hashtable]$OtherAttributes)
    Add-LabLog "New-ADObject $Type $(if ($Type -like '*Oid') { '(identifier)' } else { $Name })"
    $object = [pscustomobject]@{ Name = $Name; displayName = $DisplayName; Type = $Type; Rules = New-Object System.Collections.Generic.List[object]; nTSecurityDescriptor = $null }
    foreach ($key in $OtherAttributes.Keys) { $object | Add-Member -NotePropertyName $key -NotePropertyValue $OtherAttributes[$key] -Force }
    # What a real directory puts on a new template by itself.
    if ($Type -eq 'pKICertificateTemplate') { $object.Rules.Add([pscustomobject]@{ AccessControlType = 'Allow'; ActiveDirectoryRights = 0xF01FF; ObjectType = [guid]::Empty; IdentityReference = [pscustomobject]@{ Value = 'S-1-5-18' } }) }
    $descriptor = [pscustomobject]@{ Rules = $object.Rules }
    $descriptor | Add-Member -MemberType ScriptMethod -Name GetAccessRules -Value { $this.Rules }
    $object.nTSecurityDescriptor = $descriptor
    $global:Lab.Ad.Add($object)
}
function global:Get-GPO { [CmdletBinding()] param($Name) $global:Lab.Gpo[$Name] }
function global:New-GPO { param($Name, $Comment) Add-LabLog "New-GPO $Name"; $global:Lab.Gpo[$Name] = @{} }
function global:Set-GPRegistryValue { param($Name, $Key, $ValueName, $Type, $Value) Add-LabLog "Set-GPRegistryValue $Key $ValueName=$Value" }
function global:Get-GPPrefRegistryValue { [CmdletBinding()] param($Name, $Context, $Key, $ValueName) $global:Lab.Gpo[$Name][$Key] }
function global:Set-GPPrefRegistryValue { param($Name, $Context, $Action, $Key, $ValueName, $Type, $Value) Add-LabLog "Set-GPPrefRegistryValue $Context $Action $($Key -replace '[0-9A-F]{40}', '<thumbprint>') $ValueName $Type"; $global:Lab.Gpo[$Name][$Key] = $Value }
function global:Get-GPInheritance { param($Target) [pscustomobject]@{ GpoLinks = @($global:Lab.Links | ForEach-Object { [pscustomobject]@{ DisplayName = $_ } }) } }
function global:New-GPLink { param($Name, $Target) Add-LabLog "New-GPLink $Name $Target"; $global:Lab.Links += $Name }

function global:New-LabBuiltInTemplate {
    # The built-in templates the five are copied from, with the values [MS-CRTD] appendix A
    # lists for them. Setup of an enterprise CA puts them in the directory.
    if ($global:Lab.Ad | Where-Object Name -eq 'Workstation') { return }
    $year = [byte[]](0x00, 0x40, 0x39, 0x87, 0x2E, 0xE1, 0xFE, 0xFF)
    $two  = [byte[]](0x00, 0x80, 0x72, 0x0E, 0x5D, 0xC2, 0xFD, 0xFF)
    $six  = [byte[]](0x00, 0x80, 0xA6, 0x0A, 0xFF, 0xDE, 0xFF, 0xFF)
    foreach ($entry in @(
            @{ Name = 'Workstation'; F = 66144; N = 134217728; E = 32; P = 0; V = 2; R = 101; Y = $year; X = @('2.5.29.15'); C = @('1,Microsoft RSA SChannel Cryptographic Provider'); U = @('1.3.6.1.5.5.7.3.2') }
            @{ Name = 'User'; F = 66106; N = -1509949440; E = 41; P = 16; V = 1; R = 3; Y = $year; X = @('2.5.29.15'); C = @('2,Microsoft Base Cryptographic Provider v1.0', '1,Microsoft Enhanced Cryptographic Provider v1.0'); U = @('1.3.6.1.4.1.311.10.3.4', '1.3.6.1.5.5.7.3.4', '1.3.6.1.5.5.7.3.2') }
            @{ Name = 'KerberosAuthentication'; F = 65632; N = 138412032; E = 32; P = 0; V = 2; R = 110; Y = $year; X = @('2.5.29.15', '2.5.29.17'); C = @('1,Microsoft RSA SChannel Cryptographic Provider'); U = @('1.3.6.1.5.5.7.3.2', '1.3.6.1.5.5.7.3.1', '1.3.6.1.4.1.311.20.2.2', '1.3.6.1.5.2.3.5') }
            @{ Name = 'WebServer'; F = 66113; N = 1; E = 0; P = 0; V = 1; R = 4; Y = $two; X = @('2.5.29.15'); C = @('2,Microsoft DH SChannel Cryptographic Provider', '1,Microsoft RSA SChannel Cryptographic Provider'); U = @('1.3.6.1.5.5.7.3.1') }
        )) {
        $attributes = @{
            flags = $entry.F; revision = $entry.R; pKIDefaultKeySpec = 1; pKIMaxIssuingDepth = 0; pKIKeyUsage = [byte[]](0xA0, 0); pKIExpirationPeriod = $entry.Y; pKIOverlapPeriod = $six
            pKICriticalExtensions = [string[]]$entry.X; pKIDefaultCSPs = [string[]]$entry.C; pKIExtendedKeyUsage = [string[]]$entry.U
            'msPKI-RA-Signature' = 0; 'msPKI-Enrollment-Flag' = $entry.E; 'msPKI-Private-Key-Flag' = $entry.P; 'msPKI-Certificate-Name-Flag' = $entry.N
            'msPKI-Minimal-Key-Size' = 2048; 'msPKI-Template-Schema-Version' = $entry.V; 'msPKI-Template-Minor-Revision' = 0; 'msPKI-Cert-Template-OID' = "1.2.3.$($entry.F)"
        }
        # Version 1 templates do not have this one.
        if ($entry.V -gt 1) { $attributes['msPKI-Certificate-Application-Policy'] = [string[]]$entry.U }
        New-ADObject -Name $entry.Name -DisplayName $entry.Name -Type 'pKICertificateTemplate' -Path 'built-in' -OtherAttributes $attributes
    }
}

#endregion
