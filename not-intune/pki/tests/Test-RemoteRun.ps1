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
param([switch]$Disposable)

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

# Azure gives the first account of a machine its name by renaming the built-in administrator.
$builtIn = Get-LocalUser | Where-Object { "$($_.SID)" -like '*-500' }
$before  = $builtIn.Name
Rename-LocalUser -SID $builtIn.SID -NewName 'pkibuiltin'
Enable-LocalUser -SID $builtIn.SID

foreach ($case in @(@('System', 'SYSTEM'), @('LocalAdmin', $user), @('LocalAdmin', $user), @('LocalAdmin', 'pkibuiltin'), @('LocalAdmin', 'pkibuiltin'))) {
    $as, $name = $case
    $reply = Send-Request @{ Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = 'Say.ps1'; Arguments = @{ Force = $true }; RunAs = $as; UserName = $name; Minutes = 5 }
    $who   = "$(@($reply.Output)[0].Detail)"
    if ($name -eq 'pkibuiltin' -and -not $reply.Ok) { $user = $name }
    Assert-That "runs as $as ($name), elevated" ($reply.Ok -and $who -like "*\$name True True") "$who $($reply.Error) $($reply.Tail)"
}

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

$null = Send-Request @{ Action = 'Cleanup' }
Remove-LocalUser -Name 'pkitestadmin' -ErrorAction SilentlyContinue
Disable-LocalUser -SID $builtIn.SID
Rename-LocalUser -SID $builtIn.SID -NewName $before
Remove-Item -LiteralPath (Join-Path $env:ProgramData 'VCIO-PKI'), $source, $zip -Recurse -Force -ErrorAction SilentlyContinue
if ($script:failures) { Write-Host "$script:failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'The machine side passed on real Windows.' -ForegroundColor Green
exit 0
