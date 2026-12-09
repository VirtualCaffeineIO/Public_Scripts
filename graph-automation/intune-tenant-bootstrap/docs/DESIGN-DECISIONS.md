# Design Decisions

Status: Agreed / Locked for package version 1.2.0. Revalidated against Microsoft Learn 2026-12-09.

## Tenant selection and execution safety

- A Microsoft Entra tenant GUID is mandatory at the start of every run.
- The authenticated Graph context must match that GUID.
- Report-only is the default. Creation requires the explicit `-Apply` switch and PowerShell confirmation semantics.
- Version 1 supports commercial Microsoft Graph endpoints only.
- Enrollment Status Page objects are read and written through the Microsoft Graph beta endpoint. The v1.0 `windows10EnrollmentCompletionPageConfiguration` resource exposes only the inherited enrollment-configuration properties plus `allowNonBlockingAppInstallation`. Writing the package's ESP body to v1.0 discards the fail-open setting, the installation timeout, the custom error message and the selected application list without reporting an error.
- Existing objects are not silently modified or deleted. Material differences are reported as drift.

## Existing-device Autopilot onboarding

`Onboard Existing Devices to Autopilot` is a continuous conversion profile for existing Intune-managed Windows devices that are not yet registered with Autopilot.

The intake group requires:

- Windows;
- company ownership; and
- no `[ZTDId]` physical ID.

Until 1.2.0 the rule also required MDM management through `managementType`. That clause was dropped in 1.2.0; see below.

The profile converts targeted devices into Autopilot without applying an OrderID/Group Tag. After `[ZTDId]` appears, the device no longer matches the intake group and leaves automatically. Personal devices are excluded.

This is intentionally a dynamic, self-clearing intake queue. Processing is asynchronous rather than instantaneous.

### Why this group breaks the Autopilot attribute rule on purpose

Microsoft's current device group guidance says to build Autopilot groups only from Autopilot device attributes, because other attributes are not populated at registration time and a device may not be in the group before provisioning, which can produce unexpected configuration during OOBE.

The two Group Tag groups obey that rule exactly. Their membership rules are bare `devicePhysicalIds` expressions matching Microsoft's own worked examples, with nothing else in them.

The intake group cannot obey it, and the reason is structural rather than an oversight. Its entire purpose is to find devices that have no Autopilot attributes yet, so there are none to key on. The warning is about devices needing to be in a group *before* provisioning begins. This group targets devices that are already enrolled and already have a desktop, and the thing it triggers is registration, not provisioning. No OOBE is in flight, so the failure the warning describes has no opportunity to occur.

`managementType` was dropped from the rule in 1.2.0 regardless. It is documented as "Mobile device management (for mobile devices)", which is thin cover on a Windows group, and the remaining clauses already carry the logic: Windows, company owned, and no `[ZTDId]`.

**Upgrading from 1.1.0 changes this rule.** The package never updates an existing object, so a tenant bootstrapped under 1.1.0 will report the intake group as Drift rather than Exists. That is correct behaviour and the operator decides whether to edit the rule by hand.

## Locked naming contract

Dynamic groups:

- `Autopilot Tag - EntraID-PilotDevice`
- `Autopilot Tag - EntraID-ProdDevice`
- `Autopilot Devices - All Corporate Autopilot Devices`
- `All Corporate Windows Devices Not in Autopilot`

Autopilot profiles:

- `Deployment EntraID Pilot Devices`
- `Deployment EntraID Prod Devices`
- `Onboard Existing Devices to Autopilot`

Assignment filters:

- `Autopilot Filter - EntraID-PilotDevice`
- `Autopilot Filter - EntraID-ProdDevice`
- `Autopilot Filter - EntraID-PilotAndProdDevices`

Enrollment Status Page profiles:

- `Windows 11 EntraID Pilot Devices`
- `Windows 11 EntraID Prod Devices`

The filter names use the singular Group Tag values. Autopilot profile names remain plural because they describe profiles used by multiple devices. Filter rules are generated from the canonical profile names, so the rule strings remain aligned.

## Enrollment Status Page behavior and apps

- ESP is fail-open: a user may continue after installation failure.
- No Company Portal deployment is added.
- No tenant-specific app object GUID is embedded. The predecessor script carried one, and it was removed rather than reproduced here: an Intune mobile-app object ID is local to the tenant that created it and is meaningless, or wrong, anywhere else.
- The default selected blocking-app list is empty.
- Future selected blocking apps, if approved, are configured by exact display name and resolved to the current tenant's object IDs at run time.
- `allowNonBlockingAppInstallation` is enabled only when selected blocking apps are configured; with the default empty list it remains disabled and immaterial.

## Quality updates during the out of box experience

The ESP can check Windows Update for monthly security update releases at the end of OOBE. Intune defaults this to Yes on newly created profiles and No on pre-existing ones. This package sets it to No deliberately, and the reasoning is worth keeping because the default pulls the other way.

Two things decide it. The first is that the setting adds 20 to 40 minutes to provisioning and may restart the device, and after a restart the user is not signed back in automatically. Microsoft recommends No where restarts break autologon provisioning.

An earlier version of this record said the pre-provisioning technician flow was such a scenario and that the two settings were in direct conflict. That was wrong. Microsoft documents that monthly security updates are not installed during the technician flow at all; the setting is honoured only in the user flow. The decision does not rest on it.

The second is a dependency this package will not satisfy. Microsoft states that to ensure monthly security update releases are installed, *Block device use until all apps and profiles are installed* must be set to Yes, because at No the device can exit the ESP before Windows Update for Business policies and the updates are applied. Setting that to Yes contradicts the fail-open posture below, which exists so that a failed app install never strands a user at a locked screen. Choosing fail-open means accepting that forced quality updates would be unreliable, and a setting that is on but unreliable is worse than one that is off and honest. An offline test fails the package if forced quality updates are ever enabled alongside the fail-open setting.

Patching belongs to Update rings, which the ESP honours and which cover every device rather than only those passing through OOBE.

**Open item.** The Graph property behind *Block device use until all apps and profiles are installed* has not been identified. Walking the portal's eleven ESP settings against the beta resource's twelve properties leaves it unaccounted for, and the only candidate by elimination carries a documented description for a different setting. A single `GET` of a real ESP profile from the beta endpoint, taken in a tenant where that toggle is known to be Yes, would settle it. Until then the package does not set it and says so.

## Enrollment Status Page priority

Priority orders every Enrollment Status Page in the tenant, not only the two this package owns. Priority 0 belongs to the built-in default profile. Because the value is tenant-wide rather than per-object, creating a profile at a priority another profile already holds produces ambiguous evaluation order instead of an error, and the ambiguity surfaces later as a device receiving the wrong page.

The package therefore treats priority as configuration (`Esp.PilotPriority`, `Esp.ProductionPriority`), refuses to create over an occupied priority, and reports the holder by name so the operator chooses the free value deliberately.

## Assignments and tenant coexistence

- Missing expected assignments are added.
- Existing unrelated ESP assignments are preserved by posting an individual enrollment-configuration assignment instead of using a replace-style assignment operation.
- Extra assignments are reported as drift so the operator can verify they are intentional.
- Duplicate object display names stop the run.
- A tenant holds at most 51 Enrollment Status Page profiles, the built-in default plus 50. The run stops before the ceiling rather than letting Graph fail with a message that does not explain itself.

## Profile naming and the offline correlator

A device enrolling through Autopilot for existing devices reports its own correlator ID, which Intune does not pre-register, and `enrollmentProfileName` on that device becomes `OfflineAutopilotprofile-<correlator ID>`. A deployment profile named with that prefix could therefore be impersonated by any device choosing the matching correlator ID, and every assignment filter keyed on the profile name would follow it somewhere it should not.

Two defences, both now enforced. Every filter rule this package writes matches the whole profile name with `-eq` rather than a prefix or a substring. And configuration validation refuses any profile name beginning with `OfflineAutopilotprofile-`, with an offline test covering both the names and the run-time check.

## Permissions

- Read-only delegated permissions are requested during report-only runs.
- Write permissions are requested during apply runs.
- `Application.ReadWrite.All` is requested only if an apply run discovers that the Microsoft Intune Enrollment service principal is missing.
- Intune application read permission is requested only when optional blocking-app display names are configured.

## Reliability and evidence

- Every Graph collection is paged.
- HTTP 429 and retryable 5xx responses use exponential backoff.
- Newly created objects are polled until they become visible or the configured timeout expires.
- Each run produces a transcript and machine-readable CSV/JSON summary.
- Offline contract checks protect the locked names, personal-device exclusion, fail-open ESP setting, empty default app list, and removal of the legacy tenant-specific GUID.
