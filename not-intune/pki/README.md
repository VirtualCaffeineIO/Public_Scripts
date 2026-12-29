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

## Status

**None of this has been run against a real certificate authority, web server, domain or Azure subscription.** Every file parses in Windows PowerShell 5.1, and the whole set runs from start to finish there against stand-ins that record what Windows was asked to do. The recorded commands match the build sheets, apart from the differences listed below. What Windows does with them is not tested. Run it in a lab before production.

The scripts are not signed.

## Your values

The setup saves your answers in the `answers` folder, without passwords. Run it again to carry on, or to change them.

For values it does not ask about, or to skip it altogether, edit the file it made or `PkiEstate.psd1` itself. The values in `PkiEstate.psd1` are the example from the articles. Every script reads that one file. To check it, on any machine:

```powershell
.\Test-PkiEstate.ps1 -Phase Config
```

Common names, key length, hash, the PKI host name and the root's validity are permanent once the root exists.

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
| 11 | Admin machine | `Invoke-PkiTemplates.ps1 -Step AutoEnroll` | |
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

These come from the protocol documents or from practice, not from a run of these scripts:

- `certutil -renewCert ReuseKeys` may ask for a parent CA in a window. The next step only needs the request file it writes to the root of `C:`.
- **The templates.** The settings come from Microsoft's protocol documents. How a template's identifier object is named does not. After the first `-Step Create`, open each template in the console and compare it with [P 5.1].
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
| `tests/` | Package checks and two offline runs: by hand, and on Azure |

Logs go to `C:\ProgramData\VCIO-PKI\Logs`. `Root_CA-Config.ps1` is now `Invoke-PkiRoot.ps1` and the first step of `Invoke-PkiIssuing.ps1`. `PKI-IIS_Config.ps1` is now `Invoke-PkiWebServer.ps1`.

## Author

Virtual Caffeine IO, https://virtualcaffeine.io
