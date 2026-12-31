# Stand-ins for the Az cmdlets and for what the VM side asks Windows for. Run Command really
# runs the script it is given, on one of the imaginary machines from Stubs.ps1, so the pieces,
# the hashes, the encryption and the phase scripts are the real ones.

$global:Cloud = @{
    Groups = @{}; Vm = @{}; Commands = @{}; Locks = @(); Disks = @(); Deployment = $null; History = New-Object System.Collections.Generic.List[string]
    Joined = @{}; Tasks = @{}; Fail = $null; Texts = New-Object System.Collections.Generic.List[string]; Taken = @(); MaxOutput = 0; MaxScript = 0; Logons = @{}
    Shut = @(); Routes = $null; Cards = @(); Blocked = @(); FreeCores = 20; Answers = New-Object System.Collections.Generic.Queue[string]; Secrets = New-Object System.Collections.Generic.Queue[securestring]
}

# A virtual network with a domain controller in it, which is also its DNS server.
function global:Get-DnsClientServerAddress { param($AddressFamily) [pscustomobject]@{ ServerAddresses = @('10.10.10.4') } }
function global:Test-NetConnection { [CmdletBinding()] param($ComputerName, $Port, $InformationLevel) $Port -notin $global:Cloud.Shut }
function global:Get-AzRouteTable { [CmdletBinding()] param($ResourceGroupName, $Name) $global:Cloud.Routes }

$global:Cloud.Network = [pscustomobject]@{
    Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v'; Name = 'v'; Location = 'westus2'; AddressSpace = [pscustomobject]@{ AddressPrefixes = @('10.10.0.0/16') }; VirtualNetworkPeerings = @(); DhcpOptions = [pscustomobject]@{ DnsServers = @('10.10.10.4') }
    Subnets = @([pscustomobject]@{ Name = 's'; AddressPrefix = @('10.10.10.0/24'); DefaultOutboundAccess = $null; NatGateway = $null; RouteTable = $null })
}

# The logon check of the VM side, with one password that is right.
if (-not ('Pki.Logon' -as [type])) {
    Add-Type -TypeDefinition 'namespace Pki { public static class Logon { public static string Right; public static bool LogonUser(string user, string domain, string password, int type, int provider, out System.IntPtr token) { token = System.IntPtr.Zero; return password == Right; } public static bool CloseHandle(System.IntPtr token) { return true; } } }'
}

function global:Get-AzContext { [pscustomobject]@{ Name = 'lab' } }
function global:Set-AzContext { param($Subscription) $global:Cloud.History.Add("subscription $Subscription") }
function global:bicep { }
function global:Get-Module { [CmdletBinding()] param([switch]$ListAvailable, $Name) [pscustomobject]@{ Name = $Name } }
function global:Get-AzResourceGroup { [CmdletBinding()] param($Name) $global:Cloud.Groups[$Name] }
function global:New-AzResourceGroup { param($Name, $Location) $global:Cloud.Groups[$Name] = [pscustomobject]@{ ResourceId = $Name; Tags = @{} } }
function global:Get-AzLocation { 'westus2', 'centralus', 'eastus' | ForEach-Object { [pscustomobject]@{ Location = $_ } } }
function global:Get-AzVMUsage { param($Location) 'cores', 'standardDSv5Family', 'standardDASv5Family' | ForEach-Object { [pscustomobject]@{ Name = [pscustomobject]@{ Value = $_ }; CurrentValue = 0; Limit = $global:Cloud.FreeCores; Region = $Location } } }
function global:Get-AzComputeResourceSku {
    param($Location)
    foreach ($size in @{ Name = 'Standard_D2s_v5'; Family = 'standardDSv5Family' }, @{ Name = 'Standard_D2as_v5'; Family = 'standardDASv5Family' }) {
        $limits = @([pscustomobject]@{ Type = 'Zone'; ReasonCode = 'NotAvailableForSubscription'; Region = $Location })
        if ($size.Name -in $global:Cloud.Blocked) { $limits += [pscustomobject]@{ Type = 'Location'; ReasonCode = 'NotAvailableForSubscription' } }
        [pscustomobject]@{ ResourceType = 'virtualMachines'; Name = $size.Name; Family = $size.Family; Restrictions = $limits; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }) }
    }
}
function global:Read-Host {
    param($Prompt, [switch]$AsSecureString)
    $global:Cloud.History.Add("asked $Prompt")
    if ($AsSecureString) { if ($global:Cloud.Secrets.Count) { return $global:Cloud.Secrets.Dequeue() }; return $global:Cloud.Secret }
    if (-not $global:Cloud.Answers.Count) { throw "Lab: nobody is there to answer '$Prompt'." }
    $answer = $global:Cloud.Answers.Dequeue()
    Write-Host "      > $answer"
    $answer
}
function global:Update-AzTag { param($ResourceId, $Tag, $Operation) foreach ($key in $Tag.Keys) { $global:Cloud.Groups[$ResourceId].Tags[$key] = $Tag[$key] } }
function global:Get-AzVirtualNetwork { [CmdletBinding()] param($ResourceGroupName, $Name) $global:Cloud.Network }
function global:Test-AzPrivateIPAddressAvailability { param($VirtualNetwork, $IPAddress) [pscustomobject]@{ Available = ($IPAddress -notin $global:Cloud.Taken) } }
function global:New-AzSubscriptionDeployment {
    param($Name, $Location, $TemplateFile, [hashtable]$TemplateParameterObject, [switch]$SkipTemplateParameterPrompt)
    $global:Cloud.Deployment = $TemplateParameterObject
    $p = $TemplateParameterObject
    foreach ($vm in @($p.rootName, $p.issuingName) + @($p.webServers | ForEach-Object { $_.name }) + @($p.domainControllerName | Where-Object { $_ })) {
        $group = $p.resourceGroupName
        if ($vm -eq $p.rootName) { $group = $p.rootResourceGroupName }
        $global:Cloud.Vm["$group/$vm"] = 'running'
    }
    $global:Cloud.Disks = @([pscustomobject]@{ Name = 'os'; NetworkAccessPolicy = 'AllowAll'; PublicNetworkAccess = 'Enabled' }, [pscustomobject]@{ Name = 'data'; NetworkAccessPolicy = 'DenyAll'; PublicNetworkAccess = 'Disabled' })
    [pscustomobject]@{ ProvisioningState = 'Succeeded' }
}
function global:Get-AzSubscription { [pscustomobject]@{ Name = 'Lab'; Id = '00000000-0000-0000-0000-000000000001'; State = 'Enabled' } }
function global:Get-AzNetworkInterface { $global:Cloud.Cards }
function global:Get-AzVM {
    [CmdletBinding()] param($ResourceGroupName, $Name, [switch]$Status)
    foreach ($key in @($global:Cloud.Vm.Keys | Sort-Object)) {
        $group, $vm = $key -split '/'
        if (($ResourceGroupName -and $group -ne $ResourceGroupName) -or ($Name -and $vm -ne $Name)) { continue }
        [pscustomobject]@{
            Id = "/vm/$key"; Name = $vm; ResourceGroupName = $group; Location = 'westus2'
            StorageProfile = [pscustomobject]@{ OsDisk = [pscustomobject]@{ OsType = 'Windows' } }; OSProfile = [pscustomobject]@{ AdminUsername = $(if ($global:Cloud.Admin) { $global:Cloud.Admin } else { 'builder' }) }
            Statuses = @([pscustomobject]@{ Code = 'ProvisioningState/succeeded' }, [pscustomobject]@{ Code = "PowerState/$($global:Cloud.Vm[$key])" })
        }
    }
}
function global:Start-AzVM { param($ResourceGroupName, $Name) if ($global:Cloud.Locks -contains $ResourceGroupName) { throw 'Lab: the resource group is locked.' }; $global:Cloud.Vm["$ResourceGroupName/$Name"] = 'running'; $global:Cloud.History.Add("start $Name") }
function global:Stop-AzVM { param($ResourceGroupName, $Name, [switch]$Force) $global:Cloud.Vm["$ResourceGroupName/$Name"] = 'deallocated'; $global:Cloud.History.Add("stop $Name") }
function global:Restart-AzVM { param($ResourceGroupName, $Name) $global:Cloud.History.Add("restart $Name"); if ($global:Cloud.Joined[$Name] -eq 'pending') { $global:Cloud.Joined[$Name] = 'yes' } }
function global:Get-AzDisk { param($ResourceGroupName) $global:Cloud.Disks }
function global:Update-AzDisk { param($ResourceGroupName, $DiskName, $Disk) $global:Cloud.History.Add("disk $DiskName $($Disk.NetworkAccessPolicy)") }
function global:New-AzResourceLock { param($LockName, $LockLevel, $LockNotes, $ResourceGroupName, [switch]$Force) $global:Cloud.Locks += $ResourceGroupName; $global:Cloud.History.Add("lock $ResourceGroupName $LockLevel") }
function global:Start-Sleep { }

function global:Set-AzVMRunCommand {
    param($ResourceGroupName, $VMName, $RunCommandName, $Location, $SourceScript, $TimeoutInSecond)
    if ($global:Cloud.Vm["$ResourceGroupName/$VMName"] -ne 'running') { throw "Lab: $VMName is not running." }
    $global:Cloud.Texts.Add($SourceScript)
    $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([regex]::Match($SourceScript, "FromBase64String\('([A-Za-z0-9+/=]+)'\)").Groups[1].Value)) | ConvertFrom-Json
    $global:Cloud.History.Add(("$VMName $($request.Action) $($request.Script) $($request.Arguments.Step)$($request.Arguments.Phase) $($request.RunAs)".Trim() -replace ' +', ' '))
    if ($global:Cloud.Fail -and $global:Cloud.History[-1] -like $global:Cloud.Fail) { throw 'Lab: the Azure call failed.' }
    Enter-LabMachine $VMName
    $env:ProgramData = 'W:\ProgramData'
    New-Item -ItemType Directory -Path $env:ProgramData -Force | Out-Null
    $output = @(& ([scriptblock]::Create($SourceScript))) -join "`n"
    $global:Cloud.MaxOutput = [math]::Max($global:Cloud.MaxOutput, $output.Length)
    $global:Cloud.MaxScript = [math]::Max($global:Cloud.MaxScript, $SourceScript.Length)
    # Azure keeps the last 4096 bytes.
    if ($output.Length -gt 4096) { $output = $output.Substring($output.Length - 4096) }
    $global:Cloud.Commands[$RunCommandName] = [pscustomobject]@{ InstanceView = [pscustomobject]@{ Output = $output; Error = ''; ExecutionState = 'Succeeded'; ExecutionMessage = '' } }
}
function global:Get-AzVMRunCommand { param($ResourceGroupName, $VMName, $RunCommandName, $Expand) $global:Cloud.Commands[$RunCommandName] }
function global:Remove-AzVMRunCommand { [CmdletBinding()] param($ResourceGroupName, $VMName, $RunCommandName) $global:Cloud.Commands.Remove($RunCommandName) }

#region Inside a machine

function global:Get-CimInstance {
    param($ClassName)
    if ($ClassName -eq 'Win32_Volume') { return }
    $joined = $global:Cloud.Joined[$env:COMPUTERNAME] -eq 'yes'
    $role = 2
    if ($joined) { $role = 3 }
    if ($global:Cloud.Joined[$env:COMPUTERNAME] -eq 'dc') { $role = 5; $joined = $true }
    [pscustomobject]@{ PartOfDomain = $joined; Domain = $global:Lab.Domain; DomainRole = $role }
}
function global:Get-Volume { [CmdletBinding()] param($DriveLetter) if ($global:Cloud.Joined["$env:COMPUTERNAME-$DriveLetter"]) { 'volume' } }
function global:Get-Disk { [pscustomobject]@{ Number = 1; PartitionStyle = 'RAW' } }
function global:Initialize-Disk { param($Number, $PartitionStyle) }
function global:New-Partition { param($DiskNumber, $DriveLetter, $Size, [switch]$UseMaximumSize) $global:Cloud.History.Add("$env:COMPUTERNAME drive $DriveLetter $(if ($UseMaximumSize) { 'rest' } else { $Size / 1GB })") }
function global:Format-Volume { param($DriveLetter, $FileSystem, $NewFileSystemLabel, [switch]$Confirm) $global:Cloud.Joined["$env:COMPUTERNAME-$DriveLetter"] = $true }
function global:Install-ADDSForest { [CmdletBinding()] param($DomainName, $DomainNetbiosName, [switch]$InstallDns, [securestring]$SafeModeAdministratorPassword, [switch]$NoRebootOnCompletion, [switch]$Force) $global:Cloud.Joined[$env:COMPUTERNAME] = 'dc'; $global:Cloud.History.Add("forest $DomainName $DomainNetbiosName") }
function global:Get-ADDomain { param($Server) [pscustomobject]@{ DistinguishedName = 'DC=catsnackjack,DC=com' } }
function global:Add-DnsServerForwarder { [CmdletBinding()] param($IPAddress) }
function global:New-ADOrganizationalUnit { param($Name, $Path) $global:Cloud.History.Add("ou $Name $Path") }
function global:Get-ADRootDSE { [pscustomobject]@{ rootDomainNamingContext = 'DC=catsnackjack,DC=com' } }
function global:Add-Computer {
    [CmdletBinding()] param($DomainName, [pscredential]$Credential, $OUPath, [switch]$Force)
    if ($Credential.GetNetworkCredential().Password -ne 'Lab-Only-Password-1') { throw 'Lab: the password did not survive the trip.' }
    $global:Cloud.Joined[$env:COMPUTERNAME] = 'pending'
    $global:Cloud.Logons["join $env:COMPUTERNAME"] = $Credential.UserName
}
function global:gpupdate.exe { $global:LASTEXITCODE = 0 }
function global:Get-LocalUser { [CmdletBinding()] param($Name) if ($global:Cloud.Cards.Count -eq 0 -or $global:Cloud.Joined["user $Name"]) { $Name } }
function global:New-LocalUser { param($Name, [securestring]$Password, $Description) $global:Cloud.Joined["user $Name"] = $true; $global:Cloud.History.Add("$env:COMPUTERNAME new user $Name") }
function global:Add-LocalGroupMember { param($SID, $Member) $global:Cloud.History.Add("$env:COMPUTERNAME $SID $Member") }
function global:Set-LocalUser { param($Name, [securestring]$Password) if ($Password.Length -lt 24) { throw 'Lab: weak password.' } }
function global:New-ScheduledTaskSettingsSet { param($ExecutionTimeLimit) }
function global:New-ScheduledTaskAction { param($Execute, $Argument) $Argument }
function global:Remove-LocalUser { param($Name) $global:Cloud.Joined.Remove("user $Name") }
function global:New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) $UserId }
function global:Register-ScheduledTask {
    param($TaskName, $Settings, $Action, $Principal, $User, $Password, $RunLevel, [switch]$Force)
    if ($User -like 'catsnackjack\*' -and $Password -ne 'Lab-Only-Password-1') { throw 'Lab: the user name or password is incorrect.' }
    if ($User -and $RunLevel -ne 'Highest') { throw 'Lab: the task would not be elevated.' }
    $global:Cloud.Tasks[$TaskName] = @{ Folder = [regex]::Match($Action, '-Folder "([^"]+)"').Groups[1].Value; User = "$User$Principal" }
}
function global:Start-ScheduledTask {
    param($TaskName)
    $task = $global:Cloud.Tasks[$TaskName]
    $global:Cloud.Logons["$env:COMPUTERNAME $($task.User)"] = $true
    & (Join-Path $task.Folder 'job.ps1') -Folder $task.Folder 6>&1 3>&1 | ForEach-Object { "$_" } | Set-Content (Join-Path $task.Folder 'console.log')
}
function global:Get-ScheduledTask { param($TaskName) [pscustomobject]@{ State = 'Running' } }
function global:Unregister-ScheduledTask { [CmdletBinding()] param($TaskName, [switch]$Confirm) $global:Cloud.Tasks.Remove($TaskName) }

#endregion
