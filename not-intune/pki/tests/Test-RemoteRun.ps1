<#
.SYNOPSIS
    Runs the machine side of the Azure rollout for real: a key, a package, and one script as
    SYSTEM and as the local administrator whose password changes every time.

.DESCRIPTION
    Makes a local administrator, scheduled tasks and a folder in ProgramData, and removes them.
    For a machine that is thrown away afterwards, such as a GitHub runner. The other tests use
    stand-ins for these parts of Windows, and a stand-in cannot refuse a password.
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [switch]$Disposable,
    [ValidateSet('RSA', 'ML-DSA')][string]$KeyType = 'RSA'
)

$ErrorActionPreference = 'Stop'
if (-not $Disposable) { throw 'This changes the machine. Run it with -Disposable on one that is thrown away afterwards.' }
$package = Split-Path -Parent $PSScriptRoot
$remote  = Get-Content -LiteralPath (Join-Path $package 'azure/Invoke-PkiRemote.ps1') -Raw
$user    = 'pkitestadmin'
$script:failures = 0

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { Write-Host "  ok    $Name" } else { $script:failures++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}

function Send-Request {
    # The way Run Command does it: one script file with the request inside, one reply.
    param([hashtable]$Request)
    $json = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Request | ConvertTo-Json -Depth 5 -Compress)))
    $file = Join-Path $env:TEMP "pki-$([guid]::NewGuid().ToString('N')).ps1"
    Set-Content -LiteralPath $file -Value $remote.Replace('@@REQUEST@@', $json) -Encoding UTF8
    # Run Command works as SYSTEM.
    $task = "pki-send-$([guid]::NewGuid().ToString('N'))"
    $run  = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/d /c `"powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`" > `"$file.out`" 2>&1`""
    Register-ScheduledTask -TaskName $task -Action $run -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest) | Out-Null
    try {
        Start-ScheduledTask -TaskName $task
        do { Start-Sleep -Seconds 1 } while ("$((Get-ScheduledTask -TaskName $task).State)" -eq 'Running' -or -not (Test-Path -LiteralPath "$file.out") -or -not (Get-Item -LiteralPath "$file.out").Length)
        $output = Get-Content -LiteralPath "$file.out"
    } finally {
        Unregister-ScheduledTask -TaskName $task -Confirm:$false
        Remove-Item -LiteralPath $file, "$file.out" -Force -ErrorAction SilentlyContinue
    }
    $line = @($output | Where-Object { "$_".StartsWith('PKI-REPLY:') })
    if (-not $line) { throw "No reply: $output" }
    $line[-1].Substring(10) | ConvertFrom-Json
}

Write-Host "$((Get-CimInstance Win32_OperatingSystem).Caption), PowerShell $($PSVersionTable.PSVersion)"
$reply = Send-Request @{ Action = 'Key' }
Assert-That 'makes a key' ($reply.Ok -and $reply.Modulus) $reply.Error

# A kit with one small script that says who it runs as.
$source = Join-Path $env:TEMP 'pki-kit'
New-Item -ItemType Directory -Path $source -Force | Out-Null
Set-Content -LiteralPath (Join-Path $source 'Say.ps1') -Encoding UTF8 -Value @'
param([switch]$Force)
$me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
[pscustomobject]@{ Check = 'who'; Result = 'Look'; Detail = "$($me.Identity.Name) $($me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) $Force" }
'@
$zip = Join-Path $env:TEMP 'pki-kit.zip'
Compress-Archive -Path (Join-Path $source '*') -DestinationPath $zip -Force
$reply = Send-Request @{ Action = 'Receive'; Id = 'test'; Index = 0; Count = 1; Target = 'Kit'; Sha256 = (Get-FileHash $zip).Hash; Data = [Convert]::ToBase64String([IO.File]::ReadAllBytes($zip)) }
Assert-That 'takes a package' ([bool]$reply.Ok) $reply.Error

# The first account of an Azure machine is the built-in administrator under another name. On a
# GitHub runner that is the account this runs as.
$builtIn = @(Get-LocalUser | Where-Object { "$($_.SID)" -like '*-500' })[0]
Write-Host "  The built-in administrator is $($builtIn.Name), enabled: $($builtIn.Enabled). This runs as $env:USERNAME."

foreach ($case in @(@('System', 'SYSTEM'), @('LocalAdmin', $user), @('LocalAdmin', $user), @('LocalAdmin', $builtIn.Name), @('LocalAdmin', $builtIn.Name))) {
    $as, $name = $case
    $expected = $name
    if ($as -eq 'LocalAdmin') { $expected = 'pkirun' }
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Say.ps1'; Arguments = @{ Force = $true }; RunAs = $as; UserName = $name; Minutes = 5 }
    $who   = "$(@($reply.Output)[0].Detail)"
    Assert-That "runs as $as ($name), elevated" ($reply.Ok -and $who -like "*\$expected True True" -and -not $reply.Note) "$who $($reply.Error) $($reply.Tail)"
}

Write-Host 'A password that is checked'
$key = Send-Request @{ Action = 'Key' }
$rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
$rsa.FromXmlString("<RSAKeyValue><Modulus>$($key.Modulus)</Modulus><Exponent>$($key.Exponent)</Exponent></RSAKeyValue>")
$known = 'Lab-Only-Password-1'
# Stands for the account a machine was built with. The scripts did not need it so far.
Assert-That 'the scripts made no account but their own' (-not (Get-LocalUser -Name 'pkitestadmin' -ErrorAction SilentlyContinue))
New-LocalUser -Name 'pkitestadmin' -Password (New-Object System.Net.NetworkCredential '', $known).SecurePassword | Out-Null
Add-LocalGroupMember -SID 'S-1-5-32-544' -Member 'pkitestadmin'
foreach ($case in @($known, $true), @('Lab-Only-Password-2', $false)) {
    $reply = Send-Request @{ Action = 'CheckUser'; UserName = "$env:COMPUTERNAME\pkitestadmin"; Password = [Convert]::ToBase64String($rsa.Encrypt([Text.Encoding]::UTF8.GetBytes($case[0]), $true)) }
    Assert-That "is $(if ($case[1]) { 'accepted' } else { 'refused as wrong' })" ($reply.Ok -and $reply.Valid -eq $case[1] -and ($case[1] -or $reply.Code -eq 1326)) "$($reply.Error) $($reply.Code) $($reply.Message)"
}

Write-Host 'An account that is refused'
Disable-LocalUser -Name 'pkirun'
$reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Say.ps1'; Arguments = @{ Force = $true }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 5 }
Assert-That 'is replaced by another, and that is said' ($reply.Ok -and "$(@($reply.Output)[0].Detail)" -like '*\pkitestadmin True True' -and $reply.Note) "$(@($reply.Output)[0].Detail) $($reply.Error)"
Write-Host "        $($reply.Note)"
Enable-LocalUser -Name 'pkirun'

Write-Host 'A real root certificate authority'
$drive = 'D:'
if (-not (Test-Path 'D:\')) { $drive = 'C:' }
$text = Get-Content -LiteralPath (Join-Path $package 'PkiEstate.psd1') -Raw
$text = $text.Replace("ComputerName    = 'ROOTCA'", "ComputerName    = '$env:COMPUTERNAME'").Replace("'D:\RootCA'", "'$drive\RootCA'").Replace("'E:\", "'$drive\PkiTransfer\")
if ($KeyType -eq 'ML-DSA') { $text = $text.Replace("KeyType   = 'RSA'", "KeyType   = 'ML-DSA'").Replace("'Enroll', 'Autoenroll'", "'Enroll'").Replace("'SignatureAndEncryption'", "'Signature'") }
Get-ChildItem -Path $source | Remove-Item -Force
Copy-Item -Path (Join-Path $package '*.ps1') -Destination $source
Set-Content -LiteralPath (Join-Path $source 'PkiEstate.psd1') -Value $text -Encoding UTF8
Compress-Archive -Path (Join-Path $source '*') -DestinationPath $zip -Force
$reply = Send-Request @{ Action = 'Receive'; Id = 'root'; Index = 0; Count = 1; Target = 'Kit'; Sha256 = (Get-FileHash $zip).Hash; Data = [Convert]::ToBase64String([IO.File]::ReadAllBytes($zip)) }
Assert-That 'takes the real kit' ([bool]$reply.Ok) $reply.Error
$reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Invoke-PkiRoot.ps1'; Arguments = @{ Force = $true }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 30 }
if ($KeyType -eq 'ML-DSA' -and [Environment]::OSVersion.Version.Build -lt 26100) {
    Assert-That 'a server that cannot do ML-DSA is refused before anything is installed' (-not $reply.Ok -and $reply.Error -match 'KB5087539' -and -not (Get-Service certsvc -ErrorAction SilentlyContinue)) $reply.Error
    if ($script:failures) { exit 1 }
    exit 0
}
Assert-That '[P 2.1] builds the root' ([bool]$reply.Ok) "$($reply.Error)`n$($reply.Tail)"
if ($reply.Ok) {
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Test-PkiEstate.ps1'; Arguments = @{ Phase = 'Root' }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 15 }
    foreach ($item in $reply.Output) { Write-Host "        $($item.Result)  $($item.Check): $($item.Detail)" }
    Assert-That "and it passes its own $($reply.Total) checks" ($reply.Ok -and $reply.Total -gt 5 -and -not $reply.Output) "$($reply.Error)`n$($reply.Tail)"
    Stop-Service certsvc
    $null = & certutil.exe -pingadmin
    Assert-That 'a stopped authority does not answer' ($LASTEXITCODE -ne 0)
    $export = (Import-PowerShellDataFile -LiteralPath (Join-Path $source 'PkiEstate.psd1')).Transfer.RootExport
    Remove-Item -Path (Join-Path $export '*') -Force
    $serial = (Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -like '*Root CA*' }).SerialNumber
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Invoke-PkiRoot.ps1'; Arguments = @{ Force = $true }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 30 }
    Assert-That 'a root that was not finished is finished, not replaced' ($reply.Ok -and @(Get-ChildItem $export).Count -eq 2 -and (Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -like '*Root CA*' }).SerialNumber -eq $serial) "$($reply.Error)`n$($reply.Tail)"
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Invoke-PkiRoot.ps1'; Arguments = @{ Force = $true }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 30 }
    Assert-That 'and a finished one is left alone' (-not $reply.Ok -and $reply.Error -like '*already runs a CA*') $reply.Error

    # What it says when certificate services cannot start.
    Stop-Service certsvc
    Set-Service certsvc -StartupType Disabled
    $said = & powershell.exe -NoProfile -Command ". '$(Join-Path $package 'PkiCommon.ps1')'; try { Wait-PkiAuthority -Minutes 0 } catch { `$_.Exception.Message }"
    Set-Service certsvc -StartupType Automatic
    Assert-That 'an authority that cannot start is reported with the reason' ("$said" -match 'exit code' -and "$said" -match 'did not answer') "$said"
    Write-Host "        $($said -join "`n        ")"
    Start-Service certsvc

    Write-Host 'The same on a machine that reaches nothing, as the root in Azure'
    # Names go to an address nobody answers on, and the services that would look for a directory
    # or a revocation list cannot get out.
    $cards = @(Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses })
    foreach ($program in 'certsrv.exe', 'lsass.exe', 'certutil.exe') { New-NetFirewallRule -DisplayName "pki-cut $program" -Direction Outbound -Action Block -Program "$env:windir\System32\$program" | Out-Null }
    foreach ($card in $cards) { Set-DnsClientServerAddress -InterfaceIndex $card.InterfaceIndex -ServerAddresses '10.255.255.1' }
    Clear-DnsClientCache
    try {
        foreach ($round in 1..3) {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $said  = ''
            try { Restart-Service certsvc -WarningAction SilentlyContinue } catch { $said = $_.Exception.Message }
            $restarted = $clock.Elapsed.TotalSeconds
            $null = & certutil.exe -pingadmin
            Write-Host ("        plain restart {0}: {1:n0} s, answers at once: {2}. {3}" -f $round, $restarted, ($LASTEXITCODE -eq 0), $said)
        }
        Remove-Item -Path (Join-Path $export '*') -Force
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Invoke-PkiRoot.ps1'; Arguments = @{ Force = $true }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 45 }
        Assert-That 'the root is finished there too' ($reply.Ok -and @(Get-ChildItem $export).Count -eq 2) "$($reply.Error)`n$($reply.Tail)"
        Write-Host "        in $([int]$clock.Elapsed.TotalSeconds) seconds"
    } finally {
        foreach ($card in $cards) { Set-DnsClientServerAddress -InterfaceIndex $card.InterfaceIndex -ServerAddresses $card.ServerAddresses }
        Get-NetFirewallRule -DisplayName 'pki-cut *' | Remove-NetFirewallRule
    }
    Stop-Service certsvc

    # A request like the one the issuing CA makes. That CA itself needs a domain.
    $estate = Import-PowerShellDataFile -LiteralPath (Join-Path $source 'PkiEstate.psd1')
    $folder = Join-Path $estate.RootCA.Folder 'CSR'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $inf = Join-Path $env:TEMP 'pki-sub.inf'
    $algorithm = "KeyLength = $($estate.Crypto.KeyLength)`r`nHashAlgorithm = $($estate.Crypto.Hash)"
    if ($KeyType -eq 'ML-DSA') { $algorithm = "KeyAlgorithm = `"ML-DSA:65`"`r`nHashAlgorithm = NoHash" }
    Set-Content -LiteralPath $inf -Encoding ASCII -Value @"
[Version]
Signature = "`$Windows NT`$"
[NewRequest]
Subject = "CN=$($estate.IssuingCA.CommonName)"
$algorithm
ProviderName = "Microsoft Software Key Storage Provider"
MachineKeySet = TRUE
KeyUsage = 0x86
RequestType = PKCS10
[Extensions]
2.5.29.19 = "{text}ca=1"
Critical = 2.5.29.19
"@
    & certreq.exe -new -q -f $inf (Join-Path $folder "$($estate.IssuingCA.ComputerName).req") | Out-Null
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Invoke-PkiIssuing.ps1'; Arguments = @{ Step = 'Sign'; Force = $true }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 15 }
    Assert-That '[P 4.1] signs the request of an issuing CA' ($reply.Ok -and (Test-Path (Join-Path $estate.Transfer.SubExport "$($estate.IssuingCA.ComputerName).cer"))) "$($reply.Error)`n$($reply.Tail)"

    $issued = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (Join-Path $estate.Transfer.SubExport "$($estate.IssuingCA.ComputerName).cer")
    $chain  = New-Object System.Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode = 'NoCheck'
    Assert-That 'Windows accepts the chain from that certificate to the root' ($chain.Build($issued)) "$($chain.ChainStatus.StatusInformation)"
    Write-Host "        key $($issued.PublicKey.Oid.Value), signed with $($issued.SignatureAlgorithm.Value)"

    $key = Send-Request @{ Action = 'Key' }
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    $rsa.FromXmlString("<RSAKeyValue><Modulus>$($key.Modulus)</Modulus><Exponent>$($key.Exponent)</Exponent></RSAKeyValue>")
    $sealed = [Convert]::ToBase64String($rsa.Encrypt([Text.Encoding]::UTF8.GetBytes('Lab-Only-Backup-Password-1'), $true))
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Invoke-PkiOperations.ps1'; Arguments = @{ Step = 'BackupRoot' }; RunAs = 'LocalAdmin'; UserName = 'pkitestadmin'; Minutes = 15; BackupPassword = $sealed }
    Assert-That '[P 6.1] backs up the root with its key' ($reply.Ok -and @(Get-ChildItem -Path "$drive\" -Include '*.p12' -Recurse -ErrorAction SilentlyContinue).Count -gt 0) "$($reply.Error)`n$($reply.Tail)"
}
Get-ChildItem (Join-Path $env:ProgramData 'VCIO-PKI/Logs') -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 2 | ForEach-Object { Write-Host "    --- $($_.Name)"; Get-Content $_.FullName | Select-Object -Last 25 | ForEach-Object { Write-Host "    | $_" } }

if ($script:failures) {
    Write-Host 'Which part is refused'
    Add-Type -Namespace Lab -Name Native -MemberDefinition '[DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)] public static extern bool LogonUser(string u, string d, string p, int t, int v, out System.IntPtr h);'
    foreach ($secret in 'Simple-Pass-2026-Aa1', ([Convert]::ToBase64String((1..24 | ForEach-Object { [byte]($_ * 9) })) + 'aA1!')) {
        $secure = New-Object System.Security.SecureString
        foreach ($character in $secret.ToCharArray()) { $secure.AppendChar($character) }
        Set-LocalUser -Name $user -Password $secure
        foreach ($type in 2, 3, 4) {
            $handle = [IntPtr]::Zero
            $ok = [Lab.Native]::LogonUser($user, $env:COMPUTERNAME, $secret, $type, 0, [ref]$handle)
            Write-Host "    length $($secret.Length), logon type ${type}: $ok $(if (-not $ok) { [Runtime.InteropServices.Marshal]::GetLastWin32Error() })"
        }
        foreach ($name in "$env:COMPUTERNAME\$user", $user, ".\$user") {
            $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit'
            try { Register-ScheduledTask -TaskName 'pki-try' -Action $action -User $name -Password $secret -RunLevel Highest -Force | Out-Null; $said = 'accepted' } catch { $said = $_.Exception.Message.Trim() }
            Write-Host "    length $($secret.Length), task as ${name}: $said"
        }
    }
    Unregister-ScheduledTask -TaskName 'pki-try' -Confirm:$false -ErrorAction SilentlyContinue
}

Write-Host 'Permissions on an object in a real directory'
# A small directory server of its own, which needs no domain and no restart. Its ports are below
# 49152: from there up Windows gives them out to its own services, and one was sometimes taken.
try {
    Install-WindowsFeature -Name ADLDS, RSAT-AD-PowerShell -WarningAction SilentlyContinue | Out-Null
    $answer = Join-Path $env:TEMP 'pki-directory.txt'
    @('[ADAMInstall]', 'InstallType=Unique', 'InstanceName=PkiTest', 'LocalLDAPPortToListenOn=10389', 'LocalSSLPortToListenOn=10636', 'NewApplicationPartitionToCreate="CN=Lab,DC=pki,DC=test"') | Set-Content $answer -Encoding ASCII
    $setup = Start-Process -FilePath "$env:windir\ADAM\adaminstall.exe" -ArgumentList '/quiet', "/answer:$answer" -Wait -PassThru
    # Right after the directory is made, this service does not always start the first time.
    $until = (Get-Date).AddMinutes(4)
    while ($true) {
        try { Start-Service -Name ADWS -ErrorAction Stop; break }
        catch { if ((Get-Date) -gt $until) { throw "$($_.Exception.Message) The directory setup ended with $($setup.ExitCode)." }; Start-Sleep -Seconds 10 }
    }
    & {
        . (Join-Path $package 'PkiCommon.ps1')
        Import-Module ActiveDirectory -WarningAction SilentlyContinue
        $PSDefaultParameterValues = @{ '*-AD*:Server' = 'localhost:10389' }
        $until = (Get-Date).AddMinutes(3)
        while ($true) { try { Get-ADObject -Identity 'CN=Lab,DC=pki,DC=test' | Out-Null; break } catch { if ((Get-Date) -gt $until) { throw "The directory did not answer (setup ended with $($setup.ExitCode)). $($_.Exception.Message)" }; Start-Sleep 5 } }
        New-ADObject -Name 'Template' -Type container -Path 'CN=Lab,DC=pki,DC=test'
        $dn     = 'CN=Template,CN=Lab,DC=pki,DC=test'
        # A real domain puts SYSTEM on a new template by itself. This small directory does not.
        $system = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'
        $start  = (Get-ADObject -Identity $dn -Properties nTSecurityDescriptor).nTSecurityDescriptor
        $start.AddAccessRule((New-Object System.DirectoryServices.ActiveDirectoryAccessRule $system, 'GenericAll', 'Allow'))
        Set-ADObject -Identity $dn -Replace @{ nTSecurityDescriptor = $start }
        Assert-That 'SYSTEM can enrol before' ('S-1-5-18' -in @(Get-PkiTemplateEnroller -TemplateObject (Get-ADObject -Identity $dn -Properties nTSecurityDescriptor)))
        $before = @((Get-ADObject -Identity $dn -Properties nTSecurityDescriptor).nTSecurityDescriptor.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])).Count
        Add-PkiTemplateRight -Estate @{} -DistinguishedName $dn -Grants @{ Account = 'S-1-5-9'; Rights = @('Read', 'Enroll', 'Autoenroll') }, @{ Account = 'S-1-5-32-546'; Rights = @('Read') }
        $object = Get-ADObject -Identity $dn -Properties nTSecurityDescriptor
        $rules  = @($object.nTSecurityDescriptor.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        $rules | ForEach-Object { Write-Host "    $($_.IdentityReference) $($_.ActiveDirectoryRights) $($_.ObjectType)" }
        Assert-That 'the permissions are written and read back' ('S-1-5-9' -in @(Get-PkiTemplateEnroller -TemplateObject $object))
        Assert-That 'reading alone does not let anyone enrol' ('S-1-5-32-546' -notin @(Get-PkiTemplateEnroller -TemplateObject $object))
        Assert-That 'SYSTEM cannot any more, so no computer enrols by itself' ('S-1-5-18' -notin @(Get-PkiTemplateEnroller -TemplateObject $object))
        Assert-That 'and everything else that was there stays' ($rules.Count -ge $before + 3) "$before before, $($rules.Count) after"
    }
} catch {
    Assert-That 'the permissions test ran' $false $_.Exception.Message
    # The error only says that the service did not start. These say why.
    $since = (Get-Date).AddMinutes(-12)
    Get-Content -Path "$env:windir\debug\adamsetup.log" -Tail 25 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    | $_" }
    foreach ($log in 'System', 'Active Directory Web Services') {
        Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2, 3; StartTime = $since } -MaxEvents 15 -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "    $log $($_.TimeCreated.ToString('HH:mm:ss')) event $($_.Id): $(("$($_.Message)" -split '\r?\n')[0..3] -join ' ')" }
    }
}

$null = Send-Request @{ Action = 'Cleanup' }
Remove-LocalUser -Name 'pkitestadmin' -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $env:ProgramData 'VCIO-PKI'), $source, $zip -Recurse -Force -ErrorAction SilentlyContinue
if ($script:failures) { Write-Host "$script:failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'The machine side passed on real Windows.' -ForegroundColor Green
exit 0
