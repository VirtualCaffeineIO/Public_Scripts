# Changelog

## 1.0.1 - 2026-12-09

Fixes from the first apply against a live tenant.

### Fixed

- The device group owner check read `groups/{id}/owners`, which in a live tenant returned nothing although the Intune Provisioning Client was an owner (a second add was refused as a duplicate). The first apply therefore created the device group and its owner, then stopped after 90 seconds waiting to see the owner. The check now reads `groups/{id}/owners/microsoft.graph.servicePrincipal`, which returns it. The same check decides drift on an existing device group, so 1.0.0 would also have reported a correctly owned group as drift. A re-run of 1.0.1 after a stopped 1.0.0 apply finds the group as Exists and continues.
- Report-only runs now print a "missing" line for the assignment filter, as they do for every other object.
- The summary export no longer passes `-NoTypeInformation`, which PowerShell 7 ignores and warns about.

## 1.0.0 - 2026-12-09

First release. The device preparation counterpart to `intune-tenant-bootstrap`.

### Added

- Report-only or apply build of one device class: the Intune Provisioning Client service principal, an assigned device group owned by it, a user group, a user-driven Microsoft Entra join device preparation policy, the policy's device group link, its assignment to the user group, and an assignment filter keyed on the policy name.
- Policy written against the current Device Preparation settings template, `70d256b3-6120-4f88-9e00-0972ec64fc83_1`, with every template reference read live on each run.
- Value validation against the live template before any write: option names, timeout range, custom message length, the device name rule, and the essential app limit.
- Device group link through `setEnrollmentTimeDeviceMembershipTarget`, with Intune's own validation result surfaced and a failed validation stopping the run.
- `Unverified` status for the device group link on an existing policy, because Graph does not route `retrieveEnrollmentTimeDeviceMembershipTarget`.
- Refusal to create a policy on a device group that is missing, dynamic, a Microsoft 365 group, role-assignable or not owned by the Intune Provisioning Client.
- Assignment only of a policy created and linked in the same run. An existing policy is never assigned, so a re-run after a failed link cannot assign a policy with no device group.
- Drift also reports settings the package does not write, the policy's platform and scope tags, and the filter's scope tags; an exclusion of the user group is drift.
- Logs and summary are still written under `-Apply -WhatIf`.
- Essential applications by exact display name among the supported Windows app types, written in the admin center's own reference format.
- Offline contract test, an end-to-end test against an in-memory Graph double seeded with the live template, PSScriptAnalyzer settings, and a GitHub Actions workflow.

### Known open

- The device group link cannot be read back through Graph.
- Essential scripts are not written by this version.
- Not yet run end to end with PowerShell against a tenant. The request bodies were sent individually to a test tenant on 2026-12-09 and accepted.
- An independent adversarial review on 2026-12-09 found a re-run path that could assign an unlinked policy; fixed before release, with regression tests.
