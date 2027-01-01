# Two-tier AD CS PKI, in phases

Companion scripts for the On-Prem PKI series on [virtualcaffeine.io](https://www.virtualcaffeine.io/guides/on-prem/#pki): an offline standalone root, an enterprise issuing CA, and two web servers that serve CRL and AIA over HTTP.

## Start here

```powershell
.\Start-PkiSetup.ps1
```

It opens a window and asks about your environment: who builds the servers, which domain, network, names, addresses, sizes, web address, lifetimes and certificates. Then it builds with your answers. Nothing is changed until you answer yes at the end. On a machine without a desktop it asks the same questions as text.

You choose one of three ways. All of them run the same scripts.

| | Azure, it creates the servers | Azure, on servers you built | By hand, on any servers |
|---|---|---|---|
| Domain | Yours, or a new test domain | Yours | Yours |
| Domain controller | Only created for a new test domain | Yours | Yours |
| Files to and from the root | It carries them | It carries them | You carry them |
| The root afterwards | A stopped virtual machine, which is not an offline one | The same | An offline machine you hold |
| Read | [azure/README.md](./azure/README.md) | [azure/README.md](./azure/README.md) | [The order below](#order-by-hand) |

## RSA or ML-DSA

The setup asks on its first page. **RSA is the default**, and the one to choose if you build only one.

| | RSA | ML-DSA |
|---|---|---|
| For | Daily work | Testing certificates that resist quantum computers |
| Keys | 4096 or 3072 bits, on both CAs | ML-DSA:87 on the root, ML-DSA:65 on the issuing CA and in the templates |
| Both CAs run on | Windows Server 2022 or 2025 | [Windows Server 2025 with KB5087539](https://learn.microsoft.com/windows-server/identity/ad-cs/ml-dsa-overview) (May 2026) or later. Anything older is refused before a CA is made |
| Clients | Any supported Windows | Windows 11 24H2 or 25H2 with KB5067036 (October 2025) or later. Older ones cannot check the certificates |
| Templates | Five. Computers, users and domain controllers enrol by themselves | Three: computers, users and web servers. For signing only, and only on request |

A CA cannot be switched from one to the other. To have both, build two, each with its own root: run the setup for RSA, then again for ML-DSA. The second run proposes other names, because the two must not share servers, resource groups, web address, CA names, templates or policies in one domain. It saves its answers in a file of its own. With ML-DSA in your own domain it proposes no place for the policy: give the OU of your test computers, or every computer the policy reaches will trust the test root.

## Status

**The Azure build has run for real five times in a lab, on 2026-12-30 and 2026-12-31: four times with RSA and once with ML-DSA.** Run it in a lab of your own before production.

| Real build | Started from | Result |
|---|---|---|
| New test domain | The command, with the example values | 51 checks, none failed. It took several runs, with fixes in between |
| New test domain | The setup window | All 19 steps in one go. 51 checks, none failed |
| Into an existing domain, with its one domain controller in Azure | The setup window | 113 minutes. 51 checks, none failed |
| New test domain, with the version that has the choice of keys | The setup window | 130 minutes, in one go. 51 checks, none failed |
| **ML-DSA**, into that same domain, beside the RSA one | The setup window | 152 minutes. 42 checks, none failed |

None of them had a backup share at first, so the backup of the issuing CA was left over. On the third one the same command was run again with a share. It carried on, made the backup, and passed 59 checks with none failing. Every step of the Azure build has now run for real at least once.

After the ML-DSA build, one of the RSA web servers got an ML-DSA certificate with `certreq`. Windows accepted it, and its RSA certificate was still valid.

**The same build showed a mistake, in every version before this one.** Computers asked for certificates from templates that did not allow them to do it by themselves. A new template gets full control for SYSTEM from the directory, automatic enrolment runs as SYSTEM, and so every computer took itself to be allowed. The issuing CA still refused whoever may not enrol, but every domain computer may enrol for the ML-DSA computer template, so they all got a certificate. With RSA it only causes refused requests. The scripts now take SYSTEM off, and the check fails if it is there. If you built with an earlier version, run `Invoke-PkiTemplates.ps1 -Step Create` again: it takes SYSTEM off and leaves the rest. The same change made by hand in that domain stopped it: the domain controller had asked four times, and did not ask again that day or after a restart the next day. Asking with `certreq` still worked. A build with the corrected scripts has not run in a real domain yet.

**What has not run for real**, only against stand-ins that record what Windows was asked to do:

- The by-hand way, and Azure with servers you built yourself.
- A domain on premises, reached over a VPN. In the existing domain test the DNS server addresses were given. The other two ways to find the domain were not used.
- Renewing the issuing CA, and the yearly revocation list of the root.
- `-Step Export` and `-Step Import` for templates.
- A load balancer in front of the web servers.

**What nobody has done yet:**

- Restore a backup, of either CA. For an ML-DSA root, `certutil -dump` said it could not check the key in the backup against the certificate, so do not rely on one yet.
- Compare the five templates with [P 5.1] in the console.
- Enrol from every template. The certificate that was checked is the one a web server got by itself, from the computer template.

On every change, the checks run the whole set against the stand-ins in Windows PowerShell 5.1 and PowerShell 7, and compare the commands with the build sheets. On real Windows Server 2022 and 2025 they also build a root CA, sign a request for an issuing CA, back the root up and set template permissions in a directory.

The scripts are not signed.

## Your values

The setup saves your answers in the `answers` folder, without passwords. Run it again to carry on, or to change them.

For values it does not ask about, or to skip it altogether, edit the file it made or `PkiEstate.psd1` itself. The values in `PkiEstate.psd1` are the example from the articles. Every script reads that one file. To check it, on any machine:

```powershell
.\Test-PkiEstate.ps1 -Phase Config
```

Common names, key type, key length, hash, the PKI host name and the root's validity are permanent once the root exists.

## Order, by hand

Every step accepts `-WhatIf`, which prints the plan and changes nothing. Copy the whole folder to each machine and use an elevated Windows PowerShell prompt.

| | Run on | Command | Sheet |
|---|---|---|---|
| 1 | Root | `Invoke-PkiRoot.ps1` | [P 2.1] |
| 2 | DNS server | `Invoke-PkiWebServer.ps1 -Step Dns` | [P 3.1] |
| 3 | Each web server | `Invoke-PkiWebServer.ps1 -Step Server` | |
| | *By hand* | *RootExport from the root to an admin machine* | |
| 4 | Admin machine | `Invoke-PkiWebServer.ps1 -Step RootFiles` | |
| 5 | Issuing CA | `Invoke-PkiIssuing.ps1 -Step Request` | [P 4.1] |
| | *By hand* | *The request to `CSR` on the root* | |
| 6 | Root | `Invoke-PkiIssuing.ps1 -Step Sign` | |
| | *By hand* | *RootExport to `Certs\Root` and SubExport to `Certs\Sub` on the issuing CA* | |
| 7 | Issuing CA | `Invoke-PkiIssuing.ps1 -Step Install` | |
| 8 | Admin machine | `Invoke-PkiTemplates.ps1 -Step Groups` | [P 5.1] |
| 9 | Admin machine | `Invoke-PkiTemplates.ps1 -Step Create` | |
| 10 | Issuing CA | `Invoke-PkiTemplates.ps1 -Step Publish` | |
| 11 | Admin machine | `Invoke-PkiTemplates.ps1 -Step AutoEnroll`. Not with ML-DSA | |
| 12 | Issuing CA | `Invoke-PkiOperations.ps1 -Step Trust`, then `-Step BackupIssuing` | [P 6.1] |
| 13 | Root | `Invoke-PkiOperations.ps1 -Step BackupRoot`, then shut it down | |

Later:

| When | Command | Sheet |
|---|---|---|
| Weekly | `Invoke-PkiOperations.ps1 -Step BackupIssuing` | [P 6.1] |
| Monthly | `Test-PkiEstate.ps1 -Phase Operations` | [P 6.1] |
| Yearly | `Invoke-PkiOperations.ps1 -Step RootCrl` on the root, carry the file, then `-Step PublishRootCrl` | [P 6.1] |
| Half the issuing CA's life | `Invoke-PkiRenewal.ps1 -Step Request`, `Sign`, `Install`, `Publish`, with the same two trips by hand | [P 6.2] |

The admin machine is a domain member with the RSAT ActiveDirectory and GroupPolicy modules. The Trust step needs GroupPolicy on the issuing CA. Steps 5, 7, 9 and the publishing steps need Enterprise Admins or a delegation of the same rights.

## Verify

`Test-PkiEstate.ps1 -Phase` takes `Config`, `Readiness`, `Root`, `WebServer`, `Issuing`, `Templates`, `Client` or `Operations`. `Readiness` is for before you start: it checks the account and the domain. It returns one object per check with Pass, Fail or Look, and exits 1 when anything failed. After a renewal, run `Issuing` again.

## Templates

`-Step Create` makes the five templates from [P 5.1]. Each is a copy of a built-in template with the settings listed in `PkiEstate.psd1`, which is what the console does when you duplicate one. Microsoft documents the settings but has no cmdlet that creates a template, so the script writes the objects to the directory itself.

You can still build them in the console from the sheet. The script leaves a template that already exists alone. `-Step Export` and `-Step Import` carry templates you edited to another forest.

Every template is checked before it is created. The script refuses one that disagrees with `PkiEstate.psd1` on who names the subject, the purposes, whether the key can be exported or whether a manager approves, and any template where the requester names the subject and the purpose is more than server authentication.

## Where the scripts differ from the sheets

- **Trust.** [P 6.1] step 1 describes the policy's Trusted Root store and names the condition where a valid root is [intermittently untrusted](https://learn.microsoft.com/en-us/troubleshoot/windows-server/certificates-and-public-key-infrastructure-pki/valid-root-ca-certificates-untrusted). The script goes straight to Microsoft's workaround, a registry preference.
- **User template.** The built-in User template puts the mail address in the certificate, and enrolment fails for anyone who has none in the directory. `CSJUserAuthentication` is for client authentication only, so the script leaves the address out. [P 5.1] step 3 does not mention it.
- **Distribution points on the root.** The script writes the whole list at once, so there are no default entries to remove first.

## What to watch on the first run

The real builds did not settle these:

- `certutil -renewCert ReuseKeys` may ask for a parent CA in a window. The next step only needs the request file it writes to the root of `C:`.
- **The templates.** The settings come from Microsoft's protocol documents. How a template's identifier object is named does not. They were created and published in the real builds, and nobody has looked at them in the console yet. After the first `-Step Create`, open each template in the console and compare it with [P 5.1].
- `-Step AutoEnroll` writes `AEPolicy` 7. Open the policy in the editor and confirm both boxes are ticked.

## What stays with a person

Carrying files to and from the root. The list of everything that does not get the root by policy. The restore rehearsal. Renewing with a new key, and renewing the root.

## Files

| | |
|---|---|
| `PkiEstate.psd1` | Your values |
| `PkiCommon.ps1` | Shared functions. Not run directly. |
| `azure/` | The one-command rollout and its Bicep |
| `templates/` | Optional template exports |
| `tests/` | Package checks, two runs against stand-ins (by hand, and on Azure), the setup window, and a real root CA on Windows Server |

Logs go to `C:\ProgramData\VCIO-PKI\Logs`. `Root_CA-Config.ps1` is now `Invoke-PkiRoot.ps1` and the first step of `Invoke-PkiIssuing.ps1`. `PKI-IIS_Config.ps1` is now `Invoke-PkiWebServer.ps1`.

## Author

Virtual Caffeine IO, https://virtualcaffeine.io
