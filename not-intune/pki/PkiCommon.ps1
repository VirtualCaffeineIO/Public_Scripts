# Shared functions for the PKI phase scripts. Dot-sourced by each of them, not run directly.
# Windows PowerShell 5.1 syntax: that is what Windows Server 2022 and 2025 ship with.

$script:PkiForce = $false

#region Estate file

function Get-PkiEstateProblem {
    # Returns one string per problem, and nothing when the estate is usable.
    param([Parameter(Mandatory)][hashtable]$Estate)

    $required = @{
        Organisation = 'PolicyOid', 'PolicyNotice'
        Directory    = 'DnsName', 'NetBiosName', 'ForestRootDN', 'GroupPath', 'GpoLinkTarget'
        Crypto       = 'KeyLength', 'Hash', 'Provider'
        RootCA       = 'ComputerName', 'CommonName', 'Folder', 'ValidityYears', 'CrlPeriodWeeks', 'CrlOverlapWeeks'
        IssuingCA    = 'ComputerName', 'CommonName', 'Folder', 'ValidityYears', 'MaxIssuedYears', 'CrlPeriodWeeks', 'CrlOverlapDays'
        Web          = 'PkiHost', 'VirtualDirectory', 'SiteName', 'Folder', 'ShareName', 'Servers'
        Dns          = 'Zone', 'Record', 'Mode', 'LoadBalancerAddress', 'TtlSeconds'
        Transfer     = 'RootExport', 'SubExport'
        Backup       = 'LocalFolder', 'Share'
        GroupPolicy  = 'TrustName', 'AutoEnrollName'
    }

    $missing = @(foreach ($section in ($required.Keys | Sort-Object)) {
            if ($Estate[$section] -isnot [hashtable]) { "Section $section is missing."; continue }
            foreach ($key in $required[$section]) {
                $value = $Estate[$section][$key]
                if ($null -eq $value -or "$value".Trim() -eq '') { "$section.$key is missing or empty." }
            }
        })
    if ($Estate.SchemaVersion -ne '1.0') { $missing += "SchemaVersion is '$($Estate.SchemaVersion)'. These scripts read 1.0." }
    if (-not $Estate.Templates) { $missing += 'Templates is missing or empty.' }
    if ($missing) { return $missing }

    $dn       = '^((OU|CN)=[^,]+,)*DC=[^,]+(,DC=[^,]+)*$'
    $hostName = '^[A-Za-z0-9]([A-Za-z0-9\-]{0,13}[A-Za-z0-9])?$'
    $folder   = '^[A-Za-z]:\\[^\\].*[^\\]$'
    $address  = '^((25[0-5]|2[0-4]\d|1?\d?\d)(\.|$)){4}$'

    # Files from before there was a choice do not have it.
    $keyType = $Estate.Crypto.KeyType
    if (-not $keyType) { $keyType = 'RSA' }

    $patterns = @(
        , @('Organisation.PolicyOid', $Estate.Organisation.PolicyOid, '^\d+(\.\d+)+$')
        , @('Organisation.PolicyNotice', $Estate.Organisation.PolicyNotice, '^[^"\r\n]+$')
        , @('Directory.DnsName', $Estate.Directory.DnsName, '^[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+$')
        , @('Directory.NetBiosName', $Estate.Directory.NetBiosName, '^[A-Za-z0-9\-]{1,15}$')
        , @('Directory.ForestRootDN', $Estate.Directory.ForestRootDN, '^DC=[^,]+(,DC=[^,]+)*$')
        , @('Directory.GroupPath', $Estate.Directory.GroupPath, $dn)
        , @('Directory.GpoLinkTarget', $Estate.Directory.GpoLinkTarget, $dn)
        , @('Crypto.KeyType', $keyType, '^(RSA|ML-DSA)$')
        , @('Crypto.KeyLength', $Estate.Crypto.KeyLength, '^(3072|4096)$')
        , @('Crypto.Hash', $Estate.Crypto.Hash, '^SHA(256|384|512)$')
        , @('RootCA.ComputerName', $Estate.RootCA.ComputerName, $hostName)
        , @('RootCA.CommonName', $Estate.RootCA.CommonName, '^[A-Za-z0-9][A-Za-z0-9 \-]{0,50}$')
        , @('RootCA.Folder', $Estate.RootCA.Folder, $folder)
        , @('IssuingCA.ComputerName', $Estate.IssuingCA.ComputerName, $hostName)
        , @('IssuingCA.CommonName', $Estate.IssuingCA.CommonName, '^[A-Za-z0-9][A-Za-z0-9 \-]{0,50}$')
        , @('IssuingCA.Folder', $Estate.IssuingCA.Folder, $folder)
        , @('Web.PkiHost', $Estate.Web.PkiHost, '^[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+$')
        , @('Web.VirtualDirectory', $Estate.Web.VirtualDirectory, '^[A-Za-z0-9\-]+$')
        , @('Web.Folder', $Estate.Web.Folder, $folder)
        , @('Web.ShareName', $Estate.Web.ShareName, '^[A-Za-z0-9\-]+\$?$')
        , @('Dns.Mode', $Estate.Dns.Mode, '^(LoadBalancer|RoundRobin)$')
        , @('Dns.LoadBalancerAddress', $Estate.Dns.LoadBalancerAddress, $address)
        , @('Transfer.RootExport', $Estate.Transfer.RootExport, $folder)
        , @('Transfer.SubExport', $Estate.Transfer.SubExport, $folder)
        , @('Backup.LocalFolder', $Estate.Backup.LocalFolder, $folder)
        , @('Backup.Share', $Estate.Backup.Share, '^\\\\[^\\]+\\[^\\]+(\\[^\\]+)*$')
    )
    foreach ($entry in $patterns) {
        if ("$($entry[1])" -notmatch $entry[2]) { "$($entry[0]) is not valid: '$($entry[1])'." }
    }

    if ($Estate.RootCA.ComputerName -eq $Estate.IssuingCA.ComputerName) { 'RootCA and IssuingCA name the same computer.' }
    if ($Estate.RootCA.CommonName -eq $Estate.IssuingCA.CommonName) { 'RootCA and IssuingCA have the same common name.' }
    if ($Estate.IssuingCA.ValidityYears -ge $Estate.RootCA.ValidityYears) { 'IssuingCA.ValidityYears must be shorter than RootCA.ValidityYears.' }
    if ($Estate.IssuingCA.MaxIssuedYears -ge $Estate.IssuingCA.ValidityYears) { 'IssuingCA.MaxIssuedYears must be shorter than IssuingCA.ValidityYears.' }
    if ("$($Estate.Dns.Record).$($Estate.Dns.Zone)" -ne $Estate.Web.PkiHost) { "Dns.Record and Dns.Zone make '$($Estate.Dns.Record).$($Estate.Dns.Zone)', which is not Web.PkiHost." }

    if (-not $Estate.Web.Servers) { 'Web.Servers is empty. One web server is the least.' }
    foreach ($server in @($Estate.Web.Servers)) {
        if ("$($server.Name)" -notmatch $hostName) { "Web.Servers has a name that is not valid: '$($server.Name)'." }
        if ("$($server.Address)" -notmatch $address) { "Web.Servers $($server.Name) has an address that is not valid: '$($server.Address)'." }
    }

    $seen = @{}
    foreach ($template in @($Estate.Templates)) {
        $name = "$($template.Name)"
        if ($name -notmatch '^[A-Za-z0-9\-]+$') { "Template name '$name' must have no spaces."; continue }
        if ($seen[$name]) { "Template $name is listed twice." }
        $seen[$name] = $true
        foreach ($flag in 'SubjectSupplied', 'Exportable', 'ManagerApproval') {
            if ($template[$flag] -isnot [bool]) { "Template $name needs $flag set to `$true or `$false." }
        }
        if ("$($template.Base)" -notmatch '^[A-Za-z0-9]+$') { "Template $name needs a Base, the name of a built-in template." }
        if ($template.KeyUsage -notin 'Signature', 'SignatureAndEncryption') { "Template $name needs KeyUsage set to Signature or SignatureAndEncryption." }
        elseif ($keyType -eq 'ML-DSA' -and $template.KeyUsage -ne 'Signature') { "Template $name has KeyUsage $($template.KeyUsage). An ML-DSA key can only sign, so it has to be Signature." }
        if ($template.PublishToDirectory -isnot [bool]) { "Template $name needs PublishToDirectory set to `$true or `$false." }
        if (-not $template.Purposes) { "Template $name has no Purposes. A certificate with none can be used for anything." }
        foreach ($purpose in @($template.Purposes)) { if ("$purpose" -notmatch '^\d+(\.\d+)+$') { "Template $name has a purpose that is not an object identifier: '$purpose'." } }
        foreach ($grant in @($template.Rights)) {
            if (-not $grant.Account) { "Template $name has a rights entry with no Account." }
            foreach ($right in @($grant.Rights)) {
                if ($right -notin 'Read', 'Enroll', 'Autoenroll') { "Template $name asks for an unknown right '$right'." }
                if ($right -eq 'Autoenroll' -and $keyType -eq 'ML-DSA') { "Template $name grants Autoenroll. An ML-DSA hierarchy is for testing beside the RSA one, and nothing enrols from it by itself." }
                if ($right -eq 'Autoenroll' -and $template.SubjectSupplied) {
                    "Template $name takes its subject from the request and also grants Autoenroll. Those two never belong together."
                }
            }
        }
    }
}

function Get-PkiKeySetting {
    # What Windows has to be told about the key of one authority, and what its certificate has to
    # show. Every ML-DSA parameter set has one key size, and it hashes the message itself.
    # https://learn.microsoft.com/windows-server/identity/ad-cs/configure-ml-dsa-certification-authority
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][ValidateSet('Root', 'Issuing')][string]$Authority)
    if ($Estate.Crypto.KeyType -eq 'ML-DSA') {
        $set  = @{ Root = 87; Issuing = 65 }[$Authority]
        $size = @{ 87 = 20736; 65 = 15616 }[$set]
        return @{
            Provider = "ML-DSA:$set#Microsoft Software Key Storage Provider"; KeyLength = $size; Hash = 'NoHash'; Text = "ML-DSA-$set"
            KeyOid = @{ 87 = '2.16.840.1.101.3.4.3.19'; 65 = '2.16.840.1.101.3.4.3.18' }[$set]
            # Both certificates are signed by the root.
            SignatureOid = '2.16.840.1.101.3.4.3.19'
        }
    }
    @{
        Provider = $Estate.Crypto.Provider; KeyLength = $Estate.Crypto.KeyLength; Hash = $Estate.Crypto.Hash
        Text = "RSA $($Estate.Crypto.KeyLength) bit, $($Estate.Crypto.Hash)"; KeyOid = '1.2.840.113549.1.1.1'
        # RFC 4055.
        SignatureOid = @{ SHA256 = '1.2.840.113549.1.1.11'; SHA384 = '1.2.840.113549.1.1.12'; SHA512 = '1.2.840.113549.1.1.13' }["$($Estate.Crypto.Hash)"]
    }
}

function Confirm-PkiKeySupport {
    # An authority can use ML-DSA from the update of May 2026 on Windows Server 2025, KB5087539,
    # which is build 26100.32860. https://learn.microsoft.com/windows-server/identity/ad-cs/ml-dsa-overview
    param([Parameter(Mandatory)][hashtable]$Estate)
    if ($Estate.Crypto.KeyType -ne 'ML-DSA') { return }
    $windows = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $build   = [version]"$($windows.CurrentBuild).$($windows.UBR)"
    if ($build -lt [version]'26100.32860') {
        throw "This server is on build $build. An ML-DSA authority needs Windows Server 2025 with the update of May 2026 (KB5087539, build 26100.32860) or a later one. Install the updates, or use Windows Server 2025 if this is an older version."
    }
}

function Test-PkiAddressInPrefix {
    # Whether an address can be given to a machine in this prefix. Azure keeps the first four
    # addresses and the last one of every subnet. With -Any those count too.
    param([Parameter(Mandatory)][string]$Address, [Parameter(Mandatory)][string]$Prefix, [switch]$Any)
    $number = { param($text) $n = [long]0; foreach ($part in $text -split '\.') { $n = $n * 256 + [int]$part }; $n }
    $network, $bits = $Prefix -split '/'
    $size  = [long][math]::Pow(2, 32 - [int]$bits)
    $first = (& $number $network)
    $first = $first - ($first % $size)
    $value = (& $number $Address) - $first
    if ($Any) { return ($value -ge 0 -and $value -lt $size) }
    $value -ge 4 -and $value -lt ($size - 1)
}

function Get-PkiAzureProblem {
    # The Azure section, for the way it is about to be used. One string per problem.
    param([Parameter(Mandatory)][hashtable]$Estate, [switch]$NewTestForest)
    $azure = $Estate.Azure
    if ($azure -isnot [hashtable]) { return 'Section Azure is missing.' }
    $hostName = '^[A-Za-z0-9]([A-Za-z0-9\-]{0,13}[A-Za-z0-9])?$'
    $address  = '^((25[0-5]|2[0-4]\d|1?\d?\d)(\.|$)){4}$'
    foreach ($entry in @(
            , @('SubscriptionId', '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$')
            # Empty means it is asked for, or taken from the virtual network.
            , @('Location', '^[a-z0-9]*$')
            , @('ResourceGroup', '^[A-Za-z0-9._()\-]{0,89}[A-Za-z0-9_()\-]$')
            , @('RootResourceGroup', '^[A-Za-z0-9._()\-]{0,89}[A-Za-z0-9_()\-]$')
            # No d in the features: Standard_D2s_v5 has no temporary disk, Standard_D2ds_v5 does.
            # The second generation of the B sizes has none either.
            , @('VmSize', '^(Standard|Basic)_([A-Z]+\d+(-\d+)?[a-ce-z]*_v[5-9]|B\d+[a-ce-z]*_v2)$')
            , @('ImageSku', '^[a-z0-9\-]+$')
            , @('Servers', '^(Create|Existing)$')
            , @('DataDiskGB', '^\d{2,4}$')
            , @('DiskType', '^(Premium_LRS|StandardSSD_LRS)$')
            , @('LocalAdminName', '^(?!(administrator|admin|user|guest|root|pkirun)$)[A-Za-z][A-Za-z0-9]{0,19}$')
            , @('IssuingAddress', $address)
        )) {
        if ("$($azure[$entry[0]])" -notmatch $entry[1]) { "Azure.$($entry[0]) is not valid: '$($azure[$entry[0]])'." }
    }
    if ($azure.ResourceGroup -eq $azure.RootResourceGroup) { 'Azure.RootResourceGroup must be a different group, so access to the root can be granted separately.' }
    if ($Estate.Dns.Mode -ne 'RoundRobin') { 'Dns.Mode must be RoundRobin. This rollout does not build a load balancer.' }

    $names     = @($Estate.RootCA.ComputerName, $Estate.IssuingCA.ComputerName) + @($Estate.Web.Servers | ForEach-Object { $_.Name })
    $addresses = @($azure.IssuingAddress) + @($Estate.Web.Servers | ForEach-Object { $_.Address })
    if ($NewTestForest) {
        $test = $azure.TestForest
        if ($test -isnot [hashtable]) { return 'Section Azure.TestForest is missing.' }
        if ("$($test.ComputerName)" -notmatch $hostName) { "Azure.TestForest.ComputerName is not valid: '$($test.ComputerName)'." }
        if ("$($test.Address)" -notmatch $address) { return "Azure.TestForest.Address is not valid: '$($test.Address)'." }
        if ("$($test.NetworkPrefix)" -notmatch '^(\d{1,3}\.){3}\d{1,3}/(1[6-9]|2[0-8])$') { return "Azure.TestForest.NetworkPrefix is not valid: '$($test.NetworkPrefix)'." }
        $names     += $test.ComputerName
        $addresses += $test.Address
        foreach ($item in $addresses | Where-Object { $_ -match $address }) {
            if (-not (Test-PkiAddressInPrefix -Address $item -Prefix $test.NetworkPrefix)) { "$item cannot be used in $($test.NetworkPrefix)." }
        }
        if ($azure.Servers -eq 'Existing') { 'Azure.Servers is Existing. That is for a domain you already have, not for a new test domain.' }
    } else {
        if ($azure.Servers -ne 'Existing' -and "$($azure.SubnetId)" -notmatch '^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Network/virtualNetworks/[^/]+/subnets/[^/]+$') {
            'Azure.SubnetId must be the full resource ID of a subnet that reaches the domain. For a new domain, use -NewTestForest.'
        }
        foreach ($item in @($azure.DnsServers)) { if ("$item" -notmatch $address) { "Azure.DnsServers has an address that is not valid: '$item'." } }
        if ("$($azure.DnsServer)" -notmatch '^[A-Za-z0-9.\-]+$') { "Azure.DnsServer is not valid: '$($azure.DnsServer)'." }
    }
    foreach ($group in $names | Group-Object | Where-Object Count -gt 1) { "$($group.Name) is the name of $($group.Count) machines." }
    foreach ($group in $addresses | Group-Object | Where-Object Count -gt 1) { "$($group.Name) is the address of $($group.Count) machines." }
}

function Import-PkiEstate {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Estate file not found: $Path" }
    $estate   = Import-PowerShellDataFile -LiteralPath $Path
    $problems = @(Get-PkiEstateProblem -Estate $estate)
    if ($problems) { throw "The estate file has $($problems.Count) problem(s):`n  $($problems -join "`n  ")" }
    $estate
}

#endregion

#region Running steps

function Set-PkiConsoleSelection {
    # A click in a PowerShell window starts a text selection, and Windows holds the program
    # until it is let go. A long run then looks stuck. This turns that off and returns the
    # setting it found, which goes back in with -Mode. Where there is no such console, nothing
    # happens. https://learn.microsoft.com/windows/console/setconsolemode
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Only the window it runs in, and it is put back.')]
    param($Mode)
    if ($env:OS -ne 'Windows_NT') { return }
    try {
        if (-not ('Pki.Console' -as [type])) {
            Add-Type -Namespace Pki -Name Console -MemberDefinition '[DllImport("kernel32.dll")] public static extern System.IntPtr GetStdHandle(int id); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(System.IntPtr handle, out uint mode); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(System.IntPtr handle, uint mode);'
        }
        $handle = [Pki.Console]::GetStdHandle(-10)
        $found  = [uint32]0
        if (-not [Pki.Console]::GetConsoleMode($handle, [ref]$found)) { return }
        # 0x40 is the selection by mouse. 0x80 has to be set for that bit to count.
        $wanted = ($found -band (-bnot [uint32]0x40)) -bor 0x80
        if ($null -ne $Mode) { $wanted = $Mode }
        [void][Pki.Console]::SetConsoleMode($handle, [uint32]$wanted)
        $found
    } catch { Write-Verbose "The console was left as it is. $($_.Exception.Message)" }
}

function Confirm-PkiOperator {
    # A question a person has to answer. -Force on the phase script answers yes.
    param([Parameter(Mandatory)][string]$Question)
    if ($script:PkiForce) { Write-Host "$Question  (answered by -Force)" -ForegroundColor Yellow; return }
    Write-Host ''
    Write-Host $Question -ForegroundColor Yellow
    if ("$(Read-Host 'Type yes to continue')".Trim() -ne 'yes') { throw 'Stopped by the operator. Nothing after this point was run.' }
}

function Invoke-PkiStep {
    # One step of a build sheet. With -WhatIf on the phase script the step is named and not
    # run. With -Confirm the operator is asked before each one.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [Parameter(Mandatory, Position = 1)][scriptblock]$Action,
        [string]$Permanent
    )
    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, $Name)) { return }
    if ($Permanent) { Confirm-PkiOperator $Permanent }
    Write-Host ''
    Write-Host "== $Name" -ForegroundColor Cyan
    # The operator has answered for the whole step. Without this, -Confirm would ask again for
    # every folder and file inside it.
    $ConfirmPreference = 'None'
    & $Action
}

function Invoke-PkiNative {
    # Native tools report failure through the exit code, not through a PowerShell error.
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$PassThru,
        # For the one command whose exit code for a normal outcome is not documented.
        [switch]$IgnoreExitCode
    )
    $output = @(& $Command @Arguments)
    $code   = $LASTEXITCODE
    $output | Out-Host
    if ($code -ne 0 -and -not $IgnoreExitCode) { throw "$Command $($Arguments -join ' ') failed with exit code $code." }
    if ($PassThru) { $output }
}

function Get-PkiAuthorityTrouble {
    # What Windows wrote down about certificate services in the last minutes.
    $lines = foreach ($source in @(@('Application', 'Microsoft-Windows-CertificationAuthority'), @('System', 'Service Control Manager'))) {
        Get-WinEvent -FilterHashtable @{ LogName = $source[0]; ProviderName = $source[1]; Level = 1, 2, 3; StartTime = (Get-Date).AddMinutes(-20) } -MaxEvents 4 -ErrorAction SilentlyContinue |
            ForEach-Object { $text = "$($_.Message)" -replace '\s+', ' '; "$($_.TimeCreated.ToString('HH:mm:ss')) event $($_.Id): $($text.Substring(0, [math]::Min(250, $text.Length)))" }
    }
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='CertSvc'" -ErrorAction SilentlyContinue
    $system  = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    $facts   = "service $($service.State), exit code $($service.ExitCode)/$($service.ServiceSpecificExitCode); up since $($system.LastBootUpTime); drives $((Get-Volume -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object { "$($_.DriveLetter) $([math]::Round($_.SizeRemaining / 1GB)) GB free" }) -join ', ')"
    (@($facts) + @($lines | Where-Object { $_ })) -join "`n  "
}

function Wait-PkiAuthority {
    # Waits until the CA on this machine answers, and starts it when it is stopped. Windows
    # reports the service as running before it answers, by minutes on a machine without a
    # network, and a start that comes too soon after a stop fails.
    param([int]$Minutes = 15)
    $until = (Get-Date).AddMinutes($Minutes)
    $said  = $false
    while ($true) {
        $status = "$((Get-Service -Name certsvc).Status)"
        $answer = "The service is $status."
        if ($status -eq 'Stopped') {
            try { Start-Service -Name certsvc -WarningAction SilentlyContinue; $status = 'Running' } catch { $answer = $_.Exception.Message }
        }
        if ($status -eq 'Running') {
            $answer = @(& certutil.exe -pingadmin)[-1]
            if ($LASTEXITCODE -eq 0) { return }
        }
        if ((Get-Date) -gt $until) { throw "Certificate services did not answer in $Minutes minutes. $answer`
  $(Get-PkiAuthorityTrouble)" }
        if (-not $said) { Write-Host 'Waiting for certificate services to answer.'; $said = $true }
        Start-Sleep -Seconds 10
    }
}

function Restart-PkiAuthority {
    # Never stops it halfway through starting.
    try { Wait-PkiAuthority -Minutes 5 } catch { Write-Host 'Certificate services did not answer before the restart.' }
    Stop-Service -Name certsvc -Force -WarningAction SilentlyContinue
    Wait-PkiAuthority
}

function Invoke-Certutil {
    # These verbs talk to the running CA. The others read and write files and the registry.
    if ($args | Where-Object { $_ -in '-crl', '-CAInfo', '-ca.cert' }) { Wait-PkiAuthority }
    Invoke-PkiNative -Command 'certutil.exe' -Arguments $args
}

function Start-PkiLog {
    param([Parameter(Mandatory)][string]$Name)
    if ($WhatIfPreference) { return }
    $folder = Join-Path $env:ProgramData 'VCIO-PKI\Logs'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Start-Transcript -Path (Join-Path $folder "$Name-$(Get-Date -Format yyyyMMdd-HHmmss).log") | Out-Null
}

function Stop-PkiLog {
    if ($WhatIfPreference) { return }
    try { Stop-Transcript | Out-Null } catch { Write-Verbose 'No transcript was running.' }
}

#endregion

#region Checks before a phase runs

function Assert-PkiMachine {
    # Stops a phase that was started on the wrong machine. Skipped with -WhatIf so a plan can
    # be printed anywhere.
    param(
        [Parameter(Mandatory)][hashtable]$Estate,
        [string]$ComputerName,
        [ValidateSet('Workgroup', 'Domain')][string]$Membership
    )
    if ($WhatIfPreference) { return }
    if ($ComputerName -and $env:COMPUTERNAME -ne $ComputerName) {
        throw "This step runs on $ComputerName. This machine is $env:COMPUTERNAME."
    }
    $system = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($Membership -eq 'Workgroup' -and $system.PartOfDomain) {
        throw 'This machine is domain joined. The offline root is a standalone CA on a workgroup machine.'
    }
    if ($Membership -eq 'Domain') {
        if (-not $system.PartOfDomain) { throw 'This machine is not domain joined.' }
        if ($system.Domain -ne $Estate.Directory.DnsName) {
            throw "This machine is joined to $($system.Domain). The estate file says $($Estate.Directory.DnsName)."
        }
    }
}

function Get-PkiDomainController {
    # PDC, or the nearest writable one, which is the one in Azure when the site is set up.
    param([Parameter(Mandatory)][ValidateSet('PDC', 'Nearest')][string]$Which)
    $domain = [System.DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain()
    if ($Which -eq 'PDC') { $found = $domain.PdcRoleOwner }
    else { $found = $domain.FindDomainController([System.DirectoryServices.ActiveDirectory.LocatorOptions]::WriteableRequired) }
    $site = ''
    try { $site = [System.DirectoryServices.ActiveDirectory.ActiveDirectorySite]::GetComputerSite().Name } catch { Write-Verbose 'This computer is in no site.' }
    [pscustomobject]@{ Name = $found.Name; Site = $found.SiteName; OwnSite = $site }
}

function Get-PkiTokenGroupSid {
    [Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }
}

function Confirm-PkiDirectoryRight {
    # Writing to the forest configuration partition needs Enterprise Admins or an explicit
    # delegation. A delegation cannot be seen from here, so its holder says so.
    if (@(Get-PkiTokenGroupSid) -match '^S-1-5-21-\d+-\d+-\d+-519$') { return }
    Confirm-PkiOperator 'This account is not in Enterprise Admins. The next steps write to the forest configuration partition. Continue only if that right has been delegated to it.'
}

function Get-PkiRegistryValue {
    # One value, or nothing when the key or the value is not there.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
}

function Get-PkiActiveCaName {
    # The common name of the CA configured on this machine, or nothing.
    Get-PkiRegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -Name Active
}

function Get-PkiCaValue {
    # One registry value of a CA configured on this machine.
    param([Parameter(Mandatory)][string]$CommonName, [Parameter(Mandatory)][string]$Name)
    Get-PkiRegistryValue -Path "HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration\$CommonName" -Name $Name
}

function Get-PkiStoreCertificate {
    # The certificates in one of this computer's stores: My, Root or CA.
    param([Parameter(Mandatory)][string]$Store)
    Get-ChildItem -Path "Cert:\LocalMachine\$Store"
}

function Get-PkiCaCertificate {
    # The certificate a CA is using now. CACertHash holds one thumbprint for each renewal.
    param([Parameter(Mandatory)][string]$CommonName)
    $thumbprint = "$(@(Get-PkiCaValue -CommonName $CommonName -Name CACertHash)[-1])" -replace '\s', ''
    if (-not $thumbprint) { throw "No CA named '$CommonName' is configured on this machine." }
    Get-Item -Path "Cert:\LocalMachine\My\$thumbprint"
}

function Confirm-PkiClock {
    Confirm-PkiOperator "This machine says the date and time are $(Get-Date -Format 'dddd d MMMM yyyy HH:mm'). Every date it signs comes from that clock. Is it right?"
}

#endregion

#region Files, certificates and revocation lists

function Get-PkiSharePath {
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][string]$Server)
    "\\$Server\$($Estate.Web.ShareName)"
}

function Get-PkiBaseUrl {
    param([Parameter(Mandatory)][hashtable]$Estate, [string]$Server = $Estate.Web.PkiHost)
    "http://$Server/$($Estate.Web.VirtualDirectory)"
}

function Get-PkiFile {
    # Files matching a pattern in a folder, or a clear error when there are none.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Filter, [string]$Hint)
    $files = @(Get-ChildItem -Path $Folder -Filter $Filter -File -ErrorAction SilentlyContinue)
    if (-not $files) { throw "No $Filter file in $Folder. $Hint".Trim() }
    $files
}

function Copy-PkiFileToWeb {
    # Copies to every web server and compares hashes, because one server quietly holding an
    # older file is the failure two servers exist to avoid.
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][IO.FileInfo[]]$File)
    foreach ($server in $Estate.Web.Servers) {
        $share = Get-PkiSharePath -Estate $Estate -Server $server.Name
        foreach ($item in $File) {
            $target = Join-Path $share $item.Name
            Copy-Item -LiteralPath $item.FullName -Destination $target -Force
            if ((Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $item.FullName).Hash) {
                throw "$target does not match $($item.FullName) after the copy."
            }
            Write-Host "$($server.Name): $($item.Name)"
        }
    }
}

function Get-PkiCertificate {
    param([Parameter(Mandatory)][string]$Path)
    New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (Convert-Path -LiteralPath $Path)
}

function Get-PkiCertificateUrl {
    # Every http, ldap and file location in the CDP and AIA extensions. Read from the raw
    # bytes, because the formatted text is localised.
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    foreach ($extension in $Certificate.Extensions) {
        if ($extension.Oid.Value -notin '2.5.29.31', '1.3.6.1.5.5.7.1.1') { continue }
        $text = [Text.Encoding]::ASCII.GetString($extension.RawData)
        foreach ($match in [regex]::Matches($text, '(http|ldap|file)://[\x20-\x7E]+')) { $match.Value }
    }
}

function Get-PkiIssuedCaProblem {
    # The three things to read on the subordinate certificate before anything trusts it.
    param(
        [Parameter(Mandatory)][hashtable]$Estate,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
    )
    if ($Certificate.GetNameInfo('SimpleName', $false) -ne $Estate.IssuingCA.CommonName) {
        "The subject is '$($Certificate.Subject)', not $($Estate.IssuingCA.CommonName)."
    }
    if ($Certificate.GetNameInfo('SimpleName', $true) -ne $Estate.RootCA.CommonName) {
        "The issuer is '$($Certificate.Issuer)', not $($Estate.RootCA.CommonName)."
    }
    $expected = $Certificate.NotBefore.AddYears($Estate.IssuingCA.ValidityYears)
    if ([math]::Abs(($Certificate.NotAfter - $expected).TotalDays) -gt 2) {
        "It is valid from $($Certificate.NotBefore) to $($Certificate.NotAfter), not $($Estate.IssuingCA.ValidityYears) years."
    }
    $base = (Get-PkiBaseUrl -Estate $Estate) + '/'
    $urls = @(Get-PkiCertificateUrl -Certificate $Certificate)
    foreach ($oid in @(@('2.5.29.31', 'distribution point'), @('1.3.6.1.5.5.7.1.1', 'authority information access'))) {
        if (-not ($Certificate.Extensions | Where-Object { $_.Oid.Value -eq $oid[0] })) { "It has no $($oid[1]) extension." }
    }
    foreach ($url in $urls) {
        if (-not $url.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { "It carries a location outside ${base}: $url" }
    }
}

function Get-PkiChainProblem {
    # Builds a chain the way a relying party does, fetching the revocation lists. One string
    # per problem.
    param(
        [Parameter(Mandatory)][hashtable]$Estate,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
    )
    $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode      = 'Online'
    $chain.ChainPolicy.RevocationFlag      = 'ExcludeRoot'
    $chain.ChainPolicy.UrlRetrievalTimeout = [TimeSpan]::FromSeconds(20)
    if (-not $chain.Build($Certificate)) { $chain.ChainStatus | ForEach-Object { "$($_.Status): $("$($_.StatusInformation)".Trim())" } }
    $top = $chain.ChainElements[$chain.ChainElements.Count - 1].Certificate
    if ($top.GetNameInfo('SimpleName', $false) -ne $Estate.RootCA.CommonName) { "It ends at '$($top.Subject)', not $($Estate.RootCA.CommonName)." }
}

function Get-PkiCrlDate {
    # ThisUpdate and NextUpdate from a DER or base64 revocation list. certutil -dump prints
    # them in the machine's language and date format, which is no use to a script.
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [IO.File]::ReadAllBytes((Convert-Path -LiteralPath $Path))
    if ($bytes[0] -ne 0x30) {
        $text  = [Text.Encoding]::ASCII.GetString($bytes) -replace '-----[^-]+-----', '' -replace '\s', ''
        $bytes = [Convert]::FromBase64String($text)
    }

    $read = {
        param([int]$Offset)
        $length = [int]$bytes[$Offset + 1]
        $start  = $Offset + 2
        if ($length -gt 0x80) {
            $count  = $length - 0x80
            $length = 0
            for ($i = 0; $i -lt $count; $i++) { $length = $length * 256 + $bytes[$start + $i] }
            $start += $count
        }
        [pscustomobject]@{ Tag = [int]$bytes[$Offset]; Start = $start; Next = $start + $length; Length = $length }
    }

    $list = & $read 0
    $body = & $read $list.Start
    $next = $body.Start
    $item = & $read $next
    if ($item.Tag -eq 0x02) { $next = $item.Next; $item = & $read $next }   # version, optional
    $next  = $item.Next                                                     # signature algorithm
    $next  = (& $read $next).Next                                           # issuer
    $dates = @(foreach ($i in 1, 2) {
            $item = & $read $next
            if ($item.Tag -notin 0x17, 0x18) { break }
            $text   = [Text.Encoding]::ASCII.GetString($bytes, $item.Start, $item.Length)
            if ($item.Tag -eq 0x17) {
                # Two digit years: 50 to 99 are 19xx (RFC 5280).
                $century = '20'
                if ([int]$text.Substring(0, 2) -ge 50) { $century = '19' }
                $text = $century + $text
            }
            [datetime]::ParseExact($text, "yyyyMMddHHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal')
            $next = $item.Next
        })
    if ($dates.Count -eq 0) { throw "$Path does not read as a revocation list." }
    $nextUpdate = $null
    if ($dates.Count -gt 1) { $nextUpdate = $dates[1] }
    [pscustomobject]@{ ThisUpdate = $dates[0]; NextUpdate = $nextUpdate }
}

#endregion

#region CA configuration used by more than one phase

function Write-CAPolicy {
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines)
    # AD CS setup reads CAPolicy.inf from the Windows folder and nowhere else.
    # ASCII keeps a byte order mark out of the file. Single quotes keep PowerShell from
    # reading $Windows as a variable.
    $path   = Join-Path $env:windir 'CAPolicy.inf'
    $header = @(
        '[Version]'
        'Signature="$Windows NT$"'
        ''
        '[PolicyStatementExtension]'
        'Policies = AllIssuancePolicy, InternalPolicy'
        'Critical = FALSE'
        ''
        '[AllIssuancePolicy]'
        'OID = 2.5.29.32.0'
        ''
        '[InternalPolicy]'
        "OID = $($Estate.Organisation.PolicyOid)"
        "Notice = `"$($Estate.Organisation.PolicyNotice)`""
        ''
    )
    ($header + $Lines) | Out-File -FilePath $path -Encoding ASCII
    if (-not (Select-String -Path $path -SimpleMatch 'Signature="$Windows NT$"')) {
        throw "$path does not contain the literal signature line. Stopping before setup reads it."
    }
    Get-Content $path | Out-Host
}

function Enable-PkiAuditing {
    # Two switches. The filter alone gives a CA that looks audited and logs nothing.
    # The GUID is the Certification Services subcategory, whose name is localised.
    # A domain audit policy that covers this machine wins over what is set here.
    Invoke-Certutil -setreg CA\AuditFilter 127
    Invoke-PkiNative -Command 'auditpol.exe' -Arguments '/set', '/subcategory:{0CCE9221-69AE-11D9-BED3-505054503030}', '/success:enable', '/failure:enable'
}

function Invoke-PkiRootSigning {
    # The ceremony on the offline root: submit, look, approve, collect, check. Used for the
    # first issuing CA certificate and again for each renewal.
    param(
        [Parameter(Mandatory)][hashtable]$Estate,
        # File name without extension. The request is <Name>.req in the root's CSR folder.
        [Parameter(Mandatory)][string]$Name,
        # Resume a run that stopped after the request was submitted.
        [int]$RequestId
    )
    $folder  = $Estate.RootCA.Folder
    $request = "$folder\CSR\$Name.req"
    $cer     = "$folder\Certs\$Name.cer"
    $chain   = "$folder\Certs\${Name}chain.p7b"
    $config  = "$($Estate.RootCA.ComputerName)\$($Estate.RootCA.CommonName)"

    if (-not (Test-Path -LiteralPath $request)) {
        throw "$request is not there. Carry the request to this machine and put it in $folder\CSR."
    }
    Invoke-Certutil -dump $request
    Confirm-PkiOperator "Read the request above. The subject must be CN=$($Estate.IssuingCA.CommonName). Signing it creates a certificate authority that everything trusting this root will trust."

    Wait-PkiAuthority
    if (-not $RequestId) {
        # A standalone CA holds every request for approval, and Microsoft does not document the
        # exit code certreq gives for that. The request number is what proves it worked, and
        # the two commands after this one fail if it did not.
        $output = Invoke-PkiNative -Command 'certreq.exe' -Arguments '-submit', '-f', '-config', $config, $request, $cer -PassThru -IgnoreExitCode
        $match  = [regex]::Match(($output -join "`n"), 'RequestId:\s*"?(\d+)')
        if (-not $match.Success) {
            throw 'No request number in the output above. If it shows an error, fix that. If the request was submitted, run this step again with -RequestId and its number.'
        }
        $RequestId = [int]$match.Groups[1].Value
    }
    Write-Host "Request ID: $RequestId"
    Invoke-Certutil -resubmit "$RequestId"
    Invoke-PkiNative -Command 'certreq.exe' -Arguments '-retrieve', '-f', '-config', $config, "$RequestId", $cer, $chain

    $problems = @(Get-PkiIssuedCaProblem -Estate $Estate -Certificate (Get-PkiCertificate -Path $cer))
    if ($problems) {
        throw "Do not use this certificate. It cannot be repaired, only replaced.`n  $($problems -join "`n  ")`nFix the root's configuration, then submit a new request."
    }
    Write-Host 'Subject, lifetime and distribution points are what the estate file asks for.' -ForegroundColor Green
}

function Export-PkiRootFile {
    # Puts what has to leave the root into the transfer folder. Carrying it is a person's job.
    param([Parameter(Mandatory)][hashtable]$Estate, [string]$SignedName)
    $folder = $Estate.RootCA.Folder
    $drive  = Split-Path $Estate.Transfer.RootExport -Qualifier
    if (-not (Test-Path "$drive\")) {
        Write-Warning "$drive is not presented to this machine. Copy these out by hand: $folder\Certs and $folder\CDP."
        return
    }
    New-Item -ItemType Directory -Path $Estate.Transfer.RootExport -Force | Out-Null
    Get-PkiFile -Folder "$env:windir\System32\CertSrv\CertEnroll" -Filter '*.crt' | Copy-Item -Destination $Estate.Transfer.RootExport -Force
    Get-PkiFile -Folder "$folder\CDP" -Filter '*.crl' | Copy-Item -Destination $Estate.Transfer.RootExport -Force
    if ($SignedName) {
        New-Item -ItemType Directory -Path $Estate.Transfer.SubExport -Force | Out-Null
        foreach ($file in "$SignedName.cer", "${SignedName}chain.p7b") {
            Copy-Item -LiteralPath "$folder\Certs\$file" -Destination $Estate.Transfer.SubExport -Force
        }
        Get-ChildItem $Estate.Transfer.SubExport | Select-Object FullName, Length, LastWriteTime | Out-Host
    }
    Get-ChildItem $Estate.Transfer.RootExport | Select-Object FullName, Length, LastWriteTime | Out-Host
}

function Publish-PkiRootCrlToDirectory {
    # The root's list names only the web address, so certutil cannot work out where in the
    # directory it belongs and has to be told: the root's computer name, then the list's name.
    # No certificate points at this copy. A failure is worth knowing and not worth stopping for.
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][IO.FileInfo[]]$File)
    foreach ($item in $File) {
        try { Invoke-Certutil -dspublish -f $item.FullName $Estate.RootCA.ComputerName $item.BaseName }
        catch { Write-Warning "$($item.Name) is not in the directory: $($_.Exception.Message) Clients read it from $(Get-PkiBaseUrl -Estate $Estate), so nothing depends on this copy." }
    }
}

function Test-PkiSamePassword {
    param([securestring]$First, [securestring]$Second)
    $a = (New-Object System.Management.Automation.PSCredential 'x', $First).GetNetworkCredential().Password
    $b = (New-Object System.Management.Automation.PSCredential 'x', $Second).GetNetworkCredential().Password
    $a -ceq $b
}

function Read-PkiBackupPassword {
    # Backup-CARoleService accepts an empty password and writes an unprotected key without a
    # word. Asking twice also catches the typo that would make the backup useless.
    param([securestring]$Password)
    if ($Password) {
        if ($Password.Length -lt 16) { throw 'The backup password must be at least 16 characters.' }
        return $Password
    }
    while ($true) {
        $first = Read-Host 'Backup password, 16 characters or more' -AsSecureString
        if ($first.Length -lt 16) { Write-Host "  That is $($first.Length) characters. It has to be at least 16. Try again." -ForegroundColor Red; continue }
        $second = Read-Host 'The same password again' -AsSecureString
        if (Test-PkiSamePassword $first $second) { return $first }
        Write-Host '  The two are different. Try both again.' -ForegroundColor Red
    }
}

function Backup-PkiAuthority {
    # Three layers. The registry export is the one the CA backup itself leaves out.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][securestring]$Password)
    New-Item -ItemType Directory -Path $Folder -Force | Out-Null
    Wait-PkiAuthority
    Backup-CARoleService -Path $Folder -Password $Password -Force
    Invoke-PkiNative -Command 'reg.exe' -Arguments 'export', 'HKLM\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration', "$Folder\CertSvc-Configuration.reg", '/y'
    Get-PkiFile -Folder $Folder -Filter '*.p12' -Hint 'The backup has no key in it.' | Out-Null
    if (-not (Test-Path "$Folder\Database")) { throw "$Folder has no Database folder. The backup is not complete." }
}

#endregion

#region Certificate templates

$script:PkiTemplateAttribute = [ordered]@{
    'flags'                                = 'Integer'
    'revision'                             = 'Integer'
    'pKIDefaultKeySpec'                    = 'Integer'
    'pKIMaxIssuingDepth'                   = 'Integer'
    'pKIKeyUsage'                          = 'Bytes'
    'pKIExpirationPeriod'                  = 'Bytes'
    'pKIOverlapPeriod'                     = 'Bytes'
    'pKICriticalExtensions'                = 'Strings'
    'pKIExtendedKeyUsage'                  = 'Strings'
    'pKIDefaultCSPs'                       = 'Strings'
    'msPKI-RA-Signature'                   = 'Integer'
    'msPKI-Enrollment-Flag'                = 'Integer'
    'msPKI-Private-Key-Flag'               = 'Integer'
    'msPKI-Certificate-Name-Flag'          = 'Integer'
    'msPKI-Minimal-Key-Size'               = 'Integer'
    'msPKI-Template-Schema-Version'        = 'Integer'
    'msPKI-Template-Minor-Revision'        = 'Integer'
    'msPKI-Certificate-Application-Policy' = 'Strings'
    'msPKI-RA-Application-Policies'        = 'Strings'
    'msPKI-RA-Policies'                    = 'Strings'
    'msPKI-Certificate-Policy'             = 'Strings'
    'msPKI-Supersede-Templates'            = 'Strings'
}

# Extended rights that apply to certificate templates.
$script:PkiExtendedRight = @{
    Enroll     = [guid]'0e10c968-78fb-11d2-90d4-00c04f79dc55'
    Autoenroll = [guid]'a05b8cc2-17bc-4802-a710-e7c15ab866a2'
}

function Get-PkiServicesDN {
    param([Parameter(Mandatory)][hashtable]$Estate)
    "CN=Public Key Services,CN=Services,CN=Configuration,$($Estate.Directory.ForestRootDN)"
}

function Get-PkiDirectoryTemplate {
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][string]$TemplateName)
    Get-ADObject -LDAPFilter "(&(objectClass=pKICertificateTemplate)(cn=$TemplateName))" `
        -SearchBase "CN=Certificate Templates,$(Get-PkiServicesDN -Estate $Estate)" `
        -Properties (@('displayName', 'nTSecurityDescriptor') + @($script:PkiTemplateAttribute.Keys))
}

function Resolve-PkiAccount {
    # A SID for a name in the estate file.
    param([Parameter(Mandatory)][hashtable]$Estate, [Parameter(Mandatory)][string]$Account)
    if ($Account -match '^S-1-') { return New-Object System.Security.Principal.SecurityIdentifier $Account }
    if ($Account -notmatch '\\') { $Account = "$($Estate.Directory.NetBiosName)\$Account" }
    (New-Object System.Security.Principal.NTAccount $Account).Translate([System.Security.Principal.SecurityIdentifier])
}

function Add-PkiTemplateRight {
    # Adds permissions to a template in the directory, all in one write, so there is never one
    # with half of them. What is on it already stays, except SYSTEM. A new template gets full
    # control for SYSTEM from the directory, and automatic enrolment runs as SYSTEM: with it,
    # every computer takes itself to be allowed and asks for a certificate by itself.
    # https://learn.microsoft.com/windows/win32/adschema/c-pkicertificatetemplate
    param(
        [Parameter(Mandatory)][hashtable]$Estate,
        [Parameter(Mandatory)][string]$DistinguishedName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Grants
    )
    $descriptor = (Get-ADObject -Identity $DistinguishedName -Properties nTSecurityDescriptor).nTSecurityDescriptor
    $descriptor.PurgeAccessRules((New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'))
    foreach ($grant in $Grants) {
        $sid = Resolve-PkiAccount -Estate $Estate -Account $grant.Account
        foreach ($item in $grant.Rights) {
            if ($item -eq 'Read') {
                $rule = New-Object System.DirectoryServices.ActiveDirectoryAccessRule $sid, 'GenericRead', 'Allow'
            } else {
                $rule = New-Object System.DirectoryServices.ActiveDirectoryAccessRule $sid, 'ExtendedRight', 'Allow', $script:PkiExtendedRight[$item]
            }
            $descriptor.AddAccessRule($rule)
        }
    }
    Set-ADObject -Identity $DistinguishedName -Replace @{ nTSecurityDescriptor = $descriptor }
    foreach ($grant in $Grants) { Write-Host "  $($grant.Account): $($grant.Rights -join ', ')" }
}

function Get-PkiTemplateEnroller {
    # The accounts that can enrol for a template, as SIDs. Enrol is held through the named
    # right, through all extended rights (an empty GUID), or through full control.
    param([Parameter(Mandatory)]$TemplateObject)
    $TemplateObject.nTSecurityDescriptor.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
        "$($_.AccessControlType)" -eq 'Allow' -and ([int]$_.ActiveDirectoryRights -band 0x100) -and
        $_.ObjectType -in $script:PkiExtendedRight.Enroll, [guid]::Empty
    } | ForEach-Object { $_.IdentityReference.Value } | Select-Object -Unique
}

function ConvertTo-PkiTemplateDefinition {
    # A template as it is in the directory, reduced to the attributes worth carrying to
    # another forest. Its object identifier is left out on purpose: every forest has its own.
    param([Parameter(Mandatory)]$TemplateObject)
    $attributes = [ordered]@{}
    foreach ($name in $script:PkiTemplateAttribute.Keys) {
        $value = $TemplateObject.$name
        if ($null -eq $value -or @($value).Count -eq 0) { continue }
        $attributes[$name] = switch ($script:PkiTemplateAttribute[$name]) {
            'Integer' { [int]@($value)[0] }
            'Bytes' { [Convert]::ToBase64String([byte[]]@($value | ForEach-Object { $_ })) }
            'Strings' { , @($value | ForEach-Object { "$_" }) }
        }
    }
    [pscustomobject][ordered]@{
        SchemaVersion = 1
        Name          = "$($TemplateObject.Name)"
        DisplayName   = "$($TemplateObject.displayName)"
        Attributes    = [pscustomobject]$attributes
    }
}

function New-PkiTemplateDefinition {
    # What the console does when a template is duplicated and edited: takes a built-in template
    # as it is in this directory and applies the settings from the estate file and [P 5.1].
    # The values are from [MS-CRTD] and the CertEnroll enumerations on Microsoft Learn.
    param(
        [Parameter(Mandatory)][hashtable]$Template,
        [Parameter(Mandatory)]$BaseObject,
        [int]$Years = 1,
        [string]$KeyType = 'RSA'
    )
    $definition = ConvertTo-PkiTemplateDefinition -TemplateObject $BaseObject
    $set        = [ordered]@{}
    foreach ($property in $definition.Attributes.PSObject.Properties) { $set[$property.Name] = $property.Value }
    $span = { param([int]$Days) [Convert]::ToBase64String([BitConverter]::GetBytes([long](-$Days * [TimeSpan]::TicksPerDay))) }

    # No longer a built-in template (0x10000), and one that has been changed (0x20000).
    $set.flags    = ([int]$set.flags -band (-bnot 0x10000)) -bor 0x20000
    $set.revision = 100
    $set.'msPKI-Template-Minor-Revision' = 1
    $set.'msPKI-Template-Schema-Version' = 4
    $set.pKIExpirationPeriod = & $span (365 * $Years)
    $set.pKIOverlapPeriod    = & $span 42
    $set.'msPKI-RA-Signature' = 0
    $set.'msPKI-Minimal-Key-Size' = 2048

    # The lowest authority is Windows Server 2016 and the lowest client Windows 10. Both are
    # version 6, in bits 16 to 19 and 24 to 27. Leaving out 0x100, the legacy provider flag, is
    # what makes this a Key Storage Provider template.
    $set.'msPKI-Private-Key-Flag' = (6 -shl 24) -bor (6 -shl 16)
    if ($Template.Exportable) { $set.'msPKI-Private-Key-Flag' = $set.'msPKI-Private-Key-Flag' -bor 0x10 }
    $set.pKIDefaultCSPs = @('1,Microsoft Software Key Storage Provider')

    # Digital signature is 0x80 and key encipherment 0x20. A key itself is limited to signing
    # with 2, or not limited with 0xFFFFFF.
    $keyUsage = 0xFFFFFF
    $set.pKIKeyUsage       = [Convert]::ToBase64String([byte[]](0xA0, 0))
    $set.pKIDefaultKeySpec = 1
    if ($Template.KeyUsage -eq 'Signature') {
        $keyUsage = 2
        $set.pKIKeyUsage       = [Convert]::ToBase64String([byte[]](0x80, 0))
        $set.pKIDefaultKeySpec = 2
    }
    # ML-DSA:65 is what the issuing CA has too. It hashes the message itself, and its key has one
    # size. https://learn.microsoft.com/windows-server/identity/ad-cs/configure-ml-dsa-certificate-templates
    $algorithm = 'RSA'
    $hash      = 'SHA256'
    if ($KeyType -eq 'ML-DSA') {
        $algorithm = 'ML-DSA:65'
        $hash      = 'NoHash'
        $set.'msPKI-Minimal-Key-Size' = 15616
    }
    $set.'msPKI-RA-Application-Policies' = @("msPKI-Asymmetric-Algorithm``PZPWSTR``$algorithm``msPKI-Hash-Algorithm``PZPWSTR``$hash``msPKI-Key-Usage``DWORD``$keyUsage``")

    $set.pKIExtendedKeyUsage = @($Template.Purposes)
    $set.'msPKI-Certificate-Application-Policy' = @($Template.Purposes)

    # The name flags come from the built-in template, less the two that need a mail address
    # (0x20000000 in the subject, 0x4000000 in the alternative name). User has them for secure
    # mail, and with them nobody without an address in the directory can enrol.
    $names = [int]$set.'msPKI-Certificate-Name-Flag' -band (-bnot 0x24000000)
    if ($Template.SubjectSupplied) { $names = 1 }
    $set.'msPKI-Certificate-Name-Flag' = $names

    # Automatic enrolment 0x20, publish to the directory 0x8, manager approval 0x2.
    $enrol = 0
    if (@($Template.Rights | ForEach-Object { $_.Rights }) -contains 'Autoenroll') { $enrol = $enrol -bor 0x20 }
    if ($Template.PublishToDirectory) { $enrol = $enrol -bor 0x8 }
    if ($Template.ManagerApproval) { $enrol = $enrol -bor 0x2 }
    $set.'msPKI-Enrollment-Flag' = $enrol

    [pscustomobject][ordered]@{ SchemaVersion = 1; Name = $Template.Name; DisplayName = $Template.Name; Attributes = [pscustomobject]$set }
}

function ConvertFrom-PkiTemplateDefinition {
    # The typed attribute table New-ADObject needs, built from the JSON.
    param([Parameter(Mandatory)]$Definition)
    $table = @{}
    foreach ($property in $Definition.Attributes.PSObject.Properties) {
        $type = $script:PkiTemplateAttribute[$property.Name]
        if (-not $type) { throw "$($Definition.Name) has an attribute these scripts do not handle: $($property.Name)." }
        switch ($type) {
            'Integer' { $table[$property.Name] = [int]$property.Value }
            'Bytes' { $table[$property.Name] = [Convert]::FromBase64String($property.Value) }
            'Strings' { $table[$property.Name] = [string[]]@($property.Value) }
        }
    }
    $table
}

function Get-PkiTemplateProblem {
    # Compares a template definition with what the estate file and the build sheet say it is.
    param([Parameter(Mandatory)][hashtable]$Expected, [Parameter(Mandatory)]$Definition, [int]$MaxYears = 1, [string]$KeyType = 'RSA')

    if ($Definition.SchemaVersion -ne 1) { return "SchemaVersion is '$($Definition.SchemaVersion)'. These scripts read 1." }
    if ($Definition.Name -cne $Expected.Name) { return "The file holds '$($Definition.Name)', not $($Expected.Name)." }
    $a = $Definition.Attributes
    foreach ($name in 'flags', 'pKIExpirationPeriod', 'pKIOverlapPeriod', 'pKIKeyUsage', 'msPKI-Certificate-Name-Flag',
        'msPKI-Enrollment-Flag', 'msPKI-Private-Key-Flag', 'msPKI-Minimal-Key-Size', 'msPKI-Template-Schema-Version') {
        if ($null -eq $a.$name) { return "$name is missing. The file is not a complete export." }
    }

    # Flag values from [MS-CRTD]: enrollee supplies subject 0x1, pend all requests 0x2,
    # exportable key 0x10, no security extension 0x80000.
    $supplied = [bool]([int]$a.'msPKI-Certificate-Name-Flag' -band 0x1)
    $approval = [bool]([int]$a.'msPKI-Enrollment-Flag' -band 0x2)
    $export   = [bool]([int]$a.'msPKI-Private-Key-Flag' -band 0x10)
    if ($supplied -ne $Expected.SubjectSupplied) { "Subject supplied in the request is $supplied. The estate file says $($Expected.SubjectSupplied)." }
    if ($approval -ne $Expected.ManagerApproval) { "Manager approval is $approval. The estate file says $($Expected.ManagerApproval)." }
    if ($export -ne $Expected.Exportable) { "Private key export is $export. The estate file says $($Expected.Exportable)." }

    $serverAuth = '1.3.6.1.5.5.7.3.1'
    $policies   = @(@($a.'msPKI-Certificate-Application-Policy') + @($a.pKIExtendedKeyUsage) | Where-Object { $_ } | Select-Object -Unique)
    if ($supplied -and (-not $policies -or @($policies | Where-Object { $_ -ne $serverAuth }))) {
        "The requester names the subject, and the purposes are not server authentication alone ($($policies -join ', ')). That combination lets a requester become anyone."
    }
    $different = @(Compare-Object -ReferenceObject @($Expected.Purposes) -DifferenceObject @($policies) | ForEach-Object { $_.InputObject })
    if ($different) { "The purposes are $($policies -join ', '). The estate file says $($Expected.Purposes -join ', ')." }
    if (-not $supplied -and ([int]$a.'msPKI-Enrollment-Flag' -band 0x80000)) {
        'The security identifier extension is switched off. Certificates from this template would not map to an account.'
    }
    $mlDsa = "$($a.'msPKI-RA-Application-Policies')" -match '`ML-DSA:\d+`'
    if ($mlDsa -ne ($KeyType -eq 'ML-DSA')) { "Its keys are $(if ($mlDsa) { 'ML-DSA' } else { 'not ML-DSA' }), and Crypto.KeyType is $KeyType." }
    if ([int]$a.'msPKI-Minimal-Key-Size' -lt 2048) { "The minimum key size is $($a.'msPKI-Minimal-Key-Size')." }

    # A validity period is a negative count of 100 nanosecond intervals. The console writes a
    # year as 365 days.
    $days = -[BitConverter]::ToInt64([Convert]::FromBase64String($a.pKIExpirationPeriod), 0) / [TimeSpan]::TicksPerDay
    if ($days -le 0 -or $days -gt 366 * $MaxYears) { "Validity is $([math]::Round($days)) days. The issuing CA will not sign for more than $MaxYears year(s)." }
}

#endregion
