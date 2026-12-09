# Intune Device Preparation Bootstrap

Version 1.0.0

This package audits or creates the tenant foundation for Windows Autopilot device preparation in a commercial Microsoft 365 tenant: the service principal it depends on, the device and user groups, a user-driven Microsoft Entra join device preparation policy, the link between the policy and its device group, and an assignment filter keyed on the policy name. It carries no tenant-specific identifiers.

It is the device preparation counterpart to [`intune-tenant-bootstrap`](../intune-tenant-bootstrap), which builds the classic Windows Autopilot foundation. The two can run in the same tenant. Any one device runs only one of the two paths, so decide per class of device which path it belongs on before building either.

Report-only is the default. Nothing is created without `-Apply`.

## Before your first apply

Run it report-only first. That is the default and needs no switch. Read the summary, then run again with `-Apply`.

After the apply, the user group exists and is empty. Add the users who will set up devices of this class, or no one receives the policy.

Then open the policy in the Intune admin center and look at its **Device group**. The package sets that link and Intune validates it at the time, but Microsoft Graph cannot read it back (see Known limits), so a later report-only run cannot confirm it for you.

## Safety model

- Report-only is the default.
- `-Apply` is required to create anything, and the run asks once for high-impact confirmation.
- `-WhatIf` and `-Confirm` are supported. `-Apply -WhatIf` signs in with the write scopes, writes nothing to the tenant, and still writes its log and summary.
- A tenant GUID is mandatory and is checked against the authenticated Microsoft Graph session.
- Existing objects are not updated or deleted, and that includes assignments. A policy that existed before the run is never assigned by the package, because its device group link cannot be read and an assignment replaces the policy's whole assignment list. Differences are reported as drift.
- Duplicate names stop the run instead of selecting an arbitrary object.
- The policy is not created when its device group is missing, dynamic, a Microsoft 365 group, role-assignable or not owned by the Intune Provisioning Client. Intune would reject the link, leaving a policy with no device group, and device preparation never starts for the users of such a policy.
- The policy's creation is recorded before the device group is linked, and only a policy created and linked in the same run is assigned. A link that fails or is rejected stops the run with the policy unassigned.
- Every setting value is checked against the live settings template before anything is written: option names, the timeout range, the custom message length, the device name rule and the essential app limit.
- Requests use pagination, retries for transient Graph errors, and consistency polling after creation. An assignment is reported Created only once it reads back.

## Requirements

- PowerShell 7 or later
- An Intune-licensed commercial Microsoft 365 tenant
- Permission to consent to the delegated Microsoft Graph scopes listed below
- `Microsoft.Graph.Authentication` 2.36.1 or later

The script can install the authentication module for the current user when `-InstallGraphModules` is supplied.

Device preparation itself needs Windows 11 24H2 or later, or 23H2 or 22H2 with KB5035942 or later, Microsoft Entra join, Intune automatic enrollment in scope for the users, and permission for those users to join devices to Microsoft Entra ID. The package does not change any of those tenant settings; the runbook lists them.

## Quick start

Open PowerShell 7 in this folder. Substitute the target tenant's Microsoft Entra tenant ID.

Audit without changing the tenant:

```powershell
./Invoke-IntuneDevPrepBootstrap.ps1 `
    -TenantId 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
```

Create only the missing objects:

```powershell
./Invoke-IntuneDevPrepBootstrap.ps1 `
    -TenantId 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' `
    -Apply
```

For device-code sign-in, add `-UseDeviceCodeAuth`. For a first run on a workstation without the Graph module, add `-InstallGraphModules`.

## Objects managed by the package

One run builds one device class. The class is the suffix on every name, and the default class is `Standard`. The names follow the convention in the virtualcaffeine.io device preparation build sheet.

| Object | Default name | Notes |
|---|---|---|
| Service principal | Intune Provisioning Client | App ID `f1346770-5b25-470b-88bd-d5744ab7952c`. Matched on app ID only: some tenants carry it as Intune Autopilot ConfidentialClient. Created if missing. |
| Device group | `GRP-DEV-DP-W11-UD-Standard` | Assigned security group, not role-assignable, owned by the service principal above. Devices are added to it during setup. Do not add members. |
| User group | `GRP-USR-DP-W11-UD-Standard` | Assigned security group, created empty. Add the users who set up devices of this class. An existing dynamic user group is accepted. |
| Device preparation policy | `DP-W11-UD-Standard` | User-driven, single user, Microsoft Entra joined. Settings below. Assigned to the user group. |
| Device group link | policy to device group | Set with Graph and validated by Intune when the policy is created. |
| Assignment filter | `FLT-W11-DP-UD-Standard` | `(device.enrollmentProfileName -eq "DP-W11-UD-Standard")`, generated from the policy name so the two cannot drift. |

The policy name is written into every device's `enrollmentProfileName` at enrollment, so filters and Conditional Access device filters key on it. Choose it once. A renamed object is a different object to this package, and a name beginning `OfflineAutopilotprofile-` is refused because a device can impersonate it.

For a second class, copy `IntuneDevPrepBootstrap.psd1`, change `Class` and the four names, and run with `-ConfigurationPath`.

## Policy settings

| Setting | Value | Why |
|---|---|---|
| Deployment mode | User-driven | A person signs in during setup and becomes the primary user. |
| Deployment type | Single user | One user per device. |
| Join type | Microsoft Entra joined | The only join type device preparation supports. |
| User account type | Standard User | Entra join makes the signing-in user a local administrator; this removes them before the desktop. |
| Minutes allowed before showing installation error | 60 | Covers the whole deployment. The template accepts 15 to 720. |
| Custom error message | Setup could not be completed... | The only thing a user sees when setup fails. |
| Allow users to skip setup after multiple attempts | No | Yes adds Continue anyway, which puts a device on the desktop without its essential apps. |
| Show link to diagnostics | Yes | Lets the user hand you logs from the failure page. |
| Language (Region) | Operating system default | Associated devices only. Not hidden when setup runs over Wi-Fi. |
| Automatically configure keyboard | Yes | Associated devices only. Not hidden when setup runs over Wi-Fi. |
| Hide Microsoft Software License Terms | Hide | Associated devices only. |
| Hide privacy settings | Hide | Associated devices only. |
| Hide change account options | Hide | Associated devices only. Needs company branding in Microsoft Entra ID. |
| Apply device name template | Yes, `%SERIAL%` | Associated devices only. Checked against the template's own naming rule before writing. |
| Allowed applications | none by default | Up to 25, by exact display name among the Windows app types device preparation supports, so an iOS or Android app of the same name does not interfere. Each must be Required on the device group and install in System context. |
| Company Portal desktop onboarding | No | Turn on only with Company Portal 11.2.2099.0 or later in the allowed applications. The package checks that some allowed application is listed; it cannot check the Company Portal version. |

**Associated devices only** means what it says. Those settings are written to the policy and take effect only on a device bound to the tenant through device association, which needs a physical device with a healthy TPM 2.0 running Windows 11 24H2 or 25H2 with KB5120998 or later. An unassociated device shows the normal Windows setup pages, including on Windows Pro the choice between personal use and work or school, and keeps whatever name Windows gives it.

The settings template ID, `70d256b3-6120-4f88-9e00-0972ec64fc83_1`, is configuration. Every instance and value template ID under it is read from the live template on each run rather than stored in the package, and the run stops if the template stops defining a setting the package writes.

## What it will not do

- **Associate devices.** Device association is done per device when hardware is received, one DeviceLink file per device, on physical hardware with a healthy TPM 2.0. It is not a tenant foundation.
- **Upload corporate identifiers or block personal enrollment.** Both are tenant-wide enrollment decisions with consequences beyond this policy. The runbook covers them.
- **Add scripts to the policy.** The policy supports up to 10 essential scripts. Version 1.0.0 does not write them, because the stored format has not been confirmed against a live tenant.
- **Build Windows 365 automatic mode.** That uses a different template and is attached to a Cloud PC provisioning policy.
- **Update or reconcile anything.** Drift is reported. The operator decides.

## Known limits

**The device group link cannot be read back.** Microsoft documents `retrieveEnrollmentTimeDeviceMembershipTarget`, but on 2026-12-09 Graph did not route it. The package can set the link and Intune validates it at that moment, but on an existing policy it reports the link as `Unverified` and asks you to look in the admin center. It never reports it as `Exists`.

**Policy-scoped calls use the quoted-key URL form,** `configurationPolicies('{id}')/...`. Tested live, `setEnrollmentTimeDeviceMembershipTarget` sent to `configurationPolicies/{id}/...` was rejected with "The Settings field is required", and an assignment sent that way answered 200 without the assignment appearing. The offline tests pin the working form.

**The 2024 just-in-time actions do not work against the current template.** Tested against `70d256b3`, `assignJustInTimeConfiguration` returns 400 NotSupported and `retrieveJustInTimeConfiguration` is not routed. Community scripts that use them will fail against policies on this template. This package never calls them.

## Delegated Microsoft Graph scopes

Report-only uses `Group.Read.All`, `DeviceManagementConfiguration.Read.All`, `Application.Read.All`, and `DeviceManagementApps.Read.All` only when allowed applications are configured.

Apply uses `Group.ReadWrite.All`, `DeviceManagementConfiguration.ReadWrite.All`, `Application.Read.All`, `Application.ReadWrite.All` only if the Intune Provisioning Client must be created, and `DeviceManagementApps.Read.All` only when allowed applications are configured.

Admin consent and the applicable roles are still enforced by Microsoft Entra and Intune. In Intune, a custom role needs the device preparation policy permissions and, under Enrollment programs, Enrollment time device membership assignment. Setting the device group's owner needs the right to set group owners in Entra.

## Results and logs

Transcripts and CSV and JSON summaries are written under the operating system's temporary folder by default:

```text
IntuneDevPrepBootstrapLogs/
  IntuneDevPrepBootstrap-YYYYMMDD-HHMMSS.log
  IntuneDevPrepBootstrap-YYYYMMDD-HHMMSS-summary.csv
  IntuneDevPrepBootstrap-YYYYMMDD-HHMMSS-summary.json
```

Set a persistent location with `-LogDirectory` and keep the summary from the first apply with the tenant change record; it holds the IDs of created objects.

Statuses are `Exists`, `Missing`, `Drift`, `Created`, `Unverified` (the device group link on an existing policy) and `Failed` (the device group link request failed or Intune rejected it). Drift compares every setting the package writes and also reports any setting on the policy it does not write, the policy's platform and scope tags, and the filter's scope tags.

## Package contents

- `Invoke-IntuneDevPrepBootstrap.ps1`, audit and apply entry point
- `IntuneDevPrepBootstrap.psd1`, class, names and settings
- `README.md`, this file
- `docs/RUNBOOK.md`, operational procedure, validation, recovery and troubleshooting
- `docs/DESIGN-DECISIONS.md`, locked behaviour and the evidence behind it
- `CHANGELOG.md`, version history
- `tests/Test-Package.ps1`, offline contract checks
- `tests/Test-OfflineRun.ps1`, end-to-end runs against an in-memory Graph double
- `tests/Invoke-Lint.ps1`, PSScriptAnalyzer
- `tests/fixtures/`, a reduced copy of the live Device Preparation settings template
- `tests/support/`, the offline Graph double
- Licensed under the repository root `LICENSE` (MIT)

## Offline tests

None of them contacts a tenant or needs the real Graph module.

```powershell
./tests/Test-Package.ps1    # contract checks: names, endpoints, safety switches, defaults
./tests/Test-OfflineRun.ps1 # report, apply, second pass, drift, refusals
./tests/Invoke-Lint.ps1     # PSScriptAnalyzer
```

`Test-OfflineRun.ps1` runs the real control path against a stand-in Graph module seeded with the settings template as read from a live tenant. It covers an empty tenant in both modes, a second pass after an apply, a device group without the right owner and a Microsoft 365 group in its place, the link being rejected, failing outright, or returned in Learn's wrapped shape, a re-apply after a rejected link, an exclusion in place of an assignment, a changed or unexpected setting on an existing policy, the service principal under its other name, essential applications including a name shared with iOS and Android apps, paged collections, `-Apply -WhatIf`, and configuration the template would refuse. The double stores what it is sent, so a clean second pass proves the package reads its own writes back consistently; that Graph returns the same shape was checked in the live lab.

## Current boundaries

- Commercial Microsoft Graph endpoints only. In sovereign clouds device association is not yet available, and this package is untested there.
- One device class per run.
- Microsoft Graph beta is used for configuration policies and templates, which change more often than v1.0. The settings template is re-read on every run so a change surfaces as a clear stop rather than a bad write.

For the controlled procedure, continue with [docs/RUNBOOK.md](docs/RUNBOOK.md).
