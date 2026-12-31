# The whole PKI on Azure, with one command

```powershell
.\Start-PkiSetup.ps1
```

This asks for everything and then starts `azure\Deploy-PkiAzure.ps1`, the part that builds. To start that part yourself, with an estate file you filled in:

```powershell
.\azure\Deploy-PkiAzure.ps1 -ConfigPath <file>                  # into an existing domain
.\azure\Deploy-PkiAzure.ps1 -ConfigPath <file> -NewTestForest   # creates a test forest first
.\azure\Deploy-PkiAzure.ps1 -ConfigPath <file> -WhatIf          # prints the plan, signs in to nothing
```

It creates the root, the issuing CA and the web servers, or uses the ones you built. It runs every phase on the right machine in order, carries the request to the root and the certificate and revocation list back, runs the verify phase, then shuts the root down, deallocates it and locks its resource group.

If it stops, run the same command again. Finished steps are recorded in a tag on the resource group and skipped. The root is stopped however a run ends.

## Status

**It has built the whole PKI on Azure three times, all finished on 2026-12-30:** twice with a new test domain, and once into an existing domain with its domain controller in Azure. No check failed at the end of any of them. The [status in the main README](../README.md#status) has the details.

Not run for real:

- Servers you built yourself (`Servers = 'Existing'`).
- A domain controller on premises, over a VPN.
- A network that already points at your DNS servers, or Azure DNS with a DNS Private Resolver.
- Azure Bastion.
- An ML-DSA build. See [RSA or ML-DSA](../README.md#rsa-or-ml-dsa).

Do your first run with `-NewTestForest`, in a subscription you can empty.

The scripts are not signed.

## Before the first run

1. For an existing domain, read the section about it below. The machines need a way out to Azure on port 443, or Run Command does not answer.
2. Install the Az PowerShell modules and the Bicep CLI on the machine you start it from.
3. The subscription needs 10 free vCPUs in the region for a test forest, or 8 for an existing domain.
4. Have an Azure account that can create resource groups and, for the lock at the end, is Owner or User Access Administrator.

## Region and server size

A test forest asks for the region at the start and proposes the one where the subscription already has networks. An existing domain uses the region of its virtual network. To skip the question, use `-Location westus2` or fill in `Location`.

Before anything is created, the script checks that the subscription can have the server size in that region and has enough vCPUs left. If not, it takes a similar size and names it in the last question before it starts. If none fits, it stops.

## Servers you built yourself

Choose this in the setup, or set `Servers` to `Existing`. The script then creates no server and no network. It needs:

- Windows Server in Azure, running, with the computer name the same as the name in Azure.
- The root alone in its own resource group, not in the domain, with no public address. That group is locked at the end.
- The issuing CA and the web servers together in another group, on a network that reaches the domain.
- One empty data disk on each, or the drives already there.
- A way out to Azure on port 443, for Run Command.

It makes its own local administrator on the root. You look after the root's network yourself: it should accept nothing.

## An existing domain with a domain controller in Azure

This is the case the script is built for. It joins the issuing CA and the web servers to your domain. The root never joins.

| Setting | What to put there |
|---|---|
| `SubscriptionId` | The same as the virtual network. Azure does not let a machine use a network in another one |
| `SubnetId` | A subnet in the domain controller's virtual network, or in one peered to it |
| `IssuingAddress`, and the addresses in `Web.Servers` | Free addresses in that subnet |
| `DnsServers` | DNS servers that know the domain, see below. Leave it empty if the virtual network already uses them |
| `AzureDns` | `$true` only when the network uses Azure DNS and a DNS Private Resolver forwards the domain |
| `ServerOU` | Where the three computer accounts go |
| `DnsServer` | `Nearest` makes the DNS record on the domain controller the issuing CA uses |

### Connectivity and DNS

The connection has to be there already. If the domain is on premises, that is a VPN or ExpressRoute with routes in both directions. This script does not build or change one.

There are three ways for the new servers to find the domain. `Start-PkiSetup.ps1` asks which one is yours.

| Yours | What to set |
|---|---|
| A domain controller in Azure, or a DNS server on premises across the VPN | Its address in `DnsServers`. It is set on the three new servers only, so nothing else on the network changes |
| The virtual network already points at such servers | Nothing |
| The virtual network uses Azure DNS, and a DNS Private Resolver forwards the domain | `AzureDns = $true` |

No forwarding, private DNS zone or Private Link setup is needed for the first two. A DNS server that is not a domain controller works if it holds the zone of the domain, with its `_msdcs` records.

Before anything joins the domain, the issuing CA looks for the domain controllers through that DNS and tries TCP 389, 88, 135, 445 and 9389 on up to five of them. One that answers on all is enough. If none does, the run stops there and says which ports are closed on which one. RPC also needs TCP 49152 to 65535, and DNS port 53 on TCP and UDP.

Also needed:

- The subnet belongs to a site in Active Directory Sites and Services, the same one as the Azure domain controller. Otherwise the servers can pick a domain controller far away, and each step waits for replication.
- Network security groups between the subnet and the domain controller allow Active Directory traffic.
- If the domain controller is on premises behind a VPN that runs on a virtual machine and not on Azure VPN Gateway, the subnet needs a route table that sends the on-premises addresses to that machine, and the on-premises side needs a route back to the subnet.
- It is a domain controller you run. Microsoft Entra Domain Services does not give anyone the Enterprise Admins rights an enterprise CA needs.

The network, the region, the addresses and the DNS setting are checked before anything is created. The account, the site, the folder for the groups and any CA already in the forest are checked before anything but the three computer accounts is added to the domain.

If the domain also has domain controllers elsewhere, the last checks can fail until they have replicated. Run the same command again.

## What still needs a person

| When | What | Why |
|---|---|---|
| Start | The region, for a test forest | It cannot be changed afterwards |
| Start | A domain account in Enterprise Admins and Domain Admins, a backup password, one YES | It creates an authority the whole forest trusts |
| Start | A second YES if the domain already has another CA, or the distribution name is taken | Only the owner of the domain knows if that is fine |
| After | Keep the backup password outside Azure | Nothing here stores it |
| After | Decide where the root's own backup lives | It is only on the root's disk |
| After | Review who has rights on the root's resource group | See below |
| After | Deliver the root to everything group policy does not reach | [P 6.1] step 2 |
| After | Restore a backup once | A backup nobody has restored is a guess |
| Yearly | The root's revocation list | Not automated here |
| Half its life | The issuing CA's renewal | Not automated here |

The certificate templates need nobody. The script makes them from the built-in ones, with the settings in `PkiEstate.psd1`. After the first build, open the five in the console on the issuing CA and compare them with [P 5.1]. In a test forest, sign in to it through Bastion with the domain account. The Bicep deploys the free Developer tier, which is not offered in every region. It is left out where it does not exist, as in West US 2.

## What this root gives up

A true offline root is a machine you hold, with no network, in a place you control. This one is a stopped virtual machine.

- **Its key is in the subscription.** It is a software key on a managed disk. Anyone who can start the machine, run a command on it, or copy its disk has the key. With an offline root they would have to be in the room.
- **It was reachable while it was built.** The Azure agent can run commands on it as SYSTEM whenever it is on.
- **Nobody read the request before signing it.** The script checks that the file which arrived is the file that was sent, and that the certificate has the right name, issuer, lifetime and locations. It does not ask whether it should be signed at all.
- **One operator holds both ends.** The person who runs this controls the root, the issuing CA and the carry. There is no second pair of eyes.

What it does about that:

- The root has its own resource group, so access to it can be granted to fewer people.
- It has its own virtual network, joined to nothing. Nothing can reach in. Out, it can reach only Azure's own addresses on port 443, which Run Command needs.
- It never joins the domain and never sees a domain password. Its own administrator password is random, replaced at every step, and not kept.
- At the end both disks refuse export, the machine is deallocated, and the resource group gets a read-only lock, which also blocks starting it.

A subscription owner can undo every one of those. They stop accidents and slow an attacker down. They do not stop someone who owns the subscription. If that matters, keep the root's key in an HSM or on hardware you hold, and use the by-hand path.

## Passwords and keys

- Each CA key is made on its own server and stays there. What travels is the request, certificates and revocation lists, all public. The files pass through the machine you run this from, and are checked by hash at both ends.
- Each CA key is also in a backup, protected by your backup password. The root's stays on its own disk. The issuing CA's goes to the backup share.
- Each server makes a key pair for the run. Your passwords are encrypted to it before they leave your machine, so they are not in the Azure activity record, a command line or a log. The key and the working files are removed at the end. The exceptions are the passwords Azure needs to create a machine, including the first administrator of a test forest. Those go as secure parameters of the deployment.
- The domain account is used on the issuing CA, and on the domain controller of a test forest. The web servers run as SYSTEM. By default it also joins the web servers to the domain. Give `-JoinCredential` a lesser account and its password is never sent to them. It still copies files to their shares from the issuing CA.
- The other local administrator passwords are random and not kept. Reset them in the portal if you need them.

## What it changes in an existing domain

Three computer accounts, a new enterprise CA with its entries in the configuration partition, five templates, two groups, a DNS record, and two group policies linked where `GpoLinkTarget` says. The domain is checked before anything but the computer accounts is added.

Then it takes effect. Domain controllers and domain computers enrol by themselves at their next policy refresh, and users at their next sign-in, everywhere the two policies reach. To start smaller, set `GpoLinkTarget` to one organisational unit.

With ML-DSA there are three templates and one policy, and nothing enrols by itself.

## What to watch on the first run

- The size limit for a Run Command script is not documented. The largest one sent here is about 60 KB.
- The five templates are written to the directory by script. Compare them with [P 5.1] before you rely on them.
- Phases run as scheduled tasks. A domain policy that denies batch logon to administrators, or that only allows signed scripts, stops them.
- If a build of either CA fails halfway, delete both resource groups and start again. In an existing domain, remove the half-built CA from the directory first.

## Starting over

Delete both resource groups. For the root's group, remove the lock first. In an existing domain, [P 11.1] covers taking the authority out of the directory.
