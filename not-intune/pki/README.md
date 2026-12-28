# Two-tier AD CS PKI scripts

Companion scripts for the On-Prem PKI series on [virtualcaffeine.io](https://www.virtualcaffeine.io/guides/on-prem/#pki): an offline standalone root, an enterprise issuing CA, and two web servers that serve CRL and AIA over HTTP.

| Script | Run on | Covers |
|---|---|---|
| `Root_CA-Config.ps1 -Role Root` | The offline root (workgroup machine) | [P 2.1] steps 1 to 8 |
| `PKI-IIS_Config.ps1` | Each web server | [P 3.1] steps 2 to 5 |
| `Root_CA-Config.ps1 -Role Issuing` | The issuing CA (domain member) | [P 4.1] steps 1 and 2, up to the certificate request |

```powershell
# On the root
.\Root_CA-Config.ps1 -Role Root -OrgName CatSnackJack -DomainDN 'DC=catsnackjack,DC=com' -PkiHost pki.catsnackjack.com

# On each web server
.\PKI-IIS_Config.ps1 -IssuingCAComputer SUBCA

# On the issuing CA
.\Root_CA-Config.ps1 -Role Issuing -OrgName CatSnackJack -DomainDN 'DC=catsnackjack,DC=com' -PkiHost pki.catsnackjack.com
```

## What the scripts do not do

- Cross the air gap. Carrying the request to the root, signing it, and carrying the certificate back is done by hand from [P 4.1] steps 3 to 7.
- Finish the issuing CA after its certificate is installed (validity ceiling, CRL schedule, distribution points).
- Create the DNS record for the shared name, or copy the root certificate and CRL to the web servers.
- Enable the Audit Object Access policy that `AuditFilter` depends on.
- Create certificate templates, distribute trust, or take backups.

## Status

Rewritten 2026-12-28 to match the build sheets. Both files parse cleanly and the generated `CAPolicy.inf` text was checked in PowerShell 7. Neither script has been run against a live CA or IIS server since the rewrite. Run them in a lab before production. A phased set covering the whole series is planned to replace them.

Defaults: RSA 4096 and SHA-256 for both authorities, a 25 year root, a 5 year issuing CA certificate, a 52 week root CRL with a 6 week overlap, delta CRLs off.
