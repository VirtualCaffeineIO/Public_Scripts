# The questions Start-PkiSetup.ps1 asks, and what is made of the answers. Dot-sourced by it.
# The window and the plain text version read the same table, so they cannot drift apart.

$script:Setup = @{
    Given = @{}   # what the operator answered, by question
    Cloud = @{ Subscriptions = @(); Regions = @(); Subnets = @(); Machines = @(); Networks = @{}; ReadFrom = '' }
    Progress = $null   # what shows progress in the window, while it is open
    Wait     = $null   # keeps the window alive for a moment, and says whether to stop
    Free  = @{}   # free addresses already looked up, by subnet
}

#region Answers

function Get-PkiQuestion {
    # One question by key, or all of them.
    param([string]$Key)
    if (-not $script:Setup.Questions) { $script:Setup.Questions = @(New-PkiQuestionList) }
    if ($Key) { $script:Setup.Questions | Where-Object { $_.Key -eq $Key } } else { $script:Setup.Questions }
}

function Get-PkiAnswer {
    # The answer, or the proposal when there is none yet. Proposals follow earlier answers.
    param([Parameter(Mandatory)][string]$Key)
    if ($script:Setup.Given.ContainsKey($Key)) { return $script:Setup.Given[$Key] }
    $question = Get-PkiQuestion -Key $Key
    if (-not $question) { throw "There is no question $Key." }
    if ($question.Default -is [scriptblock]) { return (& $question.Default $question) }
    $question.Default
}

function Set-PkiAnswer {
    param([Parameter(Mandatory)][string]$Key, $Value)
    if ($Value -is [string]) { $Value = $Value.Trim() }
    $script:Setup.Given[$Key] = $Value
}

function Test-PkiAsked {
    # Whether a question applies, given the answers so far.
    param([Parameter(Mandatory)][hashtable]$Question)
    (-not $Question.When) -or [bool](& $Question.When)
}

function Get-PkiPage {
    # The pages that have something to ask, in order.
    param([string[]]$Name)
    $pages = New-Object System.Collections.Generic.List[string]
    foreach ($question in Get-PkiQuestion) {
        if ($Name -and $question.Page -notin $Name) { continue }
        if ($pages -notcontains $question.Page -and (Test-PkiAsked $question)) { $pages.Add($question.Page) }
    }
    $pages
}

function Get-PkiPageQuestion {
    param([Parameter(Mandatory)][string]$Page)
    Get-PkiQuestion | Where-Object { $_.Page -eq $Page -and (Test-PkiAsked $_) }
}

function Get-PkiOption {
    # The choices of a question, each with Value and Text.
    param([Parameter(Mandatory)][hashtable]$Question)
    if ($Question.Options -is [scriptblock]) { @(& $Question.Options $Question) } else { @($Question.Options) }
}

function Get-PkiAnswerProblem {
    # What is wrong with an answer, in words for the operator. Nothing when it is fine.
    param([Parameter(Mandatory)][hashtable]$Question)
    $value = Get-PkiAnswer -Key $Question.Key
    if ($Question.Type -eq 'YesNo') { return }
    if ("$value" -eq '') {
        if (-not $Question.Optional) { return 'This needs an answer.' }
        return
    }
    if ($Question.Type -eq 'Choice' -and -not $Question.OtherAllowed -and "$value" -notin @(Get-PkiOption $Question | ForEach-Object { "$($_.Value)" })) { return 'Choose one of the options.' }
    if ($Question.Pattern -and "$value" -notmatch $Question.Pattern) { return $Question.Rule }
    if ($Question.Check) { & $Question.Check $value }
}

function Get-PkiAnswerText {
    # An answer the way it is shown on the last page.
    param([Parameter(Mandatory)][hashtable]$Question)
    $value = Get-PkiAnswer -Key $Question.Key
    if ($Question.Type -eq 'YesNo') { if ($value) { return 'Yes' } else { return 'No' } }
    if ($Question.Type -eq 'Choice') {
        $option = @(Get-PkiOption $Question | Where-Object { "$($_.Value)" -eq "$value" })[0]
        if ($option) { return $option.Text }
    }
    if ("$value" -eq '') { return '(none)' }
    "$value"
}

#endregion

#region Helpers for proposals

function New-PkiOption { param($Value, [string]$Text) if (-not $Text) { $Text = "$Value" }; @{ Value = $Value; Text = $Text } }

function Get-PkiDomainDN { (@("$(Get-PkiAnswer 'DnsName')" -split '\.' | Where-Object { $_ }) | ForEach-Object { "DC=$_" }) -join ',' }

function Get-PkiShortName {
    # CONTOSO from contoso.com.
    param([int]$Length = 15)
    $name = ("$(Get-PkiAnswer 'DnsName')" -split '\.')[0].ToUpperInvariant() -replace '[^A-Z0-9\-]'
    if ($name.Length -gt $Length) { $name = $name.Substring(0, $Length) }
    $name.TrimEnd('-')
}

function Add-PkiStep {
    # The address a number of steps after the start of a prefix.
    param([string]$Prefix, [int]$Steps)
    $network, $bits = $Prefix -split '/'
    if ($network -notmatch '^((25[0-5]|2[0-4]\d|1?\d?\d)(\.|$)){4}$' -or $bits -notmatch '^\d{1,2}$') { return '' }
    $number = [long]0
    foreach ($part in $network -split '\.') { $number = $number * 256 + [int]$part }
    $number = $number - ($number % [long][math]::Pow(2, 32 - [int]$bits)) + $Steps
    (3..0 | ForEach-Object { [math]::Floor($number / [math]::Pow(256, $_)) % 256 }) -join '.'
}

function Get-PkiTestAddress {
    # .10, .20, .51 and .52, or the first four usable ones when the range is small.
    param([string]$Prefix, [int]$Step)
    if ("$(($Prefix -split '/')[1])" -match '^(2[6-9]|3\d)$') { $Step = 4 + [array]::IndexOf(@(10, 20, 51, 52), $Step) }
    Add-PkiStep -Prefix $Prefix -Steps $Step
}

function Get-PkiFreeAddress {
    # Proposes the nth free address of the chosen subnet. Asks Azure once for each subnet.
    param([int]$Index)
    $id = "$(Get-PkiAnswer 'SubnetId')"
    if (-not $id) { return '' }
    if (-not $script:Setup.Free.ContainsKey($id)) {
        $script:Setup.Free[$id] = @()
        $subnet  = @($script:Setup.Cloud.Subnets | Where-Object { $_.Id -eq $id })[0]
        $network = $script:Setup.Cloud.Networks[($id -split '/subnets/')[0]]
        if ($subnet -and $network) {
            $size = [int][math]::Pow(2, 32 - [int]($subnet.Prefix -split '/')[1])
            $first = 4
            if ($size -gt 64) { $first = 20 }
            $found = New-Object System.Collections.Generic.List[string]
            for ($step = $first; $step -lt [math]::Min($size - 1, $first + 30) -and $found.Count -lt 3; $step++) {
                $address = Add-PkiStep -Prefix $subnet.Prefix -Steps $step
                if ((Test-AzPrivateIPAddressAvailability -VirtualNetwork $network -IPAddress $address).Available) { $found.Add($address) }
            }
            $script:Setup.Free[$id] = $found.ToArray()
        }
    }
    "$(@($script:Setup.Free[$id])[$Index])"
}

function Get-PkiNetworkResolver {
    # The DNS servers set on the chosen network. None means Azure's own.
    $network = $script:Setup.Cloud.Networks[("$(Get-PkiAnswer 'SubnetId')" -split '/subnets/')[0]]
    if ($network) { $network.DhcpOptions.DnsServers | Where-Object { $_ } }
}

function Get-PkiMachine { param([string]$Key) @($script:Setup.Cloud.Machines | Where-Object { $_.Id -eq "$(Get-PkiAnswer $Key)" })[0] }

function Test-PkiNewServer { (Get-PkiAnswer 'Build') -ne 'Own' }
function Test-PkiOnAzure { (Get-PkiAnswer 'Build') -ne 'Hand' }
function Test-PkiTestDomain { (Get-PkiAnswer 'Build') -eq 'Azure' -and (Get-PkiAnswer 'Domain') -eq 'Test' }

function Test-PkiMlDsa { (Get-PkiAnswer 'KeyType') -eq 'ML-DSA' }

function Get-PkiProposedName {
    # An ML-DSA PKI stands beside the RSA one, often in the same domain and subscription, so
    # it gets names of its own.
    param([Parameter(Mandatory)][string]$Name)
    if (Test-PkiMlDsa) { "$Name-PQ" } else { $Name }
}

function Get-PkiWayText {
    # What is being built, in a few words, for the side of the window.
    $text = switch (Get-PkiAnswer 'Build') {
        'Own' { 'On servers you built in Azure' }
        'Hand' { 'By hand, on your own servers' }
        default {
            switch (Get-PkiAnswer 'Domain') {
                'Test' { 'New test domain, in Azure' }
                'Existing' { 'Into a domain you already have, in Azure' }
            }
        }
    }
    if ($text -and (Test-PkiMlDsa)) { $text += '. ML-DSA, for testing' }
    $text
}

function Get-PkiServerName {
    # The name of one of the servers, typed or chosen.
    param([ValidateSet('Root', 'Issuing', 'Web1', 'Web2')][string]$Role)
    if (Test-PkiNewServer) { return "$(Get-PkiAnswer "${Role}Name")" }
    $machine = Get-PkiMachine "${Role}Vm"
    if ($machine) { $machine.Name } else { '' }
}

function Get-PkiServerAddress {
    param([ValidateSet('Issuing', 'Web1', 'Web2')][string]$Role)
    if (Test-PkiNewServer) { return "$(Get-PkiAnswer "${Role}Address")" }
    $machine = Get-PkiMachine "${Role}Vm"
    if ($machine) { $machine.Address } else { '' }
}

#endregion

#region The questions

function New-PkiQuestionList {
    $dnsName  = '^[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+$'
    $computer = '^[A-Za-z0-9]([A-Za-z0-9\-]{0,13}[A-Za-z0-9])?$'
    $nameRule = 'Up to 15 letters, numbers and hyphens.'
    $address  = '^((25[0-5]|2[0-4]\d|1?\d?\d)(\.|$)){4}$'
    $dn       = '^((OU|CN)=[^,]+,)*DC=[^,]+(,DC=[^,]+)*$'
    $dnRule   = 'Write it like OU=Servers,DC=contoso,DC=com.'
    $caName   = '^[A-Za-z0-9][A-Za-z0-9 \-]{0,50}$'
    $years    = '^[1-9]\d?$'

    #region How to build
    @{ Page = 'How to build'; Key = 'Build'; Type = 'Choice'; Label = 'Who builds the servers?'; Default = 'Azure'
        Options = @(
            New-PkiOption 'Azure' 'The script creates them in Azure'
            New-PkiOption 'Own' 'I already built them in Azure, and the script sets them up'
            New-PkiOption 'Hand' 'They are somewhere else, and I run the scripts on them by hand'
        )
        Help = 'By hand works on any servers: Hyper-V, VMware, hardware or another cloud. It is also the only way to a root that is really offline.'
    }
    @{ Page = 'How to build'; Key = 'Domain'; Type = 'Choice'; Label = 'Which Active Directory domain?'; Default = ''
        When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Options = @(
            New-PkiOption 'Existing' 'A domain I already have, or build myself first'
            New-PkiOption 'Test' 'Create a new test domain, with its own domain controller and network'
        )
        Help = 'With your own domain no domain controller is created. It can be in Azure, or on premises behind a VPN.'
    }
    @{ Page = 'How to build'; Key = 'KeyType'; Type = 'Choice'; Label = 'Which kind of keys?'; Default = 'RSA'
        Options = @(
            New-PkiOption 'RSA' 'RSA, for daily work. Computers and users can get certificates automatically'
            New-PkiOption 'ML-DSA' 'ML-DSA, for testing. Quantum-resistant, and nothing gets a certificate automatically'
        )
        Help = 'PERMANENT. ML-DSA needs Windows Server 2025 with the update of May 2026 (KB5087539) or later on both CAs. Clients need Windows 11 24H2 or 25H2 with the update of October 2025 (KB5067036) or later, and older ones cannot check its certificates. For both kinds, build two: RSA first, then run this again for ML-DSA. Each has its own root.'
    }
    #endregion

    #region Subscription
    @{ Page = 'Subscription'; Key = 'SubscriptionId'; Type = 'Choice'; Label = 'Which Azure subscription?'
        When = { Test-PkiOnAzure }; Options = { $script:Setup.Cloud.Subscriptions }
        Default = { if (@($script:Setup.Cloud.Subscriptions).Count -eq 1) { $script:Setup.Cloud.Subscriptions[0].Value } else { '' } }
        Help = 'With a domain you already have, choose the subscription that holds the network the servers go into.'
    }
    #endregion

    #region Domain
    @{ Page = 'Domain'; Key = 'DnsName'; Type = 'Text'; Label = 'DNS name of the domain'; Pattern = $dnsName; Rule = 'Write it like contoso.com or corp.contoso.com.'
        Default = { if (Test-PkiTestDomain) { 'pkilab.test' } else { '' } }
        Help = 'The Active Directory domain the issuing CA and the web servers belong to.'
    }
    @{ Page = 'Domain'; Key = 'NetBiosName'; Type = 'Text'; Label = 'Short (NetBIOS) name'; Pattern = '^[A-Za-z0-9\-]{1,15}$'; Rule = $nameRule
        Default = { Get-PkiShortName }; Help = 'The part before the backslash when you sign in.'
    }
    @{ Page = 'Domain'; Key = 'ForestRootDN'; Type = 'Text'; Label = 'Forest root'; Pattern = '^DC=[^,]+(,DC=[^,]+)*$'; Rule = 'Write it like DC=contoso,DC=com.'
        When = { -not (Test-PkiTestDomain) }; Default = { Get-PkiDomainDN }; Help = 'Change it only if your domain is a child of another one.'
    }
    @{ Page = 'Domain'; Key = 'GroupPath'; Type = 'Text'; Label = 'Folder (OU) for the two enrolment groups'; Pattern = $dn; Rule = $dnRule
        Default = { "OU=Groups,$(Get-PkiDomainDN)" }; Help = 'In a domain you already have, the folder must exist.'
    }
    @{ Page = 'Domain'; Key = 'ServerOU'; Type = 'Text'; Label = 'Folder (OU) for the new servers'; Optional = $true; Pattern = $dn; Rule = $dnRule; Default = ''
        When = { (Test-PkiOnAzure) -and -not (Test-PkiTestDomain) }; Help = 'Empty puts them in the default Computers container. Servers that are already in the domain stay where they are.'
    }
    @{ Page = 'Domain'; Key = 'GpoLinkTarget'; Type = 'Text'; Label = 'Where the certificate policies apply'; Pattern = $dn; Rule = $dnRule
        # ML-DSA is for a few test computers, so the whole domain is not proposed.
        Default = { if ((Test-PkiMlDsa) -and -not (Test-PkiTestDomain)) { '' } else { Get-PkiDomainDN } }
        Help = 'The whole domain, or one OU to start small. Computers there trust the new root. With RSA, computers and users there also request certificates automatically. With ML-DSA this is empty on purpose: give the OU of your test computers.'
    }
    #endregion

    #region Network
    @{ Page = 'Network'; Key = 'Location'; Type = 'Choice'; Label = 'Azure region'; When = { Test-PkiTestDomain }
        Options = { $script:Setup.Cloud.Regions }
        Default = { $most = @($script:Setup.Cloud.Subnets | Group-Object { $_.Region } | Sort-Object Count -Descending)[0]; if ($most) { $most.Name } else { '' } }
        Help = 'Proposed: the region where this subscription has the most networks.'
    }
    @{ Page = 'Network'; Key = 'NetworkPrefix'; Type = 'Text'; Label = 'Address range of the new network'; Default = '10.10.10.0/24'; When = { Test-PkiTestDomain }
        Pattern = '^(\d{1,3}\.){3}\d{1,3}/(1[6-9]|2[0-8])$'; Rule = 'Write it like 10.50.0.0/24, between /16 and /28.'
        Help = 'It is joined to nothing. Choose a range you do not use elsewhere if you ever want to connect it.'
    }
    @{ Page = 'Network'; Key = 'Bastion'; Type = 'YesNo'; Label = 'Add the free Azure Bastion, to sign in to the servers from the portal'; Default = $true; When = { Test-PkiTestDomain }
        Help = 'Left out by itself in a region that does not have it.'
    }
    @{ Page = 'Network'; Key = 'SubnetId'; Type = 'Choice'; Label = 'Network and subnet for the servers'; When = { (Get-PkiAnswer 'Build') -eq 'Azure' -and -not (Test-PkiTestDomain) }
        Options = { $script:Setup.Cloud.Subnets | ForEach-Object { New-PkiOption $_.Id $_.Text } }
        Default = { if (@($script:Setup.Cloud.Subnets).Count -eq 1) { $script:Setup.Cloud.Subnets[0].Id } else { '' } }
        Help = 'It must reach a domain controller. The servers go into the region of this network. The root gets a closed network of its own.'
    }
    @{ Page = 'Network'; Key = 'DnsSource'; Type = 'Choice'; Label = 'How do the new servers find your domain (DNS)?'
        When = { (Get-PkiAnswer 'Build') -eq 'Azure' -and -not (Test-PkiTestDomain) }
        Options = @(
            New-PkiOption 'Servers' 'I give the DNS server addresses, in Azure or on premises. Set on the new servers only'
            New-PkiOption 'Network' 'The network I chose already points at DNS servers that know my domain'
            New-PkiOption 'Azure' 'Azure DNS, and I already have a rule that forwards my domain (DNS Private Resolver)'
        )
        Default = { if (Get-PkiNetworkResolver) { 'Network' } else { 'Servers' } }
        Check = {
            param($value)
            $set = @(Get-PkiNetworkResolver)
            if ($value -eq 'Network' -and -not $set) { 'This network has no DNS servers of its own set, so it uses Azure DNS. Give the addresses instead.' }
            if ($value -eq 'Azure' -and $set) { "This network does not use Azure DNS. It uses $($set -join ', ')." }
        }
        Help = 'Azure DNS by itself does not know your domain. If you are not sure, give the addresses. The connection to them, such as a VPN, has to be there already: this does not build one.'
    }
    @{ Page = 'Network'; Key = 'DnsServers'; Type = 'Text'; Label = 'Addresses of your DNS servers'; Default = ''
        When = { (Get-PkiAnswer 'Build') -eq 'Azure' -and -not (Test-PkiTestDomain) -and (Get-PkiAnswer 'DnsSource') -eq 'Servers' }
        Pattern = '^\s*(\d{1,3}\.){3}\d{1,3}(\s*,\s*(\d{1,3}\.){3}\d{1,3})*\s*$'; Rule = 'Write them like 10.0.0.4, 10.0.0.5.'
        Help = 'A domain controller in Azure, or a DNS server on premises across the VPN. It must hold the zone of your domain. Two are better than one.'
    }
    #endregion

    #region Servers
    foreach ($role in @(
            @{ Role = 'Root'; Label = 'Root CA'; Name = 'ROOTCA' }
            @{ Role = 'Issuing'; Label = 'Issuing CA'; Name = 'SUBCA' }
            @{ Role = 'Web1'; Label = 'First web server'; Name = 'PKI-WEB01' }
            @{ Role = 'Web2'; Label = 'Second web server'; Name = 'PKI-WEB02' }
        )) {
        $second = $role.Role -eq 'Web2'
        $help   = ''
        if ($role.Role -eq 'Root') { $help = 'Never joins the domain. Shut down at the end.' }
        if ($second) { $help = 'Leave empty for one web server.' }
        @{ Page = 'Servers'; Key = "$($role.Role)Name"; Type = 'Text'; Label = "$($role.Label), computer name"; Usual = $role.Name; Default = { param($question) Get-PkiProposedName $question.Usual }; Pattern = $computer; Rule = $nameRule
            Optional = $second; When = { Test-PkiNewServer }; Help = $help
        }
        @{ Page = 'Servers'; Key = "$($role.Role)Vm"; Type = 'Choice'; Label = $role.Label; Default = ''; Optional = $second; When = { -not (Test-PkiNewServer) }
            Options = { param($question) if ($question.Optional) { New-PkiOption '' '(none)' }; $script:Setup.Cloud.Machines | ForEach-Object { New-PkiOption $_.Id $_.Text } }
            Help = $(if ($role.Role -eq 'Root') { 'Alone in its own resource group, because that group is locked at the end. Not in the domain.' } else { $help })
        }
    }
    @{ Page = 'Servers'; Key = 'DcName'; Type = 'Text'; Label = 'Domain controller, computer name'; Default = 'DC01'; Pattern = $computer; Rule = $nameRule; When = { Test-PkiTestDomain }; Help = '' }
    foreach ($item in @(
            @{ Key = 'DcAddress'; Label = 'Domain controller, address'; Step = 10; Index = -1; When = { Test-PkiTestDomain } }
            @{ Key = 'IssuingAddress'; Label = 'Issuing CA, address'; Step = 20; Index = 0; When = { (Get-PkiAnswer 'Build') -eq 'Azure' } }
            @{ Key = 'Web1Address'; Label = 'First web server, address'; Step = 51; Index = 1; When = { Test-PkiNewServer } }
            @{ Key = 'Web2Address'; Label = 'Second web server, address'; Step = 52; Index = 2; When = { (Test-PkiNewServer) -and (Get-PkiAnswer 'Web2Name') } }
        )) {
        @{ Page = 'Addresses'; Key = $item.Key; Type = 'Text'; Label = $item.Label; Pattern = $address; Rule = 'Write it like 10.0.0.20.'; When = $item.When; Step = $item.Step; Index = $item.Index
            Default = {
                param($question)
                if (Test-PkiTestDomain) { Get-PkiTestAddress -Prefix (Get-PkiAnswer 'NetworkPrefix') -Step $question.Step }
                elseif ((Get-PkiAnswer 'Build') -eq 'Azure') { Get-PkiFreeAddress -Index $question.Index }
                else { '' }
            }
            Help = ''
        }
    }
    #endregion

    #region Azure details
    @{ Page = 'Server details'; Key = 'ResourceGroup'; Type = 'Text'; Label = 'Resource group for everything but the root'; Default = { (Get-PkiProposedName 'rg-pki').ToLowerInvariant() }; When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Pattern = '^[A-Za-z0-9._()\-]{0,89}[A-Za-z0-9_()\-]$'; Rule = 'Letters, numbers, hyphens, underscores, periods and parentheses.'; Help = 'Created if it is not there.'
    }
    @{ Page = 'Server details'; Key = 'RootResourceGroup'; Type = 'Text'; Label = 'Resource group for the root alone'; Default = { "$(Get-PkiAnswer 'ResourceGroup')-root" }; When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Pattern = '^[A-Za-z0-9._()\-]{0,89}[A-Za-z0-9_()\-]$'; Rule = 'Letters, numbers, hyphens, underscores, periods and parentheses.'
        Check = { param($value) if ($value -eq (Get-PkiAnswer 'ResourceGroup')) { 'It must be a different group. This one is locked at the end.' } }
        Help = 'Whoever has rights here can reach the root key.'
    }
    @{ Page = 'Server details'; Key = 'VmSize'; Type = 'Choice'; OtherAllowed = $true; Label = 'Server size'; Default = 'Standard_D2s_v5'; When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Options = @(
            New-PkiOption 'Standard_D2s_v5'
            New-PkiOption 'Standard_D2as_v5'
            New-PkiOption 'Standard_B2s_v2'
            New-PkiOption 'Standard_B2as_v2'
            New-PkiOption 'Standard_D4s_v5'
        )
        Pattern = '^(Standard|Basic)_([A-Z]+\d+(-\d+)?[a-ce-z]*_v[5-9]|B\d+[a-ce-z]*_v2)$'; Rule = 'A size without a temporary disk, such as Standard_D2s_v5.'
        Help = 'If your subscription cannot have it in the region, a similar one is used and named before anything is created.'
    }
    @{ Page = 'Server details'; Key = 'ImageSku'; Type = 'Choice'; Label = 'Windows Server version'; Default = '2025-datacenter-g2'; When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Options = @(New-PkiOption '2025-datacenter-g2' 'Windows Server 2025'; New-PkiOption '2022-datacenter-g2' 'Windows Server 2022')
        Check = { param($value) if ((Test-PkiMlDsa) -and $value -notlike '2025-*') { 'ML-DSA needs Windows Server 2025.' } }
        Help = 'Keep 2025 unless something forces 2022. Only a CA on 2025 can use ML-DSA, the quantum-resistant type.'
    }
    @{ Page = 'Server details'; Key = 'DiskType'; Type = 'Choice'; Label = 'Disk type'; Default = 'Premium_LRS'; When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Options = @(New-PkiOption 'Premium_LRS' 'Premium SSD'; New-PkiOption 'StandardSSD_LRS' 'Standard SSD, cheaper'); Help = ''
    }
    @{ Page = 'Server details'; Key = 'DataDiskGB'; Type = 'Text'; Label = 'Size of each data disk, in GB'; Default = '32'; When = { (Get-PkiAnswer 'Build') -eq 'Azure' }
        Pattern = '^\d+$'; Rule = 'A whole number.'; Check = { param($value) if ([int]$value -lt 16 -or [int]$value -gt 4095) { 'Between 16 and 4095.' } }; Help = 'The CA databases, logs and web files.'
    }
    @{ Page = 'Server details'; Key = 'LocalAdminName'; Type = 'Text'; Label = 'Name of the first administrator on the new servers'; Default = 'pkiadmin'; When = { (Test-PkiOnAzure) -and (Test-PkiNewServer) }
        Pattern = '^(?!(administrator|admin|user|guest|root|pkirun)$)[A-Za-z][A-Za-z0-9]{0,19}$'; Rule = 'Letters and numbers, and not a usual name such as admin.'
        Help = 'Azure needs a name for it. Its password is random and nobody gets it. The script works with an account of its own on the root, and removes that one at the end.'
    }
    @{ Page = 'Server details'; Key = 'DataDrive'; Type = 'Text'; Label = 'Drive letter for the PKI files'; Default = 'D'; Pattern = '^[C-Yc-y]$'; Rule = 'One letter, C to Y.'
        Help = 'If the drive is not there yet, it is made on the one empty data disk of the server. By hand, it must exist.'
    }
    @{ Page = 'Server details'; Key = 'TransferDrive'; Type = 'Text'; Label = 'Drive letter for files going to and from the root'; Default = 'E'; Pattern = '^[C-Yc-y]$'; Rule = 'One letter, C to Y.'
        Help = 'By hand, this is the shared folder or USB drive as the servers see it.'
    }
    #endregion

    #region Web address
    @{ Page = 'Web address'; Key = 'PkiHost'; Type = 'Text'; Label = 'Web address of the PKI'; Pattern = $dnsName; Rule = 'Write it like pki.contoso.com.'
        Default = { if (Get-PkiAnswer 'DnsName') { "$((Get-PkiProposedName 'pki').ToLowerInvariant()).$(Get-PkiAnswer 'DnsName')" } else { '' } }
        Help = 'PERMANENT. It is written into every certificate. If devices outside your network will use these certificates, choose a name that can also work on the internet.'
    }
    @{ Page = 'Web address'; Key = 'DnsZone'; Type = 'Text'; Label = 'DNS zone that holds it'; Pattern = $dnsName; Rule = 'Write it like contoso.com.'
        Default = { ("$(Get-PkiAnswer 'PkiHost')" -split '\.', 2)[1] }
        Check = { param($value) if ((Test-PkiTestDomain) -and $value -ne (Get-PkiAnswer 'DnsName')) { return 'A new test domain has only its own zone. End the web address with the name of the domain.' }; if (-not "$(Get-PkiAnswer 'PkiHost')".ToLowerInvariant().EndsWith(".$value".ToLowerInvariant())) { 'The web address has to end with this zone.' } }
        Help = 'The zone must exist on your DNS servers. The script adds a record to it and does not create it.'
    }
    @{ Page = 'Web address'; Key = 'DnsServer'; Type = 'Choice'; Label = 'Who makes the DNS record?'; Default = 'Nearest'; When = { (Test-PkiOnAzure) -and -not (Test-PkiTestDomain) }
        Options = @(
            New-PkiOption 'Nearest' 'The script, on the domain controller nearest to the issuing CA'
            New-PkiOption 'PDC' 'The script, on the domain controller with the PDC role'
            New-PkiOption 'None' 'I make it myself, before I start'
        )
        Help = 'One record for each web server, all with the same name.'
    }
    @{ Page = 'Web address'; Key = 'VirtualDirectory'; Type = 'Text'; Label = 'Folder after the web address'; Default = 'pki'; Pattern = '^[A-Za-z0-9\-]+$'; Rule = 'Letters, numbers and hyphens.'; Help = 'PERMANENT, for the same reason. http://pki.contoso.com/pki' }
    #endregion

    #region Certificate authorities
    @{ Page = 'Certificate authorities'; Key = 'OrgName'; Type = 'Text'; Label = 'Name of your organisation'; Default = ''; Pattern = '^[A-Za-z0-9][A-Za-z0-9 \-]{0,35}$'; Rule = 'Up to 36 letters, numbers, spaces and hyphens.'; Help = 'Used to propose the names below.' }
    @{ Page = 'Certificate authorities'; Key = 'RootCN'; Type = 'Text'; Label = 'Name of the root CA'; Pattern = $caName; Rule = 'Letters, numbers, spaces and hyphens.'
        Default = { if (Get-PkiAnswer 'OrgName') { "$(Get-PkiAnswer 'OrgName')$(if (Test-PkiMlDsa) { ' PQ' }) Root CA" } else { '' } }; Help = 'PERMANENT. Shown in every certificate.'
    }
    @{ Page = 'Certificate authorities'; Key = 'IssuingCN'; Type = 'Text'; Label = 'Name of the issuing CA'; Pattern = $caName; Rule = 'Letters, numbers, spaces and hyphens.'
        Default = { if (Get-PkiAnswer 'OrgName') { "$(Get-PkiAnswer 'OrgName')$(if (Test-PkiMlDsa) { ' PQ' }) Issuing CA" } else { '' } }
        Check = { param($value) if ($value -eq (Get-PkiAnswer 'RootCN')) { 'It must differ from the name of the root.' } }; Help = 'PERMANENT.'
    }
    @{ Page = 'Certificate authorities'; Key = 'RootYears'; Type = 'Text'; Label = 'Lifetime of the root, in years'; Default = '25'; Pattern = $years; Rule = '1 to 99.'; Help = 'PERMANENT.' }
    @{ Page = 'Certificate authorities'; Key = 'IssuingYears'; Type = 'Text'; Label = 'Lifetime of the issuing CA, in years'; Default = '5'; Pattern = $years; Rule = '1 to 99.'
        Check = { param($value) if ([int]$value -ge [int](Get-PkiAnswer 'RootYears')) { 'It must be shorter than the root.' } }; Help = 'It is renewed at half of this.'
    }
    @{ Page = 'Certificate authorities'; Key = 'MaxIssuedYears'; Type = 'Text'; Label = 'Longest certificate it may issue, in years'; Default = '1'; Pattern = $years; Rule = '1 to 99.'
        Check = { param($value) if ([int]$value -ge [int](Get-PkiAnswer 'IssuingYears')) { 'It must be shorter than the issuing CA.' } }; Help = ''
    }
    @{ Page = 'Certificate authorities'; Key = 'KeyLength'; Type = 'Choice'; Label = 'Key length of both CAs'; Default = 4096; When = { -not (Test-PkiMlDsa) }; Options = @(New-PkiOption 4096 '4096 bits'; New-PkiOption 3072 '3072 bits'); Help = 'PERMANENT.' }
    @{ Page = 'Certificate authorities'; Key = 'Hash'; Type = 'Choice'; Label = 'Signature hash'; Default = 'SHA256'; When = { -not (Test-PkiMlDsa) }; Options = @(New-PkiOption 'SHA256'; New-PkiOption 'SHA384'; New-PkiOption 'SHA512'); Help = 'SHA256 works everywhere.' }
    @{ Page = 'Certificate authorities'; Key = 'PolicyOid'; Type = 'Text'; Label = 'Policy number (OID)'; Default = '1.2.3.4.1455.67.89.5'; Pattern = '^\d+(\.\d+)+$'; Rule = 'Numbers with periods between them.'
        Help = 'The one shown is a Microsoft sample, fine for internal use. A number of your own is free from IANA.'
    }
    @{ Page = 'Certificate authorities'; Key = 'PolicyNotice'; Type = 'Text'; Label = 'Policy notice'; Pattern = '^[^"\r\n]+$'; Rule = 'No quotation marks.'
        Default = { if (Get-PkiAnswer 'OrgName') { "$(Get-PkiAnswer 'OrgName') Certificate Authority - Internal Use Only" } else { '' } }; Help = ''
    }
    #endregion

    #region Certificates
    @{ Page = 'Certificates'; Key = 'TemplatePrefix'; Type = 'Text'; Label = 'Short text in front of the template names'; Pattern = '^[A-Za-z0-9\-]{1,12}$'; Rule = 'Up to 12 letters, numbers and hyphens.'
        Default = { if (Test-PkiMlDsa) { "$(Get-PkiShortName -Length 10)PQ" } else { Get-PkiShortName -Length 12 } }; Help = 'So you can tell them from the built-in ones.'
    }
    foreach ($item in @(
            @{ Key = 'ComputerAuthentication'; Label = 'Computers: a certificate for every domain computer, automatically'; Help = 'Wi-Fi, wired 802.1X and VPN.' }
            @{ Key = 'UserAuthentication'; Label = 'Users: a certificate for every domain user, automatically'; Help = 'The same, for people.' }
            @{ Key = 'DomainController'; Label = 'Domain controllers: a certificate for each one, automatically'; Help = 'LDAPS, smart cards and Windows Hello for Business.' }
            @{ Key = 'WebServer'; Label = 'Web servers: on request, by members of a group'; Help = 'The private key cannot be exported.' }
            @{ Key = 'WebServerShared'; Label = 'Web servers that share one certificate: on request, with approval'; Help = 'The private key can be exported, so someone has to approve each one.' }
        )) {
        @{ Page = 'Certificates'; Key = "Template$($item.Key)"; Type = 'YesNo'; Label = $item.Label; Default = $true; When = { -not (Test-PkiMlDsa) }; Help = $item.Help }
    }
    # The kinds Microsoft documents for ML-DSA. Domain controllers are not one of them.
    foreach ($item in @(
            @{ Key = 'ComputerAuthentication'; Label = 'Computers: on request, for any domain computer'; Help = 'Client authentication, with an ML-DSA key.' }
            @{ Key = 'UserAuthentication'; Label = 'Users: on request, for any domain user'; Help = 'The same, for people.' }
            @{ Key = 'WebServer'; Label = 'Web servers: on request, by members of a group'; Help = 'Server authentication, with an ML-DSA key that cannot be exported.' }
        )) {
        @{ Page = 'Certificates'; Key = "Pilot$($item.Key)"; Type = 'YesNo'; Label = $item.Label; Default = $true; When = { Test-PkiMlDsa }; Help = $item.Help }
    }
    #endregion

    #region Backup
    @{ Page = 'Backup'; Key = 'BackupShare'; Type = 'Text'; Label = 'Shared folder for the backup of the issuing CA'; Optional = $true; Default = ''; Pattern = '^\\\\[^\\]+\\[^\\]+(\\[^\\]+)*$'; Rule = 'Write it like \\fileserver\pki$.'
        Help = 'Not on the issuing CA itself. It must exist, and the domain account must be able to write there. Leave empty if you do not have one yet: everything else is built, and the backup is listed as still to do.'
    }
    #endregion
}

#endregion

#region What is made of the answers

function ConvertTo-PkiLiteral {
    # A value the way a .psd1 file writes it.
    param($Value)
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [int]) { return "$Value" }
    if ($Value -is [System.Collections.IDictionary]) { return '@{ ' + (@(foreach ($key in $Value.Keys) { "$key = $(ConvertTo-PkiLiteral $Value[$key])" }) -join '; ') + ' }' }
    if ($Value -is [array]) { return '@(' + (@(foreach ($item in $Value) { ConvertTo-PkiLiteral $item }) -join ', ') + ')' }
    "'" + "$Value".Replace("'", "''") + "'"
}

function Get-PkiEstateChange {
    # The settings the answers lead to, by their place in the estate file.
    $data     = "$(Get-PkiAnswer 'DataDrive')".ToUpperInvariant()
    $transfer = "$(Get-PkiAnswer 'TransferDrive')".ToUpperInvariant()
    $domainDN = Get-PkiDomainDN
    $forest   = $domainDN
    if (-not (Test-PkiTestDomain)) { $forest = Get-PkiAnswer 'ForestRootDN' }
    $pkiHost  = "$(Get-PkiAnswer 'PkiHost')"
    $zone     = "$(Get-PkiAnswer 'DnsZone')"
    $record   = ''
    if ($pkiHost.Length -gt $zone.Length + 1) { $record = $pkiHost.Substring(0, $pkiHost.Length - $zone.Length - 1) }
    $servers  = @(foreach ($role in 'Web1', 'Web2') {
            $name = Get-PkiServerName $role
            if ($name) { [ordered]@{ Name = $name; Address = Get-PkiServerAddress $role } }
        })
    $share    = "$(Get-PkiAnswer 'BackupShare')"
    if (-not $share) { $share = '\\not-set-yet\pki$' }

    $change = [ordered]@{
        'Organisation.PolicyOid'     = Get-PkiAnswer 'PolicyOid'
        'Organisation.PolicyNotice'  = Get-PkiAnswer 'PolicyNotice'
        'Directory.DnsName'          = Get-PkiAnswer 'DnsName'
        'Directory.NetBiosName'      = Get-PkiAnswer 'NetBiosName'
        'Directory.ForestRootDN'     = $forest
        'Directory.GroupPath'        = Get-PkiAnswer 'GroupPath'
        'Directory.GpoLinkTarget'    = Get-PkiAnswer 'GpoLinkTarget'
        'Crypto.KeyType'             = Get-PkiAnswer 'KeyType'
        'Crypto.KeyLength'           = [int](Get-PkiAnswer 'KeyLength')
        'Crypto.Hash'                = Get-PkiAnswer 'Hash'
        'RootCA.ComputerName'        = Get-PkiServerName 'Root'
        'RootCA.CommonName'          = Get-PkiAnswer 'RootCN'
        'RootCA.Folder'              = "${data}:\RootCA"
        'RootCA.ValidityYears'       = [int](Get-PkiAnswer 'RootYears')
        'IssuingCA.ComputerName'     = Get-PkiServerName 'Issuing'
        'IssuingCA.CommonName'       = Get-PkiAnswer 'IssuingCN'
        'IssuingCA.Folder'           = "${data}:\PKI"
        'IssuingCA.ValidityYears'    = [int](Get-PkiAnswer 'IssuingYears')
        'IssuingCA.MaxIssuedYears'   = [int](Get-PkiAnswer 'MaxIssuedYears')
        'Web.PkiHost'                = $pkiHost
        'Web.VirtualDirectory'       = Get-PkiAnswer 'VirtualDirectory'
        'Web.Folder'                 = "${data}:\PKI"
        'Web.Servers'                = $servers
        'Dns.Zone'                   = $zone
        'Dns.Record'                 = $record
        'Transfer.RootExport'        = "${transfer}:\RootExport"
        'Transfer.SubExport'         = "${transfer}:\SubExport"
        'Backup.Share'               = $share
    }
    # Its own policy, or the root for testing would go wherever the RSA one goes.
    if (Test-PkiMlDsa) { $change['GroupPolicy.TrustName'] = 'PKI - Root and Issuing CA Trust (ML-DSA)' }
    if (-not (Test-PkiOnAzure)) { return $change }

    $change['Azure.SubscriptionId'] = Get-PkiAnswer 'SubscriptionId'
    $change['Azure.LocalAdminName'] = Get-PkiAnswer 'LocalAdminName'
    $change['Azure.IssuingAddress'] = Get-PkiServerAddress 'Issuing'
    if ((Get-PkiAnswer 'Build') -eq 'Own') {
        $issuing = Get-PkiMachine 'IssuingVm'
        $rootVm  = Get-PkiMachine 'RootVm'
        $change['Azure.Servers']           = 'Existing'
        $change['Azure.Location']          = "$($issuing.Region)"
        $change['Azure.ResourceGroup']     = "$($issuing.Group)"
        $change['Azure.RootResourceGroup'] = "$($rootVm.Group)"
        $change['Azure.ServerOU']          = Get-PkiAnswer 'ServerOU'
        $change['Azure.DnsServer']         = Get-PkiAnswer 'DnsServer'
        return $change
    }
    foreach ($key in 'ResourceGroup', 'RootResourceGroup', 'VmSize', 'ImageSku', 'DiskType') { $change["Azure.$key"] = Get-PkiAnswer $key }
    $change['Azure.DataDiskGB'] = [int](Get-PkiAnswer 'DataDiskGB')
    if (Test-PkiTestDomain) {
        $change['Azure.Location']                 = Get-PkiAnswer 'Location'
        $change['Azure.TestForest.ComputerName']  = Get-PkiAnswer 'DcName'
        $change['Azure.TestForest.Address']       = Get-PkiAnswer 'DcAddress'
        $change['Azure.TestForest.NetworkPrefix'] = Get-PkiAnswer 'NetworkPrefix'
        $change['Azure.TestForest.Bastion']       = [bool](Get-PkiAnswer 'Bastion')
    } else {
        $subnet = @($script:Setup.Cloud.Subnets | Where-Object { $_.Id -eq (Get-PkiAnswer 'SubnetId') })[0]
        $change['Azure.Location']   = "$($subnet.Region)"
        $change['Azure.SubnetId']   = Get-PkiAnswer 'SubnetId'
        $source = Get-PkiAnswer 'DnsSource'
        $change['Azure.DnsServers'] = @()
        if ($source -eq 'Servers') { $change['Azure.DnsServers'] = @("$(Get-PkiAnswer 'DnsServers')" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
        $change['Azure.AzureDns'] = $source -eq 'Azure'
        $change['Azure.ServerOU']   = Get-PkiAnswer 'ServerOU'
        $change['Azure.DnsServer']  = Get-PkiAnswer 'DnsServer'
    }
    $change
}

function Get-PkiValueExtent {
    # Where a value sits in the text of the estate file.
    param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$Path)
    $table = $Tree.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true)
    foreach ($part in $Path -split '\.') {
        $pair = @($table.KeyValuePairs | Where-Object { $_.Item1.Extent.Text -eq $part })[0]
        if (-not $pair) { throw "The estate file has no $Path." }
        $value = $pair.Item2
        $table = $value.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true)
    }
    $value.Extent
}

function New-PkiEstateText {
    # The shipped estate file with the answers in it. Its comments stay, so the result can
    # still be read and edited by hand.
    param([Parameter(Mandatory)][string]$Path)
    $text   = [IO.File]::ReadAllText($Path)
    $tokens = $null
    $errors = $null
    $tree   = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    $edits  = New-Object System.Collections.Generic.List[object]
    $change = Get-PkiEstateChange
    foreach ($key in $change.Keys) { $edits.Add(@{ Extent = (Get-PkiValueExtent -Tree $tree -Path $key); Text = (ConvertTo-PkiLiteral $change[$key]) }) }

    # The templates keep their own text. The ones not wanted are left out, the prefix changes.
    $extent = Get-PkiValueExtent -Tree $tree -Path 'Templates'
    $list   = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.ArrayExpressionAst] -and $node.Extent.StartOffset -eq $extent.StartOffset }, $true)
    $prefix = "$(Get-PkiAnswer 'TemplatePrefix')"
    $kind   = 'Template'
    if (Test-PkiMlDsa) { $kind = 'Pilot' }
    $kept   = foreach ($statement in $list.SubExpression.Statements) {
        $name = [regex]::Match($statement.Extent.Text, "Name\s+= 'CSJ(\w+)'").Groups[1].Value
        if (-not $name) { throw 'The estate file does not have the templates it shipped with. Use an unchanged copy.' }
        if (-not (Get-PkiQuestion "$kind$name") -or -not (Get-PkiAnswer "$kind$name")) { continue }
        $body = $statement.Extent.Text
        # An ML-DSA key can only sign, nothing enrols by itself, and the groups are its own.
        if (Test-PkiMlDsa) { $body = $body.Replace(", 'Autoenroll'", '').Replace("'SignatureAndEncryption'", "'Signature'").Replace('GRP-PKI-', 'GRP-PKI-PQ-') }
        '        ' + $body.Replace('CSJ', $prefix)
    }
    $edits.Add(@{ Extent = $extent; Text = "@(`n$(@($kept) -join "`n")`n    )" })

    foreach ($edit in $edits | Sort-Object { $_.Extent.StartOffset } -Descending) {
        $text = $text.Remove($edit.Extent.StartOffset, $edit.Extent.EndOffset - $edit.Extent.StartOffset).Insert($edit.Extent.StartOffset, $edit.Text)
    }
    $text
}

function Get-PkiSetupProblem {
    # Every answer once more, and then the rules the scripts themselves apply.
    param([Parameter(Mandatory)][string]$Path)
    $found = @(foreach ($question in Get-PkiQuestion) {
            if (Test-PkiAsked $question) { $problem = Get-PkiAnswerProblem $question; if ($problem) { "$($question.Page), $($question.Label): $problem" } }
        })
    if (-not @(Get-PkiQuestion | Where-Object { $_.Page -eq 'Certificates' -and $_.Type -eq 'YesNo' -and (Test-PkiAsked $_) -and (Get-PkiAnswer $_.Key) })) { $found += 'Certificates: choose at least one.' }
    if ((Get-PkiAnswer 'Build') -eq 'Own' -and -not $found) {
        $machines = @('Root', 'Issuing', 'Web1', 'Web2' | ForEach-Object { Get-PkiMachine "${_}Vm" } | Where-Object { $_ })
        if (@($machines | Group-Object { $_.Id } | Where-Object Count -gt 1)) { $found += 'Servers: one server is chosen twice.' }
        if (@($machines | Select-Object -Skip 1 | Group-Object { $_.Group }).Count -gt 1) { $found += 'Servers: the issuing CA and the web servers have to be in one resource group.' }
        if (@($script:Setup.Cloud.Machines | Where-Object { $_.Group -eq $machines[0].Group }).Count -gt 1) { $found += "Servers: $($machines[0].Name) shares its resource group with other servers. That group is locked at the end, so the root has to be alone in it." }
    }
    if ($found) { return $found }
    $file = Join-Path ([IO.Path]::GetTempPath()) "pki-$([guid]::NewGuid().ToString('N')).psd1"
    try {
        [IO.File]::WriteAllText($file, (New-PkiEstateText -Path $Path), (New-Object System.Text.UTF8Encoding $true))
        $estate = Import-PowerShellDataFile -LiteralPath $file
        Get-PkiEstateProblem -Estate $estate
        if (Test-PkiOnAzure) { Get-PkiAzureProblem -Estate $estate -NewTestForest:(Test-PkiTestDomain) }
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Save-PkiAnswer {
    # The answers for next time. There are no passwords among them.
    param([Parameter(Mandatory)][string]$Path)
    $script:Setup.Given | ConvertTo-Json | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Restore-PkiAnswer {
    param([Parameter(Mandatory)][string]$Path)
    $script:Setup.Given.Clear()
    $known = @(Get-PkiQuestion | ForEach-Object { $_.Key })
    foreach ($item in (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json).PSObject.Properties) {
        $value = $item.Value
        if ($value -is [long]) { $value = [int]$value }
        if ($item.Name -in $known) { $script:Setup.Given[$item.Name] = $value }
    }
}

#endregion

#region Azure, read only

function Show-PkiProgress {
    param([Parameter(Mandatory)][string]$Text)
    Write-Host $Text
    if ($script:Setup.Progress) { & $script:Setup.Progress $Text }
}

function Invoke-PkiCloudRead {
    # Runs one read from Azure. With the window open it runs beside it, so the window stays
    # alive, Cancel works, and a read that never comes back ends with a reason.
    param([Parameter(Mandatory)][scriptblock]$Read, [object[]]$With = @(), [int]$Seconds = 120)
    if (-not $script:Setup.Wait) { return & $Read @With }
    $shell = [powershell]::Create()
    [void]$shell.AddScript("`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; & { $Read } @args")
    foreach ($item in $With) { [void]$shell.AddArgument($item) }
    $running = $shell.BeginInvoke()
    $clock   = [Diagnostics.Stopwatch]::StartNew()
    while (-not $running.IsCompleted) {
        $stop = & $script:Setup.Wait ([int]$clock.Elapsed.TotalSeconds)
        if (-not $stop -and $clock.Elapsed.TotalSeconds -lt $Seconds) { continue }
        # Not waited for, because what hangs can also hang while it is being stopped.
        [void]$shell.BeginStop($null, $null)
        if ($stop) { throw 'Stopped. Click Next to try again.' }
        throw (New-Object System.TimeoutException "Azure did not answer in $Seconds seconds. A sign-in window may be waiting behind the others. If not, close this, run Connect-AzAccount in PowerShell, and start again.")
    }
    try { $shell.EndInvoke($running) }
    catch { throw $_.Exception.GetBaseException().Message }
    finally {
        foreach ($warning in $shell.Streams.Warning) { Write-Host "  $warning" -ForegroundColor Yellow }
        $shell.Dispose()
    }
}

function Complete-PkiPage {
    # What has to be read from Azure after a page, before the next one can be shown.
    param([Parameter(Mandatory)][string]$Page)
    if (-not (Test-PkiOnAzure)) { return }
    if ($Page -eq 'How to build' -and -not $script:Setup.Cloud.Subscriptions) { Connect-PkiCloud }
    if ($Page -eq 'Subscription') {
        $chosen = Get-PkiAnswer 'SubscriptionId'
        if ($chosen -eq $script:Setup.Cloud.ReadFrom) { return }
        # Answers that belong to the subscription chosen before. Those from an earlier run stay.
        if ($script:Setup.Cloud.ReadFrom) { foreach ($key in 'SubnetId', 'RootVm', 'IssuingVm', 'Web1Vm', 'Web2Vm') { $script:Setup.Given.Remove($key) } }
        $script:Setup.Free.Clear()
        Read-PkiCloud
        $script:Setup.Cloud.ReadFrom = $chosen
    }
}

function Connect-PkiCloud {
    foreach ($module in 'Az.Accounts', 'Az.Compute', 'Az.Network', 'Az.Resources') {
        if (-not (Get-Module -ListAvailable -Name $module)) { throw "The $module module is not installed. Run: Install-Module Az.Accounts, Az.Compute, Az.Network, Az.Resources -Scope CurrentUser" }
    }
    if (-not (Get-AzContext)) {
        Show-PkiProgress 'Signing in to Azure. The sign-in window can open behind this one.'
        # The subscription is asked for in the setup, not in the middle of the sign-in.
        Update-AzConfig -LoginExperienceV2 Off -Scope Process | Out-Null
        Connect-AzAccount | Out-Null
    }
    Show-PkiProgress 'Reading your subscriptions.'
    # An account can see tenants that ask for a sign-in of their own. One of those must not
    # keep the others from being read.
    try { $found = @(Invoke-PkiCloudRead { Get-AzSubscription } -Seconds 60) }
    catch [System.TimeoutException] {
        Show-PkiProgress 'That took too long. Reading only the tenant you are signed in to.'
        $found = @(Invoke-PkiCloudRead { param($tenant) Get-AzSubscription -TenantId $tenant } -With "$((Get-AzContext).Tenant.Id)" -Seconds 60)
    }
    $script:Setup.Cloud.Subscriptions = @($found | Where-Object { $_.State -eq 'Enabled' } | Sort-Object Name | ForEach-Object { New-PkiOption "$($_.Id)" "$($_.Name)  ($($_.Id))" })
    if (-not $script:Setup.Cloud.Subscriptions) { throw 'This account sees no active Azure subscription.' }
}

function Read-PkiCloud {
    # What the chosen subscription has: regions, subnets and Windows servers.
    $cloud = $script:Setup.Cloud
    Show-PkiProgress 'Opening the subscription.'
    $null = Invoke-PkiCloudRead { param($id) Set-AzContext -Subscription $id } -With (Get-PkiAnswer 'SubscriptionId')
    $cloud.Networks.Clear()
    Show-PkiProgress 'Reading the Azure regions.'
    $cloud.Regions  = @(Invoke-PkiCloudRead { Get-AzLocation } | Sort-Object DisplayName | ForEach-Object { New-PkiOption $_.Location "$($_.DisplayName)  ($($_.Location))" })
    Show-PkiProgress 'Reading your networks.'
    $cloud.Subnets  = @(foreach ($network in Invoke-PkiCloudRead { Get-AzVirtualNetwork }) {
            $cloud.Networks[$network.Id] = $network
            foreach ($subnet in $network.Subnets) {
                $prefix = @($subnet.AddressPrefix | Where-Object { $_ -notmatch ':' })[0]
                if ($subnet.Name -in 'GatewaySubnet', 'AzureBastionSubnet', 'AzureFirewallSubnet', 'RouteServerSubnet' -or -not $prefix) { continue }
                @{ Id = "$($network.Id)/subnets/$($subnet.Name)"; Prefix = $prefix; Region = $network.Location; Text = "$($network.Name) / $($subnet.Name)  $prefix  $($network.Location)" }
            }
        })
    Show-PkiProgress 'Reading your servers.'
    $addresses = @{}
    foreach ($nic in Invoke-PkiCloudRead { Get-AzNetworkInterface }) { if ($nic.VirtualMachine.Id) { $addresses["$($nic.VirtualMachine.Id)".ToLowerInvariant()] = "$(@($nic.IpConfigurations)[0].PrivateIpAddress)" } }
    $cloud.Machines = @(foreach ($vm in Invoke-PkiCloudRead { Get-AzVM }) {
            if ("$($vm.StorageProfile.OsDisk.OsType)" -ne 'Windows') { continue }
            $address = $addresses["$($vm.Id)".ToLowerInvariant()]
            @{ Id = $vm.Id; Name = $vm.Name; Group = $vm.ResourceGroupName; Region = $vm.Location; Address = $address; Text = "$($vm.Name)  $address  $($vm.ResourceGroupName)" }
        })
}

#endregion
