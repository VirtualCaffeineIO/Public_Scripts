<#
.SYNOPSIS
    Builds the whole two-tier PKI on Azure VMs with one command.

.DESCRIPTION
    Creates the root, the issuing CA and two web servers, runs every phase on the right
    machine in order, carries the request to the root and the signed certificate back, runs
    the verify phase, then shuts the root down, deallocates it and locks its resource group.

    Start-PkiSetup.ps1 in the folder above asks for everything this needs and then starts it.
    This is the part that builds.

    Works against an existing domain, or creates a new test forest with -NewTestForest. Makes
    the servers, or uses servers you built. Everything it needs to know is in the estate file.

    It asks at the start and then runs unattended: the region of a test forest, one account
    for the domain, one password for the CA backups, one YES. Passwords go to the machines encrypted to a key made there.

    Safe to run again. Finished steps are recorded in a tag on the resource group and skipped,
    so the same command carries on after a failure. The root is stopped again however the run
    ends.

    READ THE README FIRST. A root that Azure can start is not an offline root.

    Has built the whole PKI on Azure, with a new test forest and into an existing domain. Not
    run for real: servers you built yourself, and a domain reached over a VPN. See the README.

.PARAMETER NewTestForest
    Creates a network, a domain controller and a new forest first. For testing only.

.PARAMETER Location
    The Azure region, for example westus2. Goes before the one in the estate file. Without
    either, a test forest asks, and an existing domain uses the region of its network.

.PARAMETER DomainCredential
    Existing domain: an account in Enterprise Admins and in the forest root's Domain Admins.
    New forest: the name and password its first administrator will have.
    Asked for when it is not given.

.PARAMETER JoinCredential
    A lesser account for joining the web servers to the domain, so the password of the first
    one is never sent to them. Default is DomainCredential.

.PARAMETER BackupPassword
    Protects the backups of both CA keys. 16 characters or more. Keep it: nothing here does.
    Asked for when it is not given.

.PARAMETER ConfigPath
    The estate file. Default is PkiEstate.psd1 in the folder above.

.PARAMETER Force
    Answers YES to every question.

.EXAMPLE
    .\azure\Deploy-PkiAzure.ps1 -WhatIf
    Prints the plan. Signs in to nothing and changes nothing.

.EXAMPLE
    .\azure\Deploy-PkiAzure.ps1 -NewTestForest

.EXAMPLE
    .\azure\Deploy-PkiAzure.ps1
    Builds into the domain and subnet named in the estate file.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$NewTestForest,

    [string]$Location,

    [pscredential]$DomainCredential,

    [pscredential]$JoinCredential,

    [securestring]$BackupPassword,

    [string]$ConfigPath,

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$package = Split-Path -Parent $PSScriptRoot
. (Join-Path $package 'PkiCommon.ps1')
$script:PkiForce = [bool]$Force
if (-not $ConfigPath) { $ConfigPath = Join-Path $package 'PkiEstate.psd1' }

$estate   = Import-PkiEstate -Path $ConfigPath
if ($Location -and $estate.Azure -is [hashtable]) { $estate.Azure.Location = ($Location -replace '\s').ToLowerInvariant() }
$problems = @(Get-PkiAzureProblem -Estate $estate -NewTestForest:$NewTestForest)
if ($problems -and -not $WhatIfPreference) { throw "The Azure section of the estate file has $($problems.Count) problem(s):`n  $($problems -join "`n  ")" }

$azure   = $estate.Azure
$root    = $estate.RootCA.ComputerName
$issuing = $estate.IssuingCA.ComputerName
$web     = @($estate.Web.Servers | ForEach-Object { $_.Name })
$pki     = $estate.IssuingCA.Folder

$script:Keys    = @{}
$script:Kits    = @{}
$script:Done    = @()
$script:Where   = @{}
$ownServers     = $azure.Servers -eq 'Existing'
# Files from before there was a choice do not have it.
$keyType        = 'RSA'
if ($estate.Crypto.KeyType) { $keyType = $estate.Crypto.KeyType }
$script:Waiting = New-Object System.Collections.Generic.List[string]

#region Talking to the machines

function Get-VmGroup {
    param([string]$Vm)
    if ($Vm -eq $root) { $azure.RootResourceGroup } else { $azure.ResourceGroup }
}

function Get-VmRegion {
    # Servers somebody else built do not have to be in one region.
    param([string]$Vm)
    if (-not $ownServers) { return $azure.Location }
    if (-not $script:Where[$Vm]) { $script:Where[$Vm] = (Get-AzVM -ResourceGroupName (Get-VmGroup $Vm) -Name $Vm).Location }
    $script:Where[$Vm]
}

function ConvertFrom-Secure {
    param([securestring]$Value)
    (New-Object System.Management.Automation.PSCredential 'x', $Value).GetNetworkCredential().Password
}

function Protect-ForVm {
    # Encrypts one password so that only this machine can read it, during this run only.
    param([string]$Vm, [securestring]$Value)
    $key = New-Object System.Security.Cryptography.RSAParameters
    $key.Modulus  = [Convert]::FromBase64String($script:Keys[$Vm].Modulus)
    $key.Exponent = [Convert]::FromBase64String($script:Keys[$Vm].Exponent)
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsa.PersistKeyInCsp = $false
        $rsa.ImportParameters($key)
        [Convert]::ToBase64String($rsa.Encrypt([Text.Encoding]::UTF8.GetBytes((ConvertFrom-Secure $Value)), $true))
    } finally { $rsa.Dispose() }
}

function Send-VmRequest {
    # One Run Command, one reply. The command is removed again, because Azure allows 25 on a
    # machine and keeps their text until then.
    param([string]$Vm, [hashtable]$Request, [int]$Minutes = 30, [switch]$AllowFailure)
    $json  = $Request | ConvertTo-Json -Depth 5 -Compress
    $text  = $script:RemoteScript.Replace('@@REQUEST@@', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)))
    $group = Get-VmGroup $Vm
    $name  = "pki-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    try {
        Set-AzVMRunCommand -ResourceGroupName $group -VMName $Vm -RunCommandName $name -Location (Get-VmRegion $Vm) `
            -SourceScript $text -TimeoutInSecond (60 * ($Minutes + 5)) | Out-Null
        $view = (Get-AzVMRunCommand -ResourceGroupName $group -VMName $Vm -RunCommandName $name -Expand InstanceView).InstanceView
    } finally {
        Remove-AzVMRunCommand -ResourceGroupName $group -VMName $Vm -RunCommandName $name -ErrorAction SilentlyContinue | Out-Null
    }
    $line = @("$($view.Output)" -split '\r?\n' | Where-Object { $_.StartsWith('PKI-REPLY:') })
    if (-not $line) { throw "$Vm did not answer $($Request.Action). State: $($view.ExecutionState). $($view.ExecutionMessage) $($view.Error)" }
    $reply = $line[-1].Substring(10) | ConvertFrom-Json
    if ($reply.Note) { Write-Host "  ${Vm}: $($reply.Note)" -ForegroundColor Yellow }
    if (-not $reply.Ok -and -not $AllowFailure) {
        $message = "$Vm, $($Request.Action) $($Request.Script): $($reply.Error)"
        if ($reply.Tail) { $message += "`n--- the last lines on $Vm`n$($reply.Tail)" }
        throw $message
    }
    $reply
}

function Connect-Vm {
    # Waits until the machine answers, and gets the key that passwords are encrypted to.
    param([string]$Vm, [switch]$Again)
    if ($script:Keys[$Vm] -and -not $Again) { return }
    if ($Vm -eq $root) { Start-Root }
    for ($try = 1; ; $try++) {
        $asked = (Get-Date).ToUniversalTime()
        try { $reply = Send-VmRequest $Vm @{ Action = 'Key' } -Minutes 5; break }
        catch {
            if ($try -ge 10) { throw }
            Write-Host "  $Vm is not answering yet."
            Start-Sleep -Seconds 30
        }
    }
    if ($reply.Name -ne $Vm) { throw "$Vm answered as $($reply.Name)." }
    # Every date the root signs comes from its clock, and nobody is there to look at it.
    $answered = (Get-Date).ToUniversalTime()
    $clock    = [datetime]::Parse("$($reply.UtcNow)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal')
    if ($clock -lt $asked.AddMinutes(-5) -or $clock -gt $answered.AddMinutes(5)) { throw "The clock on $Vm says $($clock.ToString('u')). Here it is $($answered.ToString('u'))." }
    $script:Keys[$Vm] = $reply
}

function Restart-Machine {
    param([string]$Vm)
    Write-Host "  Restarting $Vm."
    Restart-AzVM -ResourceGroupName (Get-VmGroup $Vm) -Name $Vm | Out-Null
    Connect-Vm $Vm -Again
}

function Send-Package {
    # A zip, in pieces, checked against its hash on arrival.
    param([string]$Vm, [byte[]]$Bytes, [string]$Target)
    Connect-Vm $Vm
    $sha  = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-', '') } finally { $sha.Dispose() }
    $size  = 24KB
    $count = [int][math]::Ceiling($Bytes.Length / $size)
    $id    = [guid]::NewGuid().ToString('N')
    for ($i = 0; $i -lt $count; $i++) {
        $start = $i * $size
        $reply = Send-VmRequest $Vm @{
            Action = 'Receive'; Id = $id; Index = $i; Count = $count; Sha256 = $hash; Target = $Target
            Data   = [Convert]::ToBase64String($Bytes, $start, [math]::Min($size, $Bytes.Length - $start))
        }
    }
    $reply.Files
}

function Receive-Package {
    param([string]$Vm, [string[]]$Path)
    Connect-Vm $Vm
    $id     = [guid]::NewGuid().ToString('N')
    $stream = New-Object IO.MemoryStream
    $i      = 0
    do {
        $reply = Send-VmRequest $Vm @{ Action = 'Send'; Id = $id; Index = $i; Path = $Path }
        $piece = [Convert]::FromBase64String($reply.Data)
        $stream.Write($piece, 0, $piece.Length)
        $i++
    } while ($i -lt $reply.Count)
    $bytes = $stream.ToArray()
    $sha   = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
    if ($hash -ne $reply.Sha256) { throw "What came from $Vm is not what was sent." }
    , $bytes
}

function Copy-BetweenVm {
    # The carry. The two machines never see each other: the files come here and go on from
    # here. Only requests, certificates and revocation lists travel, all of them public.
    param([string]$From, [string[]]$Path, [string]$To, [string]$Target)
    $files = Send-Package -Vm $To -Bytes (Receive-Package -Vm $From -Path $Path) -Target $Target
    Write-Host "  $From to ${To}: $($files -join ', ')"
}

function Send-Kit {
    # The phase scripts, the estate file and the templates. Once for each machine in a run.
    param([string]$Vm)
    if ($script:Kits[$Vm]) { return }
    if (-not $script:KitBytes) {
        $folder = Join-Path ([IO.Path]::GetTempPath()) "pki-kit-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $folder 'kit/templates') -Force | Out-Null
        try {
            Get-ChildItem -Path $package -Filter '*.ps1' -File | Copy-Item -Destination (Join-Path $folder 'kit')
            Copy-Item -LiteralPath $ConfigPath -Destination (Join-Path $folder 'kit/PkiEstate.psd1')
            Get-ChildItem -Path (Join-Path $package 'templates') -Filter '*.json' -File -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $folder 'kit/templates')
            $zip = Join-Path $folder 'kit.zip'
            Compress-Archive -Path (Join-Path $folder 'kit/*') -DestinationPath $zip
            $script:KitBytes = [IO.File]::ReadAllBytes($zip)
        } finally { Remove-Item -LiteralPath $folder -Recurse -Force }
    }
    Send-Package -Vm $Vm -Bytes $script:KitBytes -Target 'Kit' | Out-Null
    $script:Kits[$Vm] = $true
}

function Invoke-Phase {
    # Runs one of the phase scripts on one machine.
    param(
        [string]$Vm,
        [string]$Script,
        [hashtable]$With = @{},
        [ValidateSet('System', 'LocalAdmin', 'Domain')][string]$RunAs,
        [int]$Minutes = 45,
        [switch]$Backup,
        [switch]$RefreshPolicy,
        [switch]$AllowFailure
    )
    Connect-Vm $Vm
    Send-Kit $Vm
    Write-Host "  ${Vm}: $Script $(($With.Keys | Where-Object { $_ -ne 'Force' } | ForEach-Object { "-$_ $($With[$_])" }) -join ' ')"
    $request = @{
        Action = 'Run'; Id = [guid]::NewGuid().ToString('N'); Script = $Script; Arguments = $With
        RunAs = $RunAs; Minutes = $Minutes; RefreshPolicy = [bool]$RefreshPolicy
    }
    if ($RunAs -eq 'LocalAdmin') {
        # What to fall back on. On a server somebody else built, their accounts stay untouched.
        $request.UserName = $azure.LocalAdminName
        if ($ownServers) { $request.UserName = 'pkirun' }
    }
    if ($RunAs -eq 'Domain') {
        $request.UserName = $script:DomainUser
        $request.Password = Protect-ForVm $Vm $DomainCredential.Password
    }
    if ($Backup) { $request.BackupPassword = Protect-ForVm $Vm $BackupPassword }
    Send-VmRequest $Vm $request -Minutes ($Minutes + 5) -AllowFailure:$AllowFailure
}

function Test-Phase {
    # The verify phase. Prints everything that is not a pass and returns whether it passed.
    param([string]$Phase, [string]$Vm, [string]$RunAs, [int]$Tries = 1, [switch]$RefreshPolicy)
    for ($try = 1; $try -le $Tries; $try++) {
        $reply  = Invoke-Phase $Vm 'Test-PkiEstate.ps1' @{ Phase = $Phase } -RunAs $RunAs -RefreshPolicy:$RefreshPolicy
        $failed = @($reply.Output | Where-Object { $_.Result -eq 'Fail' })
        if (-not $failed) { break }
        if ($try -lt $Tries) { Write-Host '  Not there yet. Waiting for policy and replication.'; Start-Sleep -Seconds 120 }
    }
    foreach ($item in $reply.Output) {
        $colour = 'Yellow'
        if ($item.Result -eq 'Fail') { $colour = 'Red' }
        Write-Host "    $($item.Result)  $($item.Check): $($item.Detail)" -ForegroundColor $colour
    }
    $script:Look = @($reply.Output | Where-Object { $_.Result -eq 'Look' })
    $script:Report.Add([pscustomobject]@{ Phase = $Phase; Machine = $Vm; Checks = $reply.Total; Failed = $failed.Count })
    if ([int]$reply.Total -eq 0) { throw "The $Phase checks on $Vm reported nothing." }
    -not $failed
}

#endregion

#region The root's power and lock

function Get-VmPower {
    param([string]$Vm)
    $status = Get-AzVM -ResourceGroupName (Get-VmGroup $Vm) -Name $Vm -Status -ErrorAction SilentlyContinue
    "$(@($status.Statuses | Where-Object { $_.Code -like 'PowerState/*' } | Select-Object -First 1).Code)" -replace '^PowerState/', ''
}

function Start-Root {
    if ((Get-VmPower $root) -ne 'running') {
        Write-Host "  Starting $root."
        Start-AzVM -ResourceGroupName $azure.RootResourceGroup -Name $root | Out-Null
    }
}

function Stop-Root {
    # Without -StayProvisioned this also deallocates.
    Stop-AzVM -ResourceGroupName $azure.RootResourceGroup -Name $root -Force | Out-Null
    $power = Get-VmPower $root
    if ($power -ne 'deallocated') { throw "$root is '$power', not deallocated. Stop it in the portal now." }
    Write-Host "  $root is shut down and deallocated." -ForegroundColor Green
}

function Close-Root {
    # Blocks export of both disks, then a read-only lock, which also blocks starting the VM.
    foreach ($disk in Get-AzDisk -ResourceGroupName $azure.RootResourceGroup) {
        $disk.NetworkAccessPolicy = 'DenyAll'
        $disk.PublicNetworkAccess = 'Disabled'
        Update-AzDisk -ResourceGroupName $azure.RootResourceGroup -DiskName $disk.Name -Disk $disk | Out-Null
    }
    try {
        New-AzResourceLock -LockName 'pki-root-offline' -LockLevel ReadOnly -ResourceGroupName $azure.RootResourceGroup -Force `
            -LockNotes 'Root CA. Remove only for the yearly revocation list or a renewal.' | Out-Null
        Write-Host "  $($azure.RootResourceGroup) is locked read-only." -ForegroundColor Green
    } catch {
        $script:Waiting.Add("Lock $($azure.RootResourceGroup) read-only. This account may not create locks: $($_.Exception.Message)")
    }
}

#endregion

#region Steps

function Save-Step {
    param([string]$Id)
    $script:Done += $Id
    $group = Get-AzResourceGroup -Name $azure.ResourceGroup
    Update-AzTag -ResourceId $group.ResourceId -Tag @{ 'vcio-pki-steps' = ($script:Done -join ','); 'vcio-pki-domain' = $script:Kind; 'vcio-pki-key' = $keyType; 'vcio-pki-location' = $azure.Location } -Operation Merge | Out-Null
}

function New-RandomSecret {
    $bytes  = New-Object byte[] 24
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    [Convert]::ToBase64String($bytes) + 'aA1!'
}

function New-AzureEstate {
    foreach ($vm in @($root, $issuing) + $web) {
        if (Get-AzVM -ResourceGroupName (Get-VmGroup $vm) -Name $vm -ErrorAction SilentlyContinue) {
            throw "$vm already exists, but this rollout did not finish creating the machines. Delete $($azure.ResourceGroup) and $($azure.RootResourceGroup), then start again. Nothing has been changed in the domain."
        }
    }
    foreach ($group in $azure.ResourceGroup, $azure.RootResourceGroup) {
        if (-not (Get-AzResourceGroup -Name $group -ErrorAction SilentlyContinue)) { New-AzResourceGroup -Name $group -Location $azure.Location | Out-Null }
    }
    $passwords = @{}
    foreach ($vm in @($root, $issuing) + $web) { $passwords[$vm] = New-RandomSecret }
    $parameters = @{
        location              = $azure.Location
        resourceGroupName     = $azure.ResourceGroup
        rootResourceGroupName = $azure.RootResourceGroup
        vmSize                = $azure.VmSize
        imageSku              = $azure.ImageSku
        dataDiskGB            = [int]$azure.DataDiskGB
        diskType              = $azure.DiskType
        rootName              = $root
        issuingName           = $issuing
        issuingAddress        = $azure.IssuingAddress
        webServers            = @($estate.Web.Servers | ForEach-Object { @{ name = $_.Name; address = $_.Address } })
        localAdminName        = $azure.LocalAdminName
        localPasswords        = $passwords
    }
    if ($NewTestForest) {
        $parameters.newForest               = $true
        $parameters.domainControllerName    = $azure.TestForest.ComputerName
        $parameters.domainControllerAddress = $azure.TestForest.Address
        $parameters.networkPrefix           = $azure.TestForest.NetworkPrefix
        $parameters.domainAdminName         = $DomainCredential.UserName
        $parameters.domainAdminPassword     = ConvertFrom-Secure $DomainCredential.Password
        $parameters.deployBastion           = [bool]$azure.TestForest.Bastion
    } else {
        $parameters.subnetId   = $azure.SubnetId
        $parameters.dnsServers = @($azure.DnsServers | ForEach-Object { "$_" })
    }
    $deployment = New-AzSubscriptionDeployment -Name "pki-$(Get-Date -Format yyyyMMddHHmmss)" -Location $azure.Location `
        -TemplateFile (Join-Path $PSScriptRoot 'main.bicep') -TemplateParameterObject $parameters -SkipTemplateParameterPrompt
    if ($deployment.ProvisioningState -ne 'Succeeded') { throw "The Azure deployment ended as $($deployment.ProvisioningState)." }
}

function Get-ServerProblem {
    # Servers somebody else built. Reads only, before anything is changed on them.
    $cards = @(Get-AzNetworkInterface)
    $fixed = @{ $issuing = $azure.IssuingAddress }
    foreach ($server in $estate.Web.Servers) { $fixed[$server.Name] = $server.Address }
    foreach ($vm in @($root, $issuing) + $web) {
        $group = Get-VmGroup $vm
        $found = Get-AzVM -ResourceGroupName $group -Name $vm -ErrorAction SilentlyContinue
        if (-not $found) { "There is no $vm in $group."; continue }
        if ("$($found.StorageProfile.OsDisk.OsType)" -ne 'Windows') { "$vm does not run Windows." }
        if ($vm -ne $root -and (Get-VmPower $vm) -ne 'running') { "$vm is not running." }
        $card = @($cards | Where-Object { $_.VirtualMachine.Id -eq $found.Id })
        if ($fixed[$vm] -and $fixed[$vm] -notin @($card.IpConfigurations.PrivateIpAddress)) { "$vm does not have the address $($fixed[$vm]) from the estate file." }
        if ($vm -eq $root) {
            if (@($card.IpConfigurations.PublicIpAddress | Where-Object { $_ })) { "$vm has a public address. A root must not be reachable from the internet." }
            # That account gets a new password at every step, which would lock the owner out.
            if ("$($found.OSProfile.AdminUsername)" -eq 'pkirun') { "The administrator $vm was built with is called pkirun. The scripts make an account with that name and remove it at the end. Rename yours first." }
        }
    }
    $company = @(Get-AzVM -ResourceGroupName $azure.RootResourceGroup | Where-Object { $_.Name -ne $root })
    if ($company) { "$($azure.RootResourceGroup) also holds $($company.Name -join ', '). It is locked at the end, so $root has to be alone in it." }
}

function Test-PolicyReach {
    # Whether the policies reach the web servers, so that one of them can stand in for a client.
    $target = $estate.Directory.GpoLinkTarget
    if ($target -notmatch '^(OU|CN)=') { return $true }
    -not $ownServers -and $azure.ServerOU -and ($azure.ServerOU -eq $target -or $azure.ServerOU -like "*,$target")
}

function Test-PathOut {
    # Whether Azure has a way from the subnet to an address, as far as the settings show it.
    param([string]$Address, $Network, $Subnet)
    $known = @($Network.AddressSpace.AddressPrefixes) + @($Network.VirtualNetworkPeerings | ForEach-Object { $_.PeeredRemoteAddressSpace.AddressPrefixes; $_.RemoteVirtualNetworkAddressSpace.AddressPrefixes })
    if ($Network.Subnets | Where-Object { $_.Name -eq 'GatewaySubnet' }) { return $true }
    if ($Network.VirtualNetworkPeerings | Where-Object { $_.UseRemoteGateways }) { return $true }
    if ($Subnet.RouteTable.Id) {
        $part  = $Subnet.RouteTable.Id -split '/'
        $table = Get-AzRouteTable -ResourceGroupName $part[4] -Name $part[8] -ErrorAction SilentlyContinue
        if (-not $table) { return $true }
        $known += @($table.Routes | Where-Object { $_.NextHopType -ne 'None' } | ForEach-Object { $_.AddressPrefix })
    }
    [bool](@($known | Where-Object { $_ -match '^[\d.]+/\d+$' -and $_ -ne '0.0.0.0/0' }) | Where-Object { Test-PkiAddressInPrefix -Address $Address -Prefix $_ -Any })
}

function Get-NetworkProblem {
    # The subnet that is supposed to reach the domain. Reads only, before anything is created.
    $part   = $azure.SubnetId -split '/'
    $vnetId = $part[0..8] -join '/'
    if ($part[2] -ne $azure.SubscriptionId) { return 'Azure.SubnetId is in another subscription. A machine can only use a virtual network in its own. Peer a network in this subscription to that one, and use a subnet of it.' }
    $vnet = Get-AzVirtualNetwork -ResourceGroupName $part[4] -Name $part[8] -ErrorAction SilentlyContinue
    if (-not $vnet) { return "The virtual network $vnetId does not exist, or this account cannot read it." }
    if (-not $azure.Location) { $azure.Location = $vnet.Location }
    if ($vnet.Location -ne $azure.Location) { "$($vnet.Name) is in $($vnet.Location), and Azure.Location says $($azure.Location). They have to be the same." }
    $subnet = @($vnet.Subnets | Where-Object { $_.Name -eq $part[10] })[0]
    if (-not $subnet) { return "$($vnet.Name) has no subnet named $($part[10])." }

    foreach ($address in @($azure.IssuingAddress) + @($estate.Web.Servers | ForEach-Object { $_.Address })) {
        $prefixes = @($subnet.AddressPrefix | Where-Object { $_ -notmatch ':' })
        if (-not ($prefixes | Where-Object { Test-PkiAddressInPrefix -Address $address -Prefix $_ })) { "$address cannot be used in $($subnet.Name) ($($prefixes -join ', '))."; continue }
        if (-not (Test-AzPrivateIPAddressAvailability -VirtualNetwork $vnet -IPAddress $address).Available) { "$address is already in use in $($vnet.Name)." }
    }
    # With nothing set, Azure's own DNS answers, and it has never heard of the domain.
    $dns = @($azure.DnsServers) + @($vnet.DhcpOptions.DnsServers | Where-Object { $_ })
    if (-not $dns -and -not $azure.AzureDns) {
        "$($vnet.Name) uses Azure's own DNS, which cannot find the domain. Put the addresses of DNS servers that know it in Azure.DnsServers, or set them on the virtual network. If a DNS Private Resolver forwards the domain, set Azure.AzureDns."
    }
    if ($azure.DnsServers) { $dns = @($azure.DnsServers) }
    foreach ($address in $dns) {
        if (-not (Test-PathOut -Address $address -Network $vnet -Subnet $subnet)) {
            Write-Warning "$address is not in $($vnet.Name) or a network joined to it, and nothing found here says how to get there: no gateway and no route on $($subnet.Name). With a VPN on a virtual machine, the subnet needs a route table that sends the on-premises addresses to it. It is tested for real before anything joins the domain."
        }
    }
    if ($subnet.DefaultOutboundAccess -eq $false -and -not $subnet.NatGateway -and -not $subnet.RouteTable) {
        Write-Warning "$($subnet.Name) is a private subnet with no NAT gateway and no route table. Run Command needs a way out to Azure on port 443."
    }
}

function Select-Location {
    # The region of a test forest. Offers the ones this subscription already has networks in.
    $known   = @((Get-AzLocation).Location)
    $used    = @(Get-AzVirtualNetwork | Group-Object Location | Sort-Object Count -Descending)
    $default = ''
    if ($used) { $default = $used[0].Name }
    if ($script:PkiForce) {
        if (-not $default) { throw 'Give the region with -Location. This subscription has no network to take it from.' }
        return $default
    }
    Write-Host ''
    Write-Host 'Which Azure region?' -ForegroundColor Yellow
    foreach ($region in $used) { Write-Host "  $($region.Name)  you have $($region.Count) network(s) there" }
    $prompt = 'Region, for example westus2'
    if ($default) { $prompt = "Region. Press Enter for $default" }
    while ($true) {
        $answer = ("$(Read-Host $prompt)" -replace '\s').ToLowerInvariant()
        if (-not $answer) { $answer = $default }
        if ($answer -and $answer -in $known) { return $answer }
        Write-Host "  '$answer' is not a region this subscription can use."
    }
}

function Select-VmSize {
    # A subscription cannot have every size in every region, and Azure only says so halfway
    # through a deployment. Takes the size in the estate file, or the first similar one that is
    # offered with enough vCPUs left. All of these have 8 GB and no temporary disk.
    param([int]$Machines)
    $wanted = @(@($azure.VmSize) + 'Standard_D2s_v5', 'Standard_D2as_v5', 'Standard_B2s_v2', 'Standard_B2as_v2' | Select-Object -Unique)
    $usage  = @(Get-AzVMUsage -Location $azure.Location)
    $free   = { param($name) $line = @($usage | Where-Object { $_.Name.Value -eq $name })[0]; if ($line) { $line.Limit - $line.CurrentValue } else { [int]::MaxValue } }
    $skus   = @(Get-AzComputeResourceSku -Location $azure.Location | Where-Object { $_.ResourceType -eq 'virtualMachines' -and $_.Name -in $wanted })
    $why    = foreach ($size in $wanted) {
        $sku = @($skus | Where-Object { $_.Name -eq $size })[0]
        if (-not $sku -or ($sku.Restrictions | Where-Object { "$($_.Type)" -eq 'Location' })) { "$size is not offered to this subscription."; continue }
        $cores = $Machines * [int]($sku.Capabilities | Where-Object { $_.Name -eq 'vCPUs' }).Value
        $left  = [math]::Min((& $free 'cores'), (& $free $sku.Family))
        if ($left -lt $cores) { "$size needs $cores vCPUs for $Machines servers, and $left are free."; continue }
        if ($size -ne $azure.VmSize) { Write-Host "  $($azure.VmSize) cannot be used in $($azure.Location). Using $size, which is similar." -ForegroundColor Yellow }
        $azure.VmSize = $size
        return
    }
    # Servers for a domain you already have go where its network is.
    $advice = 'Ask for more vCPUs in the portal, under Quotas. Stopped servers count too, until they are deleted.'
    if ($NewTestForest) { $advice = "Try another region with -Location. Or: $advice" }
    throw "No suitable server size in $($azure.Location). Nothing has been created. $advice`n  $($why -join "`n  ")"
}

function Get-AccountProblem {
    # What can be said about the domain account without asking the domain.
    param([pscredential]$Account)
    if (-not $NewTestForest) {
        if ($Account.UserName -notmatch '[\\@]') { 'Give the domain account as DOMAIN\name or name@domain.' }
        return
    }
    if ($Account.UserName -match '[\\@]') { 'Give a name without a domain.' }
    if ($Account.UserName -in 'administrator', 'admin', 'user', 'guest', 'root') { "Azure does not accept '$($Account.UserName)' as the name of a new administrator. Use a plain name that is not one of the usual ones." }
    if ('01' -notin $script:Done) {
        $text  = ConvertFrom-Secure $Account.Password
        $kinds = @('[a-z]', '[A-Z]', '[0-9]', '[^a-zA-Z0-9]' | Where-Object { $text -cmatch $_ }).Count
        if ($text.Length -lt 12 -or $text.Length -gt 123 -or $kinds -lt 3) { 'The password needs 12 characters or more, with three of these: lower case, upper case, number, symbol.' }
    }
}

function Read-DomainAccount {
    # Asks until the answer can be right. Sets the name the domain knows it by.
    param([pscredential]$Account)
    $given = $Account
    while ($true) {
        if (-not $given) {
            $prompt = 'An account in Enterprise Admins and Domain Admins, as DOMAIN\name'
            if ($NewTestForest) {
                $prompt = 'The first administrator of the new test forest. A name without a domain'
                if ('01' -in $script:Done) { $prompt = 'The administrator of the test forest, with the name and password you gave when it was made' }
            }
            $Account = Get-Credential -Message $prompt
            if (-not $Account) { throw 'Stopped by the operator. Nothing after this point was run.' }
        }
        $problem = @(Get-AccountProblem $Account)
        if (-not $problem -and -not $given -and $NewTestForest -and '01' -notin $script:Done) {
            # A new password, so a typo in it would only show when it is needed again.
            if (-not (Test-PkiSamePassword $Account.Password (Read-Host "The password of $($Account.UserName) again" -AsSecureString))) { $problem = @('The two passwords are different.') }
        }
        if (-not $problem) { break }
        if ($given) { throw ($problem -join ' ') }
        Write-Host "  $($problem -join ' ') Try again." -ForegroundColor Red
    }
    $script:DomainUser = $Account.UserName
    if ($NewTestForest) { $script:DomainUser = "$($estate.Directory.NetBiosName)\$($Account.UserName)" }
    $Account
}

function Confirm-DomainAccount {
    # Asks the domain. Without this a wrong password shows up many minutes later.
    for ($try = 1; ; $try++) {
        Connect-Vm $issuing
        $reply = Send-VmRequest $issuing @{ Action = 'CheckUser'; UserName = $script:DomainUser; Password = (Protect-ForVm $issuing $DomainCredential.Password) } -Minutes 5
        if ($reply.Valid) { Write-Host "  $($script:DomainUser) is accepted by the domain."; return }
        if ($reply.Code -notin 0, 1326) { throw "The domain does not accept $($script:DomainUser): $($reply.Message)" }
        if (-not $askedForAccount -or $try -ge 4) { throw "The name or the password of $($script:DomainUser) is wrong. Nothing was changed." }
        Write-Host "  The domain says the name or the password of $($script:DomainUser) is wrong. Try again." -ForegroundColor Red
        $script:DomainCredential = Read-DomainAccount
    }
}

function New-TestForest {
    $dc = $azure.TestForest.ComputerName
    Connect-Vm $dc
    Send-VmRequest $dc @{
        Action = 'Promote'; Domain = $estate.Directory.DnsName; NetBiosName = $estate.Directory.NetBiosName
        Password = Protect-ForVm $dc $DomainCredential.Password
    } -Minutes 45 | Out-Null
    Restart-Machine $dc
    Send-VmRequest $dc @{ Action = 'ForestReady'; GroupPath = $estate.Directory.GroupPath } -Minutes 30 | Out-Null
}

function Initialize-Machine {
    # Drive letters come from the paths in the estate file.
    $data = @($estate.RootCA.Folder, $estate.IssuingCA.Folder, $estate.Web.Folder | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() })
    $move = @($estate.Transfer.RootExport, $estate.Transfer.SubExport | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() })
    foreach ($vm in @($root, $issuing) + $web) {
        $folder  = $data[2]
        if ($vm -eq $root) { $folder = $data[0] } elseif ($vm -eq $issuing) { $folder = $data[1] }
        $letters = @(@($folder) + $move | Where-Object { $_ -ne 'C' } | Select-Object -Unique)
        $request = @{ Action = 'Prepare'; Letters = $letters; Features = @() }
        # The issuing CA is where every directory change is made from, so the web servers
        # never see the domain account.
        if ($vm -eq $issuing) { $request.Features = 'RSAT-AD-PowerShell', 'GPMC', 'RSAT-DNS-Server' }
        Connect-Vm $vm
        Send-VmRequest $vm $request | Out-Null
        Write-Host "  $vm has its drives."
    }
}

function Test-DomainPath {
    # From a server in the subnet, because only that shows the VPN, the routes and the firewalls.
    param([string]$Vm)
    Connect-Vm $Vm
    $reply = Send-VmRequest $Vm @{ Action = 'Reach'; Domain = $estate.Directory.DnsName } -Minutes 30
    if (-not $reply.Servers) {
        throw "$Vm cannot find $($estate.Directory.DnsName). It asked $($reply.Dns -join ', ') and was not told about any domain controller. Check that each address is a DNS server that holds the zone of the domain, with the _msdcs records, and that the VPN, the routes in both directions and the firewalls let the subnet reach it on port 53. Then run the same command again."
    }
    if (-not $reply.Good) {
        throw "$Vm knows the domain controllers and cannot use any of them.`n  $($reply.Closed -join "`n  ")`nOpen those ports from the subnet to the domain controllers, and TCP 49152 to 65535 for RPC. Then run the same command again."
    }
    Write-Host "  $Vm reaches $($reply.Good)."
    foreach ($line in $reply.Closed) { Write-Warning "$line Windows may still choose it." }
}

function Join-Machine {
    if (-not $NewTestForest) { Test-DomainPath $issuing }
    foreach ($vm in @($issuing) + $web) {
        $credential = $DomainCredential
        $user       = $script:DomainUser
        if ($vm -ne $issuing -and $JoinCredential) { $credential = $JoinCredential; $user = $JoinCredential.UserName }
        Connect-Vm $vm
        $reply = Send-VmRequest $vm @{
            Action = 'Join'; Domain = $estate.Directory.DnsName; OU = $azure.ServerOU
            UserName = $user; Password = Protect-ForVm $vm $credential.Password
        }
        if (-not $reply.Already) { Restart-Machine $vm }
        Write-Host "  $vm is in $($estate.Directory.DnsName)."
    }
}

function Test-Readiness {
    if (-not (Test-Phase 'Readiness' $issuing 'Domain' -RefreshPolicy)) {
        throw 'The domain is not ready. Only the computer accounts have been added to it. Fix what failed above and run the same command again.'
    }
    # A missing backup share is dealt with later. Anything else marked Look is about something
    # already in this domain, and only its owner knows whether that is fine.
    if (-not $NewTestForest -and ($script:Look | Where-Object { $_.Check -ne 'Backup share' })) { Confirm-PkiOperator 'Read the lines marked Look above. They are about things already in this domain. Continue?' }
}

function Install-WebServer {
    foreach ($vm in $web) { Invoke-Phase $vm 'Invoke-PkiWebServer.ps1' @{ Step = 'Server' } -RunAs System | Out-Null }
    Invoke-Phase $issuing 'Invoke-PkiWebServer.ps1' @{ Step = 'RootFiles' } -RunAs Domain | Out-Null
    if (-not (Test-Phase 'WebServer' $issuing 'Domain' -Tries 3)) { throw 'The web servers do not pass. The issuing CA is not built on top of that.' }
}

function Install-Template {
    # From your own exports when there is one for every template. Otherwise made here, as
    # copies of the built-in ones. Templates that already exist are left as they are.
    $missing = @($estate.Templates | Where-Object { -not (Test-Path -LiteralPath (Join-Path (Join-Path $package 'templates') "$($_.Name).json")) })
    $how     = 'Import'
    if ($missing) { $how = 'Create' }
    Invoke-Phase $issuing 'Invoke-PkiTemplates.ps1' @{ Step = $how; Force = $true } -RunAs Domain | Out-Null
    for ($try = 1; $try -le 5; $try++) {
        # A new template can take a while to reach the domain controller the CA asks.
        $reply = Invoke-Phase $issuing 'Invoke-PkiTemplates.ps1' @{ Step = 'Publish' } -RunAs Domain -AllowFailure
        if ($reply.Ok) { break }
        if ($try -eq 5) { throw "The templates could not be published: $($reply.Error)" }
        Write-Host '  Waiting for the templates to replicate.'
        Start-Sleep -Seconds 60
    }
    Invoke-Phase $issuing 'Invoke-PkiTemplates.ps1' @{ Step = 'AutoEnroll' } -RunAs Domain | Out-Null
}

function Backup-IssuingAuthority {
    $reply = Invoke-Phase $issuing 'Test-PkiEstate.ps1' @{ Phase = 'Readiness' } -RunAs Domain
    if ($reply.Output | Where-Object { $_.Check -eq 'Backup share' }) {
        $script:Waiting.Add("Backup of the issuing CA: $($estate.Backup.Share) cannot be reached from $issuing. Create it, then run this same command again.")
        return $false
    }
    Invoke-Phase $issuing 'Invoke-PkiOperations.ps1' @{ Step = 'BackupIssuing' } -RunAs Domain -Backup | Out-Null
    $true
}

$steps = @(
    @{ Id = '01'; Title = $(if ($ownServers) { 'Use the servers you built' } else { 'Create the machines and networks (Bicep)' }); Run = { if (-not $ownServers) { New-AzureEstate } } }
    @{ Id = '02'; Title = "Create the test forest $($estate.Directory.DnsName)"; Skip = -not $NewTestForest; Run = { New-TestForest } }
    @{ Id = '03'; Title = 'Prepare drives and tools on every machine'; Run = { Initialize-Machine } }
    @{ Id = '04'; Title = "Join $issuing, $($web -join ' and ') to the domain"; Run = { Join-Machine } }
    @{ Id = '05'; Title = 'Check that the domain is ready, before anything but three computer accounts is added to it'; Run = { Test-Readiness } }
    # On its own, because a root can only be built once. A run that fails after it carries on.
    @{ Id = '06'; Title = "[P 2.1] Build the root on $root"; Run = { Invoke-Phase $root 'Invoke-PkiRoot.ps1' @{ Force = $true } -RunAs LocalAdmin | Out-Null } }
    @{ Id = '07'; Title = "[P 2.1] Verify the root and carry its certificate and revocation list to $issuing"; Run = {
            if (-not (Test-Phase 'Root' $root 'LocalAdmin')) { throw 'The root does not pass. Nothing is built on top of it.' }
            Copy-BetweenVm -From $root -Path "$($estate.Transfer.RootExport)\*.crt", "$($estate.Transfer.RootExport)\*.crl" -To $issuing -Target $estate.Transfer.RootExport
        }
    }
    @{ Id = '08'; Title = "[P 3.1] Point $($estate.Web.PkiHost) at the web servers"; Skip = (-not $NewTestForest -and $azure.DnsServer -eq 'None'); Run = {
            $server = $azure.DnsServer
            if ($NewTestForest) { $server = 'Nearest' }
            Invoke-Phase $issuing 'Invoke-PkiWebServer.ps1' @{ Step = 'Dns'; DnsServer = $server } -RunAs Domain | Out-Null
        }
    }
    @{ Id = '09'; Title = '[P 3.1] Build both web servers, place the root files, and verify'; Run = { Install-WebServer } }
    @{ Id = '10'; Title = "[P 4.1] Create the request on $issuing"; Run = { Invoke-Phase $issuing 'Invoke-PkiIssuing.ps1' @{ Step = 'Request'; Force = $true } -RunAs Domain | Out-Null } }
    @{ Id = '11'; Title = "[P 4.1] Carry the request to $root, sign it, and carry the certificate back"; Run = {
            Copy-BetweenVm -From $issuing -Path "$pki\CSR\$issuing.req" -To $root -Target "$($estate.RootCA.Folder)\CSR"
            Invoke-Phase $root 'Invoke-PkiIssuing.ps1' @{ Step = 'Sign'; Force = $true } -RunAs LocalAdmin | Out-Null
            Copy-BetweenVm -From $root -Path "$($estate.Transfer.RootExport)\*.crt", "$($estate.Transfer.RootExport)\*.crl" -To $issuing -Target "$pki\Certs\Root"
            Copy-BetweenVm -From $root -Path "$($estate.Transfer.SubExport)\$issuing.cer", "$($estate.Transfer.SubExport)\${issuing}chain.p7b" -To $issuing -Target "$pki\Certs\Sub"
        }
    }
    @{ Id = '12'; Title = "[P 4.1] Install the certificate and finish $issuing"; Run = { Invoke-Phase $issuing 'Invoke-PkiIssuing.ps1' @{ Step = 'Install'; Force = $true } -RunAs Domain | Out-Null } }
    @{ Id = '13'; Title = '[P 5.1] Create the enrolment groups'; Run = { Invoke-Phase $issuing 'Invoke-PkiTemplates.ps1' @{ Step = 'Groups' } -RunAs Domain | Out-Null } }
    @{ Id = '14'; Title = '[P 5.1] Certificate templates and automatic enrolment'; Run = { Install-Template } }
    @{ Id = '15'; Title = '[P 6.1] Distribute trust by policy'; Run = { Invoke-Phase $issuing 'Invoke-PkiOperations.ps1' @{ Step = 'Trust' } -RunAs Domain | Out-Null } }
    @{ Id = '16'; Title = "[P 6.1] Back up $issuing to $($estate.Backup.Share)"; Run = { Backup-IssuingAuthority } }
    @{ Id = '17'; Title = "[P 6.1] Back up $root to its own disk"; Run = { Invoke-Phase $root 'Invoke-PkiOperations.ps1' @{ Step = 'BackupRoot' } -RunAs LocalAdmin -Backup | Out-Null } }
    @{ Id = '18'; Title = 'Verify everything'; Always = $true; Run = {
            $good = @(
                if ('19' -notin $script:Done) { Test-Phase 'Root' $root 'LocalAdmin' }
                Test-Phase 'WebServer' $issuing 'Domain'
                Test-Phase 'Issuing' $issuing 'Domain' -Tries 3 -RefreshPolicy
                if ('14' -in $script:Done) {
                    Test-Phase 'Templates' $issuing 'Domain'
                    if ((Test-PolicyReach) -and ($estate.Templates | Where-Object { $_.Rights | Where-Object { $_.Account -eq 'Domain Computers' -and $_.Rights -contains 'Autoenroll' } })) {
                        Test-Phase 'Client' $web[0] 'System' -Tries 4 -RefreshPolicy
                    } elseif ($keyType -eq 'ML-DSA') {
                        $script:Waiting.Add("Try one computer in $($estate.Directory.GpoLinkTarget), with Windows 11 24H2 or later or Windows Server 2025, up to date: gpupdate /force, then request a certificate from one of the templates ($(@($estate.Templates | ForEach-Object { $_.Name }) -join ', ')), for a computer with certreq -enroll -machine and the name, then Test-PkiEstate.ps1 -Phase Client. With ML-DSA nothing enrols by itself, so it could not be checked.")
                    } else {
                        $script:Waiting.Add("Check one computer in $($estate.Directory.GpoLinkTarget): gpupdate /force, then Test-PkiEstate.ps1 -Phase Client. None of the servers here gets a certificate by itself, so it could not be checked.")
                    }
                }
                if ('16' -in $script:Done) { Test-Phase 'Operations' $issuing 'Domain' }
            )
            $script:AllPassed = $false -notin $good
        }
    }
    @{ Id = '19'; Title = "Shut down and deallocate $root, and lock it"; Run = {
            Send-VmRequest $root @{ Action = 'Cleanup' } | Out-Null
            $script:Keys.Remove($root)
            Stop-Root
            Close-Root
        }
    }
)

#endregion

if ($WhatIfPreference) {
    $where = $azure.Location
    if (-not $where) { $where = 'in the region of the virtual network'; if ($NewTestForest) { $where = 'in the region you choose at the start' } }
    Write-Host "Subscription $($azure.SubscriptionId), $where. Root in $($azure.RootResourceGroup), the rest in $($azure.ResourceGroup)."
    foreach ($step in $steps | Where-Object { -not $_.Skip }) { Write-Host "$($step.Id)  $($step.Title)" }
    if ($problems) { Write-Host "`nBefore this can run, the estate file needs:`n  $($problems -join "`n  ")" -ForegroundColor Yellow }
    return
}

foreach ($module in 'Az.Accounts', 'Az.Compute', 'Az.Network', 'Az.Resources') {
    if (-not (Get-Module -ListAvailable -Name $module)) { throw "The $module module is not installed. Install-Module Az -Scope CurrentUser" }
}
if (-not (Get-Command bicep -ErrorAction SilentlyContinue)) { throw 'The Bicep CLI is not on the path. Az PowerShell needs it to deploy a .bicep file. winget install Microsoft.Bicep' }

$kind = "into the existing domain $($estate.Directory.DnsName)"
if ($NewTestForest) { $kind = "with a new test forest, $($estate.Directory.DnsName)" }
Write-Host "Two-tier PKI on Azure, $kind" -ForegroundColor Cyan

if (-not (Get-AzContext)) { Connect-AzAccount | Out-Null }
Set-AzContext -Subscription $azure.SubscriptionId | Out-Null

$tag = (Get-AzResourceGroup -Name $azure.ResourceGroup -ErrorAction SilentlyContinue).Tags
$script:Kind = 'existing'
if ($NewTestForest) { $script:Kind = 'test' }
if ($tag -and $tag['vcio-pki-steps']) {
    $script:Done = @($tag['vcio-pki-steps'] -split ',')
    if ($tag['vcio-pki-domain'] -ne $script:Kind) { throw "The rollout in $($azure.ResourceGroup) was started $(if ($NewTestForest) { 'without' } else { 'with' }) -NewTestForest. Run it the same way." }
    # Without this, a second PKI pointed at the group of the first would be taken for finished.
    $before = 'RSA'
    if ($tag['vcio-pki-key']) { $before = $tag['vcio-pki-key'] }
    if ($before -ne $keyType) { throw "The PKI in $($azure.ResourceGroup) was built with $before keys, and these answers say $keyType. A CA cannot be switched. Give the $keyType one its own resource groups, server names and web address." }
}

if ('01' -in $script:Done) {
    # The machines exist, so where they are is settled.
    $azure.Location = $tag['vcio-pki-location']
} else {
    if ($NewTestForest) {
        if (-not $azure.Location) { $azure.Location = Select-Location }
        # The free tier is only in some regions. https://learn.microsoft.com/azure/bastion/bastion-sku-comparison
        $bastion = @('brazilsouth', 'canadacentral', 'canadaeast', 'centralus', 'eastus2', 'mexicocentral', 'northcentralus', 'westcentralus', 'westus'
            'francecentral', 'germanywestcentral', 'italynorth', 'northeurope', 'norwayeast', 'spaincentral', 'swedencentral', 'switzerlandnorth', 'uksouth', 'ukwest', 'westeurope'
            'australiacentral', 'australiaeast', 'australiasoutheast', 'centralindia', 'eastasia', 'japaneast', 'japanwest', 'koreacentral', 'koreasouth', 'southindia', 'southeastasia'
            'southafricanorth', 'uaenorth')
        if ($azure.TestForest.Bastion -and $azure.Location -notin $bastion) {
            $azure.TestForest.Bastion = $false
            Write-Host "  $($azure.Location) does not have the free Bastion, so there is no browser sign-in to the servers. The build does not need it."
        }
    } elseif ($ownServers) {
        $found = @(Get-ServerProblem)
        if ($found) { throw "The servers are not ready. Nothing has been changed on them.`n  $($found -join "`n  ")" }
        $azure.Location = Get-VmRegion $issuing
        $script:Waiting.Add("Check the network of $root yourself. You built it, and it should accept nothing and reach only Azure on port 443.")
    } else {
        $found = @(Get-NetworkProblem)
        if ($found) { throw "The network is not ready. Nothing has been created.`n  $($found -join "`n  ")" }
    }
    if (-not $ownServers) {
        $count = 2 + $web.Count
        if ($NewTestForest) { $count++ }
        Select-VmSize -Machines $count
    }
}

$askedForAccount = -not $DomainCredential
$DomainCredential = Read-DomainAccount $DomainCredential
$BackupPassword = Read-PkiBackupPassword -Password $BackupPassword

if ($script:Done) { Write-Host "Already finished: $($script:Done -join ', ')" }
$changes = 'It changes the forest: a new enterprise CA, certificate templates, two groups, a DNS record and two group policies linked at ' + $estate.Directory.GpoLinkTarget + '. Computers, users and domain controllers there will then enrol for certificates by themselves.'
if ($keyType -eq 'ML-DSA') { $changes = 'It changes the forest: a new enterprise CA with ML-DSA keys beside any you have, certificate templates, groups, a DNS record and a group policy linked at ' + $estate.Directory.GpoLinkTarget + '. Computers there will trust the new root. Nothing enrols by itself.' }
if ($NewTestForest) { $changes = 'It creates a new forest and does not touch an existing one.' }
$machines = "This creates virtual machines that cost money in subscription $($azure.SubscriptionId): $(2 + $web.Count + [int][bool]$NewTestForest) of size $($azure.VmSize) in $($azure.Location)."
if ($ownServers) { $machines = "This sets up the servers you built: $root, $issuing, $($web -join ' and '). At the end it stops $root, blocks export of its disks and locks $($azure.RootResourceGroup)." }
if ('01' -in $script:Done) { $machines = "This carries on with the machines in $($azure.Location)." }
Confirm-PkiOperator "$machines $changes The root's name, key and lifetime are permanent. The root will be a stopped Azure VM, not an offline machine. Go ahead?"

$script:RemoteScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Invoke-PkiRemote.ps1'))
$script:Report       = New-Object System.Collections.Generic.List[object]
$script:AllPassed    = $false
# From here on nobody is asked anything, except for a wrong password and about what the
# readiness check finds.
$started = Get-Date
$console = Set-PkiConsoleSelection

try {
    if ('04' -in $script:Done) {
        Write-Host ''
        Write-Host 'Checking the domain account.'
        Confirm-DomainAccount
    }
    foreach ($step in $steps) {
        if ($step.Skip) { continue }
        if (-not $step.Always -and $step.Id -in $script:Done) { continue }
        Write-Host ''
        Write-Host "== $($step.Id)  $($step.Title)" -ForegroundColor Cyan
        if ($step.Id -eq '19' -and -not $script:AllPassed) { throw 'Verification failed, so the root is not closed as finished. It is stopped all the same. Fix what failed above and run the same command again.' }
        $result = & $step.Run
        if ($step.Always) { continue }
        # $false means it is waiting for a person. Everything after it still runs.
        if (@($result | Where-Object { $_ -is [bool] -and -not $_ }).Count -eq 0) { Save-Step $step.Id }
    }
} finally {
    # However this ended, the root does not stay on.
    if ('01' -in $script:Done -and '19' -notin $script:Done) {
        try { if ((Get-VmPower $root) -notin 'deallocated', '') { Stop-Root } }
        catch { Write-Warning "$root may still be running. Stop it in the portal now. $($_.Exception.Message)" }
    }
    foreach ($vm in @($script:Keys.Keys | Where-Object { $_ -ne $root })) {
        try { Send-VmRequest $vm @{ Action = 'Cleanup' } | Out-Null } catch { Write-Warning "The working folder on $vm was not removed: $($_.Exception.Message)" }
    }
    if ($null -ne $console) { Set-PkiConsoleSelection -Mode $console | Out-Null }
}

Write-Host ''
Write-Host "Finished in $([int]((Get-Date) - $started).TotalMinutes) minutes." -ForegroundColor Cyan
$script:Report | Format-Table -AutoSize | Out-Host

Write-Host 'What needs a person now:' -ForegroundColor Yellow
foreach ($item in $script:Waiting) { Write-Host "  - $item" }
@(
    'Keep the backup password somewhere that is not Azure. Nothing here stored it.'
    "Decide where the root's own backup lives. It is only on $root, in $($estate.RootCA.Folder)\Backup."
    "Review who has rights on $($azure.RootResourceGroup). Anyone who can remove the lock and start $root has the root key."
    'Deliver the root to everything that does not get it by group policy. [P 6.1] step 2.'
    'Restore a backup once on a scratch machine. [P 6.1]'
    "Put the yearly root revocation list and the issuing CA renewal in the calendar. This command does not do either."
) | ForEach-Object { Write-Host "  - $_" }
