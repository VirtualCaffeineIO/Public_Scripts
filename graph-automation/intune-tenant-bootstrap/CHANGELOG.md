# Changelog

## Documentation corrections - 2026-12-09

No code change; the package is still 1.2.0.

- README requirements now state the `Microsoft.Graph.Authentication` floor the code enforces, 2.36.1. It still said 2.35.1.
- The design record and the runbook troubleshooting entry no longer list MDM management as an intake requirement. The rule stopped checking it in 1.2.0.
- The runbook's portal validation steps are numbered 1 to 8; two were numbered 6.
- README boundaries point to the new `intune-devprep-bootstrap` package for device preparation.
- Corrected the stated reason quality updates are off. 1.2.0 said the pre-provisioning technician flow is an autologon scenario that the update restarts would break. Microsoft documents that monthly security updates are not installed during the technician flow at all. The setting stays off for the two reasons that hold: 20 to 40 minutes and possible restarts, and unreliability without blocking device use, which contradicts fail-open. The offline test that paired pre-provisioning with quality updates now pairs fail-open with quality updates instead. No change to what the package writes.

## 1.2.0 - 2026-12-09

Revalidation pass. Every load-bearing claim in the package was re-checked against
Microsoft Learn on this date, three months after the last release. Most of it
held: classic Autopilot carries no deprecation signal, the Autopilot deployment
profile resource has no new properties and is still beta only, the Enrollment
Status Page settings surface is still beta only, the Intune Enrollment service
principal is unchanged, and all six dynamic membership attributes are current
with no deprecations. The changes below are what did not hold.

### Changed

- **Quality updates during OOBE are now off.** Intune defaults this to Yes on
  newly created Enrollment Status Page profiles, and the package previously
  followed that. It is wrong for this package. The setting adds 20 to 40 minutes
  and may restart the device, a restart breaks some autologon provisioning, and
  the Autopilot pre-provisioning technician flow is an autologon scenario that
  this package enables on both deployment profiles. Turning it on also carries a
  dependency the package will not meet: monthly security updates are only
  reliably installed when "Block device use until all apps and profiles are
  installed" is Yes, which contradicts the fail-open posture. Patching belongs to
  Update rings, which the ESP honours and which reach the whole estate rather
  than only devices passing through OOBE. A new offline test fails the package if
  pre-provisioning and forced quality updates are ever both enabled.
- **`managementType` removed from the existing-device intake rule.** It is
  documented as "Mobile device management (for mobile devices)" and is thin cover
  on a Windows group. The remaining clauses already carry the logic. Note that a
  tenant bootstrapped under 1.1.0 will now report that group as Drift rather than
  Exists, because the package never updates an existing object. That is correct
  behaviour and the operator decides whether to edit the rule by hand.
- Minimum `Microsoft.Graph.Authentication` version raised from 2.35.1 to 2.36.1.
- Configuration schema is `1.2`. A `1.1` file is rejected rather than partly
  honoured.
- CI checks out with `actions/checkout@v5`. The v4 action targets Node 20, which
  GitHub is deprecating on runners.

### Added

- **Configuration validation refuses any Autopilot profile name beginning with
  `OfflineAutopilotprofile-`.** A device enrolling through Autopilot for existing
  devices reports its own correlator ID, which Intune does not pre-register, and
  `enrollmentProfileName` on that device becomes `OfflineAutopilotprofile-<id>`.
  A profile named with that prefix could be impersonated by any device choosing
  the matching correlator ID, and every assignment filter keyed on the profile
  name would follow it. The package already matched whole profile names with
  `-eq` rather than a prefix, so it was correct by accident; it is now correct on
  purpose, with offline tests over both the names and the run-time check.
- **Enrollment Status Page tenant ceiling.** A tenant holds at most 51 of these
  profiles, the built-in default plus 50. An apply run now stops before the
  ceiling, and warns within five of it, rather than letting Graph fail with a
  message that does not explain itself.
- Runbook: the Web Account Manager sign-in popup can hang when the session has no
  interactive desktop of its own, which is the normal case on a jump box.
  `Set-MgGraphOption -DisableLoginByWAM $true` is the escape hatch and it
  persists across sessions.
- Runbook: the post-apply portal check now includes confirming quality updates
  read No, and asks the operator to capture a beta `GET` of a
  created ESP profile.
- README and design record: the three assignment filters this package creates are
  usable on Enrollment Status Page assignments, because the ESP picker accepts
  filters built on `enrollmentProfileName`. Windows Autopilot deployment profiles
  do not take assignment filters at all.
- Design record: why the intake group deliberately breaks Microsoft's rule about
  building Autopilot groups only from Autopilot attributes, and why the warning
  behind that rule cannot apply to a group whose entire purpose is devices that
  have no Autopilot attributes yet.

### Known open

The Graph property behind "Block device use until all apps and profiles are
installed" has not been identified. Walking the portal's eleven ESP settings
against the beta resource's twelve properties leaves it unaccounted for, and the
only candidate by elimination carries a documented description for a different
setting. The package does not set it and says so. One `GET` of a real profile
would settle it.

## 1.1.0 - 2026-08-20

Correctness and public-release pass. The 1.0.0 package was never published.

### Fixed

- Enrollment Status Page objects are read and written through the Microsoft Graph beta endpoint. The v1.0 `windows10EnrollmentCompletionPageConfiguration` resource carries only the inherited enrollment-configuration properties plus `allowNonBlockingAppInstallation`, so the 1.0.0 write path discarded `allowDeviceUseOnInstallFailure`, `installProgressTimeoutInMinutes`, `customErrorMessage`, `selectedMobileAppIds`, `showInstallationProgress`, `installQualityUpdates`, `trackInstallProgressForAutopilotOnly`, `disableUserStatusTrackingAfterFirstUser` and `roleScopeTagIds` while reporting the profile as created. The fail-open guarantee this package exists to make was not being applied.
- ESP drift detection reads properties through the safe accessor. Under `Set-StrictMode -Version Latest` the previous direct property access raised `PropertyNotFoundException` against any response that omitted a property.
- Enrollment Status Page priority is configuration (`Esp.PilotPriority`, `Esp.ProductionPriority`) rather than the literals 1 and 2. Priority orders every ESP in the tenant, so the previous hardcoded values silently produced ambiguous evaluation order in any tenant that already ran custom pages. An apply run now stops on a collision and names the profile holding the priority.
- The nested out-of-box-experience complex type declares `#microsoft.graph.outOfBoxExperienceSetting`, matching the documented payload form.
- Graph throttling honours the `Retry-After` response header, falling back to the local backoff curve only when the header is absent.
- `Invoke-GraphRequestWithRetry` raises rather than returning nothing if the retry loop is ever exhausted without a response or a thrown error.

### Changed

- Renamed every function assigning to a PowerShell automatic variable (`$profile`, `$matches`) and every function using an unapproved verb or a plural noun. `Ensure-*` became `Initialize-*`, `Normalize-Text` became `ConvertTo-NormalizedText`, `Escape-ODataString` became `ConvertTo-ODataLiteral`.
- The apply confirmation is passed into `Invoke-TenantBootstrap` as a script block rather than reaching for `$PSCmdlet` through dynamic scope from a non-advanced function. Behaviour is unchanged.
- Configuration schema is `1.1`. A `1.0` file is rejected rather than partly honoured.

### Added

- `PSScriptAnalyzerSettings.psd1`, a GitHub Actions workflow running the offline contract test and the analyzer, `LICENSE` (MIT) and `.gitignore`.
- Offline assertions covering the ESP endpoint choice, the ESP priority contract, the documented `@odata.type` form, and the absence of assignment to automatic variables.
- The tenant-local GUID check is now a pattern scan rather than a literal comparison, so no former tenant's object ID appears anywhere in the repository, including inside the test that used to assert its absence.

## 1.0.0 - 2026-08-19

- Repackaged the tenant bootstrap as a generic, configuration-driven PowerShell 7 tool.
- Added mandatory tenant GUID input and authenticated-tenant verification.
- Made report-only the default and added explicit `-Apply`, `-WhatIf`, and `-Confirm` behavior.
- Locked canonical names for dynamic groups, Autopilot profiles, assignment filters, and ESP profiles.
- Generated filter rules from canonical profile names to prevent naming drift.
- Converted the existing-device group into a continuous company-owned Windows intake queue that clears after `[ZTDId]` appears.
- Excluded personal devices from the broad existing-device and all-Autopilot groups.
- Removed the tenant-specific ESP mobile-app object ID and defaulted selected blocking apps to none.
- Preserved fail-open ESP behavior.
- Made ESP assignment creation additive so unrelated assignments are preserved.
- Added conditional permission elevation for creation of the Microsoft Intune Enrollment service principal.
- Added Graph pagination, transient-error retries, consistency polling, duplicate-name protection, drift reporting, transcripts, and CSV/JSON summaries.
- Added an operator runbook, decision record, package overview, and offline contract checks.
