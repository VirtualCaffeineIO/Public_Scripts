<#
.SYNOPSIS
    Runs PSScriptAnalyzer over the package, including its Windows PowerShell 5.1 syntax rule.

.DESCRIPTION
    tests/support holds stand-ins for Windows commands. They are named after the commands they
    replace and share state through global variables, so they are not linted. Test-Package.ps1 parses them.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$package = Split-Path -Parent $PSScriptRoot
$files   = @(Get-ChildItem -Path $package -Recurse -File -Include '*.ps1', '*.psd1' |
        Where-Object { $_.Directory.Name -ne 'support' })
$bad     = 0

$settings = Join-Path $package 'PSScriptAnalyzerSettings.psd1'
foreach ($file in $files) {
    foreach ($item in Invoke-ScriptAnalyzer -Path $file.FullName -Settings $settings) {
        $bad++
        Write-Host "$($item.ScriptName):$($item.Line) $($item.RuleName) $($item.Message)" -ForegroundColor Red
    }
}

if ($bad) { Write-Host "$bad finding(s) in $($files.Count) file(s)."; exit 1 }
Write-Host "$($files.Count) files lint clean." -ForegroundColor Green
