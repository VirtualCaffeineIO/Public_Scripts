<#
.SYNOPSIS
    Start here. Asks about your environment, then builds the PKI for it.

.DESCRIPTION
    Opens a window that asks who builds the servers, which domain, RSA or ML-DSA keys,
    which network, and every name, address, size and lifetime. Nothing comes filled in with
    somebody else's values without being shown to you first.

    Your answers are saved in the answers folder. There are no passwords in them. Run it again
    to carry on a build that stopped, or to use the answers as the start of another one.

    Until you answer yes to the last question of the build, it only reads.

.PARAMETER Console
    Plain questions in this window and no other one. Used by itself where there is no desktop.

.PARAMETER SaveOnly
    Saves the answers and stops.

.EXAMPLE
    .\Start-PkiSetup.ps1
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Console,

    [switch]$SaveOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PkiCommon.ps1')
. (Join-Path $PSScriptRoot 'setup/PkiSetup.ps1')
. (Join-Path $PSScriptRoot 'setup/PkiWindow.ps1')

$shipped = Join-Path $PSScriptRoot 'PkiEstate.psd1'
$answers = Join-Path $PSScriptRoot 'answers'
$windows = [Environment]::OSVersion.Platform -eq 'Win32NT' -and [Environment]::UserInteractive -and [Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA'
if (-not $windows) { $Console = $true }

function Read-PkiConsole {
    # The same questions as plain text.
    param([Parameter(Mandatory)][string[]]$Pages, [string]$SourcePath)
    foreach ($page in $Pages) {
        if ($page -eq 'Check your answers') {
            Write-Host "`n== $page" -ForegroundColor Cyan
            foreach ($question in Get-PkiQuestion) { if (Test-PkiAsked $question) { Write-Host ('  {0,-55} {1}' -f $question.Label, (Get-PkiAnswerText $question)) } }
            $problems = @(Get-PkiSetupProblem -Path $SourcePath)
            if ($problems) { throw "These answers do not work together:`n  $($problems -join "`n  ")" }
            continue
        }
        if (@(Get-PkiPage) -notcontains $page) { continue }
        Write-Host "`n== $page" -ForegroundColor Cyan
        foreach ($question in Get-PkiQuestion | Where-Object { $_.Page -eq $page }) {
            # Asked here and not before the loop, because an answer can bring up another question.
            if (-not (Test-PkiAsked $question)) { continue }
            Write-Host "`n$($question.Label)" -ForegroundColor Yellow
            if ($question.Help) { Write-Host "  $($question.Help)" }
            $options = @()
            if ($question.Type -eq 'Choice') {
                $options = @(Get-PkiOption $question)
                for ($i = 0; $i -lt $options.Count; $i++) { Write-Host "  $($i + 1). $($options[$i].Text)" }
            }
            while ($true) {
                $proposal = Get-PkiAnswerText $question
                $prompt   = 'Answer'
                if ($question.Type -eq 'YesNo') { $prompt = 'yes or no' } elseif ($options) { $prompt = 'Number' }
                if ("$(Get-PkiAnswer $question.Key)" -ne '') { $prompt += " [Enter for $proposal]" } elseif ($question.Optional) { $prompt += ' [Enter for none]' }
                if ($question.Optional -and "$(Get-PkiAnswer $question.Key)" -ne '') { $prompt += ' or none' }
                $typed = "$(Read-Host $prompt)".Trim()
                if ($typed) {
                    if ($question.Optional -and $typed -eq 'none') { Set-PkiAnswer $question.Key '' }
                    elseif ($question.Type -eq 'YesNo') {
                        if ($typed -notmatch '^(y|yes|n|no)$') { Write-Host '  Answer yes or no.' -ForegroundColor Red; continue }
                        Set-PkiAnswer $question.Key ($typed -match '^y')
                    } elseif ($options -and $typed -match '^\d{1,4}$' -and [int]$typed -ge 1 -and [int]$typed -le $options.Count) { Set-PkiAnswer $question.Key $options[[int]$typed - 1].Value }
                    else { Set-PkiAnswer $question.Key $typed }
                }
                $problem = "$(Get-PkiAnswerProblem $question)"
                if (-not $problem) { break }
                Write-Host "  $problem" -ForegroundColor Red
                $script:Setup.Given.Remove($question.Key)
            }
        }
        Complete-PkiPage $page
    }
    $true
}

function Start-PkiBuild {
    param([string]$Path, [bool]$TestDomain)
    if ($SaveOnly) { return }
    Write-Host "`nStarting the build. It checks everything first and asks once more before it creates or changes anything." -ForegroundColor Cyan
    & (Join-Path $PSScriptRoot 'azure/Deploy-PkiAzure.ps1') -ConfigPath $Path -NewTestForest:$TestDomain
}

# Answers from before.
$earlier = @(Get-ChildItem -Path $answers -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
if ($earlier) {
    Write-Host 'You have answers from before:' -ForegroundColor Yellow
    for ($i = 0; $i -lt $earlier.Count; $i++) { Write-Host "  $($i + 1). $($earlier[$i].BaseName)  ($($earlier[$i].LastWriteTime.ToString('g')))" }
    $typed = "$(Read-Host 'Number to use them, or Enter to start with empty answers')".Trim()
    if ($typed) {
        if ($typed -notmatch '^\d{1,3}$' -or [int]$typed -lt 1 -or [int]$typed -gt $earlier.Count) { throw 'That is not one of the numbers.' }
        $chosen = $earlier[[int]$typed - 1]
        Restore-PkiAnswer -Path $chosen.FullName
        $file = Join-Path $answers "$($chosen.BaseName).psd1"
        if ((Test-PkiOnAzure) -and (Test-Path -LiteralPath $file)) {
            $how = "$(Read-Host "Press Enter to build $($chosen.BaseName) with them as they are and carry on where it stopped, or type c to change them")".Trim()
            if ($how -notmatch '^c') { Start-PkiBuild -Path $file -TestDomain (Test-PkiTestDomain); return }
        }
    }
}

# One window, or one list of questions, from the first page to the last.
$pages = 'How to build', 'Subscription', 'Domain', 'Network', 'Servers', 'Addresses', 'Server details', 'Web address', 'Certificate authorities', 'Certificates', 'Backup', 'Check your answers'
if ($Console) { $done = Read-PkiConsole -Pages $pages -SourcePath $shipped }
else {
    # The window writes its progress here too, so a click here would freeze it.
    $selection = Set-PkiConsoleSelection
    try { $done = Read-PkiWindow -Pages $pages -SourcePath $shipped -Finish { if ((Test-PkiOnAzure) -and -not $SaveOnly) { 'Save and start' } else { 'Save' } } }
    finally { if ($null -ne $selection) { Set-PkiConsoleSelection -Mode $selection | Out-Null } }
}
if (-not $done) { throw 'Cancelled. Nothing was saved or changed.' }

$name = "$(Get-PkiAnswer 'DnsName')".ToLowerInvariant()
# One domain can have both, and the second must not write over the answers of the first.
if (Test-PkiMlDsa) { $name += '-ml-dsa' }
New-Item -ItemType Directory -Path $answers -Force | Out-Null
$file = Join-Path $answers "$name.psd1"
[IO.File]::WriteAllText($file, (New-PkiEstateText -Path $shipped), (New-Object System.Text.UTF8Encoding $true))
Save-PkiAnswer -Path (Join-Path $answers "$name.json")
Write-Host "`nYour answers are in $file" -ForegroundColor Green

if (Test-PkiOnAzure) { Start-PkiBuild -Path $file -TestDomain (Test-PkiTestDomain); return }

# By hand: a folder to copy to every server, with these answers as its estate file.
$folder = Join-Path $answers "$name-scripts"
New-Item -ItemType Directory -Path (Join-Path $folder 'templates') -Force | Out-Null
Get-ChildItem -Path $PSScriptRoot -File | Where-Object { $_.Name -match '^(Invoke-Pki.*|PkiCommon|Test-PkiEstate)\.ps1$|^README\.md$' } | Copy-Item -Destination $folder
Copy-Item -LiteralPath $file -Destination (Join-Path $folder 'PkiEstate.psd1')
Write-Host "Copy this folder to each server, and follow 'Order, by hand' in its README:`n  $folder"
