<#
.SYNOPSIS
    The part of the Azure rollout that runs inside a VM. Deploy-PkiAzure.ps1 sends it through
    Run Command. It is not run by hand.

.DESCRIPTION
    Each call carries one request and gives back one reply.

      Key         Makes a key pair for this run and returns the public half. Passwords are
                  sent encrypted to it, so they are in no command line, log or Azure record.
      Prepare     Drive letters, data disk, Windows features.
      Promote     First domain controller of a test forest.
      ForestReady Waits for the new directory, creates the folder for the groups.
      Join        Domain join. The caller restarts the machine.
      Receive     One piece of a file package. The last piece checks the hash and unpacks.
      Send        One piece of a file package made from files on this machine.
      Run         One of the PKI scripts, as SYSTEM, as the local administrator or as the
                  domain account, elevated, through a scheduled task that is removed after.
      Cleanup     Removes the key and the working files.

    Azure keeps the last 4096 bytes of output, so the reply is one short line and everything
    else goes to a file on the VM.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$base    = Join-Path $env:ProgramData 'VCIO-PKI'
$work    = Join-Path $base 'Work'
$kit     = Join-Path $base 'Kit'
$keyFile = Join-Path $work 'run.key'

function New-SafeFolder {
    # Administrators and SYSTEM only. Scripts that run as an Enterprise Admin are read from
    # here, and ProgramData lets any user add files to a folder made the ordinary way.
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { return }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    & icacls.exe (Convert-Path -LiteralPath $Path) /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "The permissions on $Path could not be set." }
}

function Unprotect-Text {
    param([string]$Value)
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString([IO.File]::ReadAllText((Convert-Path -LiteralPath $keyFile)))
        [Text.Encoding]::UTF8.GetString($rsa.Decrypt([Convert]::FromBase64String($Value), $true))
    } finally { $rsa.Dispose() }
}

function ConvertTo-Secure {
    param([string]$Text)
    $secure = New-Object System.Security.SecureString
    foreach ($character in $Text.ToCharArray()) { $secure.AppendChar($character) }
    $secure
}

function Get-RandomPassword {
    $bytes  = New-Object byte[] 24
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    # The ending keeps any complexity rule satisfied.
    [Convert]::ToBase64String($bytes) + 'aA1!'
}

function Write-Reply {
    param([hashtable]$Reply)
    while ($true) {
        $json = $Reply | ConvertTo-Json -Depth 4 -Compress
        # Plain ASCII, so the length in characters is the length in bytes.
        $json = [regex]::Replace($json, '[^\x20-\x7E]', { param($m) '\u{0:x4}' -f [int]$m.Value[0] })
        if ($json.Length -le 3900) { break }
        if ($Reply.Tail) { $Reply.Tail = $Reply.Tail.Substring([math]::Ceiling($Reply.Tail.Length / 2)) }
        elseif (@($Reply.Output).Count -gt 1) { $Reply.Output = @($Reply.Output | Select-Object -SkipLast 1); $Reply.Cut = $true }
        elseif ($Reply.Error.Length -gt 1000) { $Reply.Error = $Reply.Error.Substring(0, 1000) }
        else { $Reply.Output = @(); $Reply.Cut = $true; $Reply.Data = $null }
    }
    "PKI-REPLY:$json"
}

#region What each request does

function Invoke-KeyRequest {
    New-SafeFolder $base
    New-SafeFolder $work
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider 2048
    try {
        $rsa.PersistKeyInCsp = $false
        Set-Content -Path $keyFile -Value $rsa.ToXmlString($true) -Encoding ASCII
        $public = $rsa.ExportParameters($false)
    } finally { $rsa.Dispose() }
    @{
        Modulus  = [Convert]::ToBase64String($public.Modulus)
        Exponent = [Convert]::ToBase64String($public.Exponent)
        UtcNow   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        Name     = $env:COMPUTERNAME
    }
}

function Invoke-PrepareRequest {
    # The data disk takes the letters the estate file uses. The first letter gets the space,
    # any other is a small partition for files on their way in or out.
    $letters = @($request.Letters)
    foreach ($volume in Get-CimInstance -ClassName Win32_Volume | Where-Object { $_.DriveLetter -and $letters -contains $_.DriveLetter.Substring(0, 1) }) {
        if ($volume.DriveType -eq 5) { Set-CimInstance -InputObject $volume -Property @{ DriveLetter = 'Z:' } | Out-Null }
        elseif ($volume.Label -eq 'Temporary Storage') { throw "$($volume.DriveLetter) is the temporary disk of this VM size, which Azure can empty at any time. Choose a size without one." }
    }
    $missing = @($letters | Where-Object { -not (Get-Volume -DriveLetter $_ -ErrorAction SilentlyContinue) })
    if ($missing) {
        $disk = @(Get-Disk | Where-Object { $_.PartitionStyle -eq 'RAW' })
        if ($disk.Count -ne 1) { throw "Expected one empty data disk and found $($disk.Count)." }
        Initialize-Disk -Number $disk[0].Number -PartitionStyle GPT
        foreach ($letter in @($letters | Select-Object -Skip 1) + $letters[0]) {
            $size = @{ Size = 4GB }
            if ($letter -eq $letters[0]) { $size = @{ UseMaximumSize = $true } }
            New-Partition -DiskNumber $disk[0].Number -DriveLetter $letter @size | Out-Null
            Format-Volume -DriveLetter $letter -FileSystem NTFS -NewFileSystemLabel "PKI-$letter" -Confirm:$false | Out-Null
        }
    }
    if ($request.Features) { Install-WindowsFeature -Name @($request.Features) | Out-Null }
    @{}
}

function Invoke-PromoteRequest {
    # 4 and 5 are domain controllers.
    if ((Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole -ge 4) { return @{ Already = $true } }
    Install-WindowsFeature -Name AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
    Install-ADDSForest -DomainName $request.Domain -DomainNetbiosName $request.NetBiosName -InstallDns `
        -SafeModeAdministratorPassword (ConvertTo-Secure (Unprotect-Text $request.Password)) `
        -NoRebootOnCompletion -Force -WarningAction SilentlyContinue | Out-Null
    @{}
}

function Invoke-ForestReadyRequest {
    Import-Module ActiveDirectory
    $until = (Get-Date).AddMinutes(20)
    while ($true) {
        try {
            $domain = Get-ADDomain -Server localhost
            if (Get-SmbShare -Name SYSVOL -ErrorAction SilentlyContinue) { break }
        } catch { $lastError = $_.Exception.Message }
        if ((Get-Date) -gt $until) { throw "The new domain did not come up in 20 minutes. $lastError" }
        Start-Sleep -Seconds 15
    }
    # Names outside the test domain go to Azure's own DNS.
    Add-DnsServerForwarder -IPAddress '168.63.129.16' -ErrorAction SilentlyContinue | Out-Null
    # Create each missing level of the folder for the groups, from the domain down.
    $levels = @($request.GroupPath -split ',' | Where-Object { $_ -like 'OU=*' })
    $parent = $domain.DistinguishedName
    for ($i = $levels.Count - 1; $i -ge 0; $i--) {
        if (-not (Get-ADObject -LDAPFilter "($($levels[$i]))" -SearchBase $parent -SearchScope OneLevel)) {
            New-ADOrganizationalUnit -Name ($levels[$i].Substring(3)) -Path $parent
        }
        $parent = "$($levels[$i]),$parent"
    }
    @{}
}

function Invoke-ReachRequest {
    # Finds the domain controllers through DNS and tries the ports the build needs on them.
    # 9389 is the web service the Active Directory cmdlets use. Stops at the first good one.
    $asked = @(Get-DnsClientServerAddress -AddressFamily IPv4 | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ } | Select-Object -Unique)
    $until = (Get-Date).AddMinutes(3)
    do {
        $names = @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$($request.Domain)" -Type SRV -ErrorAction SilentlyContinue | ForEach-Object { $_.NameTarget } | Where-Object { $_ } | Select-Object -Unique)
        if ($names) { break }
        Start-Sleep -Seconds 15
    } while ((Get-Date) -lt $until)
    $closed = New-Object System.Collections.Generic.List[string]
    $good   = ''
    foreach ($name in $names | Select-Object -First 5) {
        $shut = @(foreach ($port in 389, 88, 135, 445, 9389) { if (-not (Test-NetConnection -ComputerName $name -Port $port -InformationLevel Quiet -WarningAction SilentlyContinue)) { $port } })
        if (-not $shut) { $good = $name; break }
        $closed.Add("$name does not answer on TCP $($shut -join ', ').")
    }
    @{ Dns = $asked; Servers = $names; Good = $good; Closed = $closed.ToArray() }
}

function Invoke-JoinRequest {
    if ((Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain) { return @{ Already = $true } }
    $until = (Get-Date).AddMinutes(10)
    while (-not (Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$($request.Domain)" -Type SRV -ErrorAction SilentlyContinue)) {
        if ((Get-Date) -gt $until) { throw "This machine cannot find a domain controller for $($request.Domain). Check the DNS servers of its network." }
        Start-Sleep -Seconds 15
    }
    $join = @{
        DomainName = $request.Domain
        Credential = New-Object System.Management.Automation.PSCredential $request.UserName, (ConvertTo-Secure (Unprotect-Text $request.Password))
    }
    if ($request.OU) { $join.OUPath = $request.OU }
    Add-Computer @join -Force -WarningAction SilentlyContinue | Out-Null
    @{}
}

function Invoke-CheckUserRequest {
    # Whether a domain account and its password are right, before anything depends on them.
    if (-not ('Pki.Logon' -as [type])) {
        Add-Type -Namespace Pki -Name Logon -MemberDefinition '[DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool LogonUser(string user, string domain, string password, int type, int provider, out System.IntPtr token); [DllImport("kernel32.dll")] public static extern bool CloseHandle(System.IntPtr token);'
    }
    $domain, $user = "$($request.UserName)" -split '\\', 2
    if (-not $user) { $domain = $null; $user = "$($request.UserName)" }
    $token = [IntPtr]::Zero
    # 3 is a network logon. It needs no right on this machine.
    $valid = [Pki.Logon]::LogonUser($user, $domain, (Unprotect-Text $request.Password), 3, 0, [ref]$token)
    $code  = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if ($valid) { [void][Pki.Logon]::CloseHandle($token); return @{ Valid = $true } }
    @{ Valid = $false; Code = $code; Message = (New-Object ComponentModel.Win32Exception $code).Message }
}

function Get-PackageHash {
    param([string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Invoke-ReceiveRequest {
    New-SafeFolder $base
    New-SafeFolder $work
    $folder = Join-Path $work "in-$($request.Id)"
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $folder = Convert-Path -LiteralPath $folder
    [IO.File]::WriteAllBytes((Join-Path $folder ('{0:d4}.part' -f [int]$request.Index)), [Convert]::FromBase64String($request.Data))
    if ([int]$request.Index -lt [int]$request.Count - 1) { return @{} }

    $package = Join-Path $folder 'package.zip'
    $stream  = [IO.File]::Create($package)
    try {
        for ($i = 0; $i -lt [int]$request.Count; $i++) {
            $bytes = [IO.File]::ReadAllBytes((Join-Path $folder ('{0:d4}.part' -f $i)))
            $stream.Write($bytes, 0, $bytes.Length)
        }
    } finally { $stream.Dispose() }
    if ((Get-PackageHash $package) -ne $request.Sha256) { throw 'The package that arrived is not the package that was sent.' }
    $target = $request.Target
    if ($target -eq 'Kit') {
        $target = $kit
        if (Test-Path -LiteralPath $kit) { Remove-Item -LiteralPath $kit -Recurse -Force }
        New-SafeFolder $kit
    }
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    Expand-Archive -LiteralPath $package -DestinationPath $target -Force
    Remove-Item -LiteralPath $folder -Recurse -Force
    @{ Files = @(Get-ChildItem -Path $target -File | ForEach-Object { $_.Name } | Select-Object -First 20) }
}

function Invoke-SendRequest {
    # The first call makes the package, so every piece comes from the same bytes.
    $package = Join-Path $work "out-$($request.Id).zip"
    if ([int]$request.Index -eq 0) {
        New-SafeFolder $base
        New-SafeFolder $work
        $files = @(foreach ($pattern in $request.Path) {
                $found = @(Get-ChildItem -Path $pattern -File -ErrorAction SilentlyContinue)
                if (-not $found) { throw "There is nothing at $pattern on $env:COMPUTERNAME." }
                $found
            })
        Compress-Archive -LiteralPath @($files | ForEach-Object { $_.FullName }) -DestinationPath $package -Force
    }
    $bytes = [IO.File]::ReadAllBytes((Convert-Path -LiteralPath $package))
    # 2700 bytes are 3600 characters, which leaves room for the rest of the reply.
    $size  = 2700
    $count = [int][math]::Ceiling($bytes.Length / $size)
    $start = [int]$request.Index * $size
    $piece = [Convert]::ToBase64String($bytes, $start, [math]::Min($size, $bytes.Length - $start))
    $reply = @{ Count = $count; Data = $piece; Sha256 = Get-PackageHash $package }
    if ([int]$request.Index -eq $count - 1) { Remove-Item -LiteralPath $package -Force }
    $reply
}

function Get-LogonRefusal {
    # What Windows wrote down about the last refused logon. The message a caller gets says
    # the same for a dozen different reasons.
    $entry = Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625; StartTime = (Get-Date).AddMinutes(-2) } -MaxEvents 1 -ErrorAction SilentlyContinue
    if (-not $entry) { return 'nothing in the security log' }
    $data = @{}
    foreach ($item in ([xml]$entry.ToXml()).Event.EventData.Data) { $data[$item.Name] = $item.'#text' }
    "status $($data.Status), $($data.SubStatus), package $($data.AuthenticationPackageName), account $($data.TargetDomainName)\$($data.TargetUserName)"
}

function Register-LocalTask {
    # Registers the task for a local administrator. The first choice is an account made here.
    # The one Azure made is the built-in administrator under a new name, and Windows can go on
    # looking for it under the old one ("no such user", ROOTCA\Administrator, seen on a new
    # server on 2026-12-30). It is still tried when the first is refused, and that is said.
    param([hashtable]$Task, [string]$UserName)
    $refused = New-Object System.Collections.Generic.List[string]
    foreach ($way in @(@('pkirun', 'Password'), @($UserName, 'Password'), @('pkirun', 'S4U'))) {
        $name, $logon = $way
        try {
            # A new password every time, made here and never sent anywhere.
            $password = Get-RandomPassword
            if (Get-LocalUser -Name $name -ErrorAction SilentlyContinue) { Set-LocalUser -Name $name -Password (ConvertTo-Secure $password) }
            else {
                New-LocalUser -Name $name -Password (ConvertTo-Secure $password) -Description 'Runs the PKI scripts. Random password.' | Out-Null
                Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $name
            }
            # S4U is a logon without a password. It reaches nothing outside the machine, and
            # the root needs nothing outside.
            if ($logon -eq 'S4U') { Register-ScheduledTask @Task -Principal (New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$name" -LogonType S4U -RunLevel Highest) -Force | Out-Null }
            else { Register-ScheduledTask @Task -User "$env:COMPUTERNAME\$name" -Password $password -RunLevel Highest -Force | Out-Null }
            if ($refused) { return "Ran as $name ($logon), because: $($refused -join '; ')" }
            return
        } catch { $refused.Add("$name ($logon): $("$($_.Exception.Message)".Trim()) [$(Get-LogonRefusal)]") }
    }
    throw "No local administrator could be used. $($refused -join '; ')"
}

function Invoke-RunRequest {
    # A scheduled task and not Run Command's own RunAs, because a task with the highest run
    # level gets the full administrator token and a password logon that can reach the shares.
    $folder = Join-Path $work "run-$($request.Id)"
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $folder = Convert-Path -LiteralPath $folder

    if ($request.RefreshPolicy) {
        & gpupdate.exe /target:computer /force /wait:120 | Out-Null
        & certutil.exe -pulse | Out-Null
    }

    @{ Script = Join-Path (Convert-Path -LiteralPath $kit) $request.Script; Arguments = $request.Arguments; BackupPassword = $request.BackupPassword; KeyFile = Convert-Path -LiteralPath $keyFile } |
        ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $folder 'job.json') -Encoding UTF8

    @'
param([string]$Folder)
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$job   = Get-Content -LiteralPath (Join-Path $Folder 'job.json') -Raw | ConvertFrom-Json
$given = @{}
foreach ($property in $job.Arguments.PSObject.Properties) { $given[$property.Name] = $property.Value }
$result = @{ Ok = $true; Error = ''; Output = @() }
try {
    if ($job.BackupPassword) {
        $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString([IO.File]::ReadAllText($job.KeyFile))
        $secure = New-Object System.Security.SecureString
        foreach ($c in [Text.Encoding]::UTF8.GetString($rsa.Decrypt([Convert]::FromBase64String($job.BackupPassword), $true)).ToCharArray()) { $secure.AppendChar($c) }
        $rsa.Dispose()
        $given.BackupPassword = $secure
    }
    $output = @(& $job.Script @given)
    # Only the verify phase has something to say in objects.
    $checks = @($output | Where-Object { $_.Check -and $_.Result })
    $result.Total  = $checks.Count
    $result.Output = @($checks | Where-Object { $_.Result -ne 'Pass' } | Sort-Object Result | ForEach-Object {
            $detail = "$($_.Detail)"
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
            @{ Check = $_.Check; Result = $_.Result; Detail = $detail }
        })
} catch {
    $result.Ok    = $false
    $result.Error = $_.Exception.Message
}
$draft = Join-Path $Folder 'result.tmp'
$result | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $draft -Encoding UTF8
Move-Item -LiteralPath $draft -Destination (Join-Path $Folder 'result.json')
'@ | Set-Content -Path (Join-Path $folder 'job.ps1') -Encoding UTF8

    $task = @{
        TaskName = "VCIO-PKI-$($request.Id)"
        Settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $request.Minutes)
        # cmd does the redirection. PowerShell 5.1 would turn anything a native tool writes to
        # its error stream into an error that stops the script.
        Action   = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/d /c `"powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$folder\job.ps1`" -Folder `"$folder`" > `"$folder\console.log`" 2>&1`""
    }
    switch ($request.RunAs) {
        'System' { $task.Principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        'LocalAdmin' {
            $note = Register-LocalTask -Task $task -UserName $request.UserName
        }
        'Domain' {
            $task.User     = $request.UserName
            $task.Password = Unprotect-Text $request.Password
            $task.RunLevel = 'Highest'
        }
        default { throw "Unknown account type '$($request.RunAs)'." }
    }

    $resultFile = Join-Path $folder 'result.json'
    $console    = Join-Path $folder 'console.log'
    if ($request.RunAs -ne 'LocalAdmin') { Register-ScheduledTask @task -Force | Out-Null }
    try {
        Start-ScheduledTask -TaskName $task.TaskName
        $until = (Get-Date).AddMinutes($request.Minutes)
        $idle  = 0
        while (-not (Test-Path -LiteralPath $resultFile)) {
            if ((Get-Date) -gt $until) { throw "$($request.Script) did not finish in $($request.Minutes) minutes." }
            # Finished, or never started, without leaving a result.
            if ("$((Get-ScheduledTask -TaskName $task.TaskName).State)" -eq 'Ready') { $idle++ } else { $idle = 0 }
            if ($idle -gt 5) {
                $code = (Get-ScheduledTaskInfo -TaskName $task.TaskName).LastTaskResult
                throw "$($request.Script) could not be started as $($request.RunAs) (task result 0x$('{0:X}' -f $code)). A policy that blocks batch logon or script execution does this."
            }
            Start-Sleep -Seconds 3
        }
        $reply = @{}
        (Get-Content -LiteralPath $resultFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $reply[$_.Name] = $_.Value }
    } catch {
        $reply = @{ Ok = $false; Error = $_.Exception.Message; Output = @() }
    } finally {
        Unregister-ScheduledTask -TaskName $task.TaskName -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $console) {
            $logs = Join-Path $base 'Logs'
            New-Item -ItemType Directory -Path $logs -Force | Out-Null
            Copy-Item -LiteralPath $console -Destination (Join-Path $logs "console-$($request.Id).log") -Force
        }
    }
    if (-not $reply.Ok -and (Test-Path -LiteralPath $console)) {
        $reply.Tail = ((Get-Content -LiteralPath $console | Where-Object { $_.Trim() } | Select-Object -Last 15) -join "`n")
    }
    Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    if ($note) { $reply.Note = $note }
    $reply
}

function Invoke-CleanupRequest {
    # The kit stays: the yearly work needs it. It holds no secrets.
    if (Get-LocalUser -Name 'pkirun' -ErrorAction SilentlyContinue) { Remove-LocalUser -Name 'pkirun' }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    @{}
}

#endregion

try {
    # Deploy-PkiAzure.ps1 puts the request here.
    $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('@@REQUEST@@')) | ConvertFrom-Json
    $reply   = switch ($request.Action) {
        'Key' { Invoke-KeyRequest }
        'Prepare' { Invoke-PrepareRequest }
        'Promote' { Invoke-PromoteRequest }
        'ForestReady' { Invoke-ForestReadyRequest }
        'Reach' { Invoke-ReachRequest }
        'Join' { Invoke-JoinRequest }
        'CheckUser' { Invoke-CheckUserRequest }
        'Receive' { Invoke-ReceiveRequest }
        'Send' { Invoke-SendRequest }
        'Run' { Invoke-RunRequest }
        'Cleanup' { Invoke-CleanupRequest }
        default { throw "Unknown request '$($request.Action)'." }
    }
    if (-not $reply.ContainsKey('Ok')) { $reply.Ok = $true }
} catch {
    $reply = @{ Ok = $false; Error = $_.Exception.Message }
}
Write-Reply $reply
