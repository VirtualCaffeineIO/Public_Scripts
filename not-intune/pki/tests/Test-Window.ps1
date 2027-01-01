<#
.SYNOPSIS
    Opens the setup window with an invented subscription, clicks through every page and saves
    a picture of each one. Windows only.
#>
#Requires -Version 5.1
[CmdletBinding()]
param([string]$Pictures)

$ErrorActionPreference = 'Stop'
$package = Split-Path -Parent $PSScriptRoot
. (Join-Path $package 'PkiCommon.ps1')
. (Join-Path $package 'setup/PkiSetup.ps1')
. (Join-Path $package 'setup/PkiWindow.ps1')
$script:failures = 0
$shipped = Join-Path $package 'PkiEstate.psd1'
if ($Pictures) { New-Item -ItemType Directory -Path $Pictures -Force | Out-Null }

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { Write-Host "  ok    $Name" } else { $script:failures++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}

function Save-Picture {
    param([string]$Name)
    $window = $script:Ui.Window
    # Lets the window finish drawing.
    $window.Dispatcher.Invoke([Action] { }, [System.Windows.Threading.DispatcherPriority]::ApplicationIdle)
    $window.UpdateLayout()
    if (-not $Pictures) { return }
    $visual = $window.Content
    $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap ([int]$visual.ActualWidth), ([int]$visual.ActualHeight), 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($visual)
    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create((Join-Path (Convert-Path $Pictures) "$Name.png"))
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}

function Test-AzPrivateIPAddressAvailability { param($VirtualNetwork, $IPAddress) [pscustomobject]@{ Available = $IPAddress -notlike '*.21' } }
$net   = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet-hub'
$cloud = $script:Setup.Cloud
$cloud.Subscriptions = @(New-PkiOption '00000000-0000-0000-0000-000000000001' 'Contoso Lab')
$cloud.Regions       = @(New-PkiOption 'westus2' 'West US 2  (westus2)'; New-PkiOption 'centralus' 'Central US  (centralus)')
$cloud.Networks[$net] = [pscustomobject]@{ DhcpOptions = [pscustomobject]@{ DnsServers = @() } }
$cloud.Subnets       = @(@{ Id = "$net/subnets/servers"; Prefix = '10.60.1.0/24'; Region = 'westus2'; Text = 'vnet-hub / servers  10.60.1.0/24  westus2' })
$cloud.Machines      = @('ROOT01', 'CA01', 'WEB01', 'WEB02' | ForEach-Object {
        $group = 'rg-own'
        if ($_ -eq 'ROOT01') { $group = 'rg-own-root' }
        @{ Id = "/vm/$_"; Name = $_; Group = $group; Region = 'westus2'; Address = "10.60.1.$(30 + "ROOT01 CA01 WEB01 WEB02".IndexOf($_))"; Text = "$_  $group" }
    })

# The two moments the setup reads Azure, invented. The real ones run in the same window.
function Connect-PkiCloud { $script:Reads.Add('subscriptions'); Show-PkiProgress 'Reading your subscriptions.'; $script:BusyHeading = $script:Ui.Heading.Text; Save-Picture '01 reading'; if ($script:FailOnce) { $script:FailOnce = $false; throw 'no connection' }; $cloud.Subscriptions = $known }
function Read-PkiCloud { $script:Reads.Add('subscription'); Show-PkiProgress 'Reading your networks.' }
$script:Reads = New-Object System.Collections.Generic.List[string]
$known = $cloud.Subscriptions
$all   = 'How to build', 'Subscription', 'Domain', 'Network', 'Servers', 'Check your answers'

Write-Host 'One window from start to end'
$cloud.Subscriptions = @()
$script:FailOnce = $true
$script:Setup.Given.Clear()
New-PkiWindow -Pages $all -SourcePath $shipped -Finish { if (Test-PkiOnAzure) { 'Save and start' } else { 'Save' } }
$window = $script:Ui.Window
$window.Show()
Save-Picture '00 first page'
Assert-That 'the steps to come are listed from the start' ($script:Ui.Steps.Children.Count -eq 6) "$($script:Ui.Steps.Children.Count)"
Step-PkiPage 1
Assert-That 'the kind of domain has to be chosen' ($script:Ui.Page -eq 'How to build' -and $script:Ui.Errors['Domain'].Text -and $script:Reads.Count -eq 0)
Save-Picture '00 domain not chosen'
$test = $script:Ui.Body.Children[1].Children | Where-Object { $_ -is [System.Windows.Controls.RadioButton] } | Select-Object -Last 1
$test.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
Assert-That 'and the side of the window says which one it is' ($script:Ui.Way.Text -eq 'New test domain, in Azure') $script:Ui.Way.Text
Step-PkiPage 1
Assert-That 'a failed read says why and leaves you where you were' ($script:Ui.Page -eq 'How to build' -and $script:Ui.Message.Text -eq 'no connection' -and $script:Ui.NextButton.IsEnabled) $script:Ui.Message.Text
Step-PkiPage 1
Assert-That 'it says what it is reading' ($script:BusyHeading -eq 'One moment')
Assert-That 'the same window goes on to the subscription' ($script:Ui.Page -eq 'Subscription' -and [object]::ReferenceEquals($window, $script:Ui.Window) -and $window.IsVisible -and -not $script:Ui.Closed) $script:Ui.Page
Step-PkiPage 1
Assert-That 'and to the domain' ($script:Ui.Page -eq 'Domain' -and $window.IsVisible -and -not $script:Ui.Controls.ContainsKey('ForestRootDN')) $script:Ui.Page
Save-Picture '02 domain'
Step-PkiPage -1
Step-PkiPage 1
Assert-That 'going back and forth reads nothing twice' (($script:Reads -join ' ') -eq 'subscriptions subscriptions subscription') ($script:Reads -join ' ')

Write-Host 'Reading beside the window'
$script:Setup.Wait = { param($Seconds) Wait-PkiWindow $Seconds }
Assert-That 'gives back what was read' ((Invoke-PkiCloudRead { param($a, $b) $a + $b } -With 2, 3) -eq 5)
$said = ''
try { Invoke-PkiCloudRead { throw 'no rights here' } } catch { $said = $_.Exception.Message }
Assert-That 'passes on what went wrong' ($said -like '*no rights here*') $said
$said = $null
$clock = [Diagnostics.Stopwatch]::StartNew()
try { Invoke-PkiCloudRead { Start-Sleep -Seconds 300 } -Seconds 4 } catch { $said = $_.Exception }
Assert-That 'gives up on a read that never comes back' ($said.Message -like '*did not answer in 4 seconds*' -and $said.GetBaseException() -is [TimeoutException] -and $clock.Elapsed.TotalSeconds -lt 20) "$($said.Message) $($clock.Elapsed.TotalSeconds)"
Show-PkiBusy 'Reading.'
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ $script:Ui.StopButton.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))) })
$timer.Start()
$clock.Restart()
$said = ''
try { Invoke-PkiCloudRead { Start-Sleep -Seconds 300 } } catch { $said = $_.Exception.Message }
$timer.Stop()
Assert-That 'Cancel stops the reading and leaves the window open' ($said -like 'Stopped*' -and -not $script:Ui.Closed -and $clock.Elapsed.TotalSeconds -lt 20) "$said $($clock.Elapsed.TotalSeconds)"
$window.Close()
Assert-That 'the cross asks to leave once the reading has stopped' (-not $script:Ui.Closed -and $script:Ui.Leave)
$script:Setup.Wait = $null
$script:Ui.Busy = $false
$window.Close()
Assert-That 'closing it halfway counts as cancelled' ($script:Ui.Closed -and -not $script:Ui.Done)

$later = 'Domain', 'Network', 'Servers', 'Addresses', 'Server details', 'Web address', 'Certificate authorities', 'Certificates', 'Backup', 'Check your answers'

Write-Host 'First page'
New-PkiWindow -Pages 'How to build'
$script:Ui.Window.Show()
Save-Picture '00 How to build'
Assert-That 'three questions with their choices, and RSA unless you say otherwise' ($script:Ui.Body.Children.Count -eq 3 -and (Get-PkiAnswer 'KeyType') -eq 'RSA')
$own = $script:Ui.Body.Children[0].Children | Where-Object { $_ -is [System.Windows.Controls.RadioButton] } | Select-Object -Last 1
$own.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
Assert-That 'by hand does not ask about a new domain' ((Get-PkiAnswer 'Build') -eq 'Hand' -and $script:Ui.Body.Children.Count -eq 2)
$quantum = $script:Ui.Body.Children[1].Children | Where-Object { $_ -is [System.Windows.Controls.RadioButton] } | Select-Object -Last 1
$quantum.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
Assert-That 'ML-DSA can be chosen, and the side of the window says so' ((Get-PkiAnswer 'KeyType') -eq 'ML-DSA' -and $script:Ui.Way.Text -like '*ML-DSA*') $script:Ui.Way.Text
Save-Picture '00 ML-DSA chosen'
$script:Ui.Window.Close()

foreach ($way in @(
        @{ Name = 'existing'; Build = 'Azure'; Domain = 'Existing'; Pages = 10 }
        @{ Name = 'test'; Build = 'Azure'; Domain = 'Test'; Pages = 10 }
        @{ Name = 'ml-dsa'; Build = 'Azure'; Domain = 'Test'; KeyType = 'ML-DSA'; Pages = 10 }
        @{ Name = 'own'; Build = 'Own'; Domain = 'Existing'; Pages = 8 }
        @{ Name = 'hand'; Build = 'Hand'; Domain = 'Existing'; Pages = 9 }
    )) {
    Write-Host "All pages: $($way.Name)"
    $script:Setup.Given.Clear()
    $script:Setup.Free.Clear()
    Set-PkiAnswer 'Build' $way.Build
    Set-PkiAnswer 'Domain' $way.Domain
    if ($way.KeyType) { Set-PkiAnswer 'KeyType' $way.KeyType }
    New-PkiWindow -Pages $later -Finish 'Save and start' -SourcePath $shipped
    $script:Ui.Window.Show()
    if ($way.Domain -eq 'Existing') {
        Step-PkiPage 1
        Assert-That 'an empty answer keeps you on the page and says why' ($script:Ui.Page -eq 'Domain' -and $script:Ui.Errors['DnsName'].Text -and $script:Ui.Message.Text)
        Save-Picture "$($way.Name) 00 refused"
        $script:Ui.Controls['DnsName'].Text = 'corp.contoso.com'
        Assert-That 'the other names follow while you type' ($script:Ui.Controls['NetBiosName'].Text -eq 'CORP' -and $script:Ui.Controls['GpoLinkTarget'].Text -eq 'DC=corp,DC=contoso,DC=com' -and -not $script:Ui.Errors['NetBiosName'].Text)
    }
    $seen = 0
    while ($script:Ui.Page -ne 'Check your answers' -and $seen -lt 20) {
        $page = $script:Ui.Page
        $seen++
        if ($page -eq 'Certificate authorities') { $script:Ui.Controls['OrgName'].Text = 'Contoso' }
        if ($way.Name -eq 'hand' -and $page -eq 'Addresses') { $script:Ui.Controls['Web1Address'].Text = '10.60.1.51'; $script:Ui.Controls['Web2Address'].Text = '10.60.1.52' }
        if ($way.Name -eq 'existing' -and $page -eq 'Network') {
            Assert-That 'a network without DNS servers asks for them' ((Get-PkiAnswer 'DnsSource') -eq 'Servers' -and $script:Ui.Controls.ContainsKey('DnsServers'))
            $script:Ui.Controls['DnsServers'].Text = '10.60.1.4, 192.168.1.10'
        }
        if ($way.Name -eq 'own' -and $page -eq 'Servers') { $i = 0; foreach ($role in 'Root', 'Issuing', 'Web1', 'Web2') { $list = $script:Ui.Controls["${role}Vm"]; $list.SelectedIndex = $i + [int]($role -eq 'Web2'); $i++ } }
        Save-Picture ('{0} {1:d2} {2}' -f $way.Name, $seen, $page)
        if ($page -eq 'Certificate authorities') { Assert-That 'asks for a hash only with RSA' (@(Get-PkiPageQuestion $page | Where-Object { $_.Key -eq 'Hash' }).Count -eq [int](-not $way.KeyType)) }
        if ($way.KeyType -and $page -eq 'Server details') {
            Set-PkiAnswer 'ImageSku' '2022-datacenter-g2'
            Step-PkiPage 1
            Assert-That 'ML-DSA on Windows Server 2022 is refused in the window' ($script:Ui.Page -eq $page -and $script:Ui.Errors['ImageSku'].Text -like '*Windows Server 2025*') $script:Ui.Errors['ImageSku'].Text
            Set-PkiAnswer 'ImageSku' '2025-datacenter-g2'
        }
        Step-PkiPage 1
        if ($script:Ui.Page -eq $page) {
            Assert-That "leaves the page $page" $false ((@($script:Ui.Errors.Keys | Where-Object { $script:Ui.Errors[$_].Text } | ForEach-Object { "${_}: $($script:Ui.Errors[$_].Text)" }) + $script:Ui.Message.Text) -join ' / ')
            break
        }
    }
    Save-Picture "$($way.Name) 99 Check your answers"
    Assert-That 'reaches the last page with nothing wrong' ($script:Ui.Page -eq 'Check your answers' -and $script:Ui.NextButton.IsEnabled) (@(Get-PkiSetupProblem -Path $shipped) -join ' / ')
    Assert-That 'asks only what applies' ((Get-PkiWindowPage).Count -eq $way.Pages) "$((Get-PkiWindowPage).Count) pages"
    Step-PkiPage 1
    Assert-That 'the last button finishes' ([bool]$script:Ui.Done)
}

Write-Host 'A click cannot pause a run'
# A console of its own, because a build machine does not have one.
$answer = Join-Path ([IO.Path]::GetTempPath()) 'pki-console.txt'
Remove-Item -LiteralPath $answer -ErrorAction SilentlyContinue
$code = @"
. '$(Join-Path $package 'PkiCommon.ps1')'
`$start  = Set-PkiConsoleSelection -Mode 0x1F7
`$before = Set-PkiConsoleSelection
`$during = Set-PkiConsoleSelection -Mode `$before
`$after  = Set-PkiConsoleSelection -Mode `$before
"`$before `$during `$after" | Set-Content -LiteralPath '$answer'
"@
$shell = (Get-Process -Id $PID).Path
Start-Process -FilePath $shell -WindowStyle Hidden -Wait -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code)))
$modes = @("$(Get-Content -LiteralPath $answer -ErrorAction SilentlyContinue)" -split ' ' | Where-Object { $_ })
Assert-That 'the mouse selection is off during a run' ($modes.Count -eq 3 -and ([int]$modes[0] -band 0x40) -and -not ([int]$modes[1] -band 0x40)) ($modes -join ' ')
Assert-That 'and back as it was afterwards' ($modes.Count -eq 3 -and $modes[2] -eq $modes[0]) ($modes -join ' ')

if ($script:failures) { Write-Host "$script:failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'The window passed.' -ForegroundColor Green
exit 0
