# Design Decisions

Status: Agreed and locked for package version 1.0.0. Graph surface confirmed against a live commercial tenant on 2026-12-09.

## A separate package, not a mode of the classic one

`intune-tenant-bootstrap` builds classic Windows Autopilot and has been run against a tenant. Device preparation builds different objects on a different Graph surface, and one of its calls is not readable back. Folding it into the classic package as a switch would put a working tool at risk for no gain. The two packages share their safety model, their request and logging plumbing, and their test approach, and nothing at run time.

## Tenant selection and execution safety

Unchanged from the classic package: a mandatory tenant GUID checked against the authenticated session, report-only by default, `-Apply` plus one high-impact confirmation, commercial endpoints only, and no update or delete of an existing object, assignments included. The request helper accepts only GET and POST. Drift is reported for the operator to decide.

## What device preparation is in Graph

A device preparation policy is a Settings Catalog `deviceManagementConfigurationPolicy` on the beta endpoint, with `technologies` `enrollment`, `platforms` `windows10`, and a template reference. Two templates named Device Preparation exist:

- `70d256b3-6120-4f88-9e00-0972ec64fc83_1`, used by policies the admin center created in 2026. It carries the association-only settings (language, keyboard, licence terms, privacy, change account options, device name template) and Company Portal desktop onboarding.
- `80d33118-b7b4-40d8-b15f-81be745e053f_1`, the 2024 template community scripts use. It lacks every association-only setting.

The package writes against `70d256b3`. The template ID is configuration. Everything under it, every instance template ID, value template ID, option item ID and value rule, is read from the live template on each run and never stored. The run stops if the template stops defining any setting the package writes. Option values are chosen by display name (`Standard User`, `Hide`, `Operating system default`) and resolved against the template, so a configuration file reads like the admin center.

Every value is validated against the template before any write: timeout range, custom message length, the device name rule (Microsoft's own regular expression, read from the template), the essential app limit, and the existence of each named option.

## The device group link

The device group is not a setting on the policy. It is set with `setEnrollmentTimeDeviceMembershipTarget`, body `{"enrollmentTimeDeviceMembershipTargets":[{"targetType":"staticSecurityGroup","targetId":"<id>"}]}`. Intune validates the group as it writes and returns `validationSucceeded` with a per-group error code. Read live, both sit at the top level of the response; Learn's generated example wraps them in `value`, and the package accepts either. Anything other than success stops the run and names the code. The link is sent straight after the create, using the ID the create returned, and a 404 on it is retried because the policy may not yet be visible to the action.

What does not work, tested 2026-12-09:

- `retrieveEnrollmentTimeDeviceMembershipTarget` is documented and not routed ("No OData route exists"). The link cannot be read back.
- `retrieveJustInTimeConfiguration` is not routed.
- `assignJustInTimeConfiguration`, the 2024 mechanism, routes and returns 400 NotSupported for this template.
- The template defines a `devicesecuritygroupids` setting, but policies created by the admin center do not use it, so neither does the package.

Consequences. The link is set only on a policy the package creates. On an existing policy the summary carries a `DeviceGroupLink` row with status `Unverified`, never `Exists`, and sends the operator to the admin center. Revalidation should retry the retrieve action each time.

## Policy-scoped URLs use the quoted-key form

Every call scoped to one policy is addressed as `configurationPolicies('{id}')`. In the live test, `setEnrollmentTimeDeviceMembershipTarget` sent to `configurationPolicies/{id}/...` was rejected with "The Settings field is required", and an assignment sent to `configurationPolicies/{id}/assign` answered 200 with an empty body while no assignment was visible seconds later. Both worked in the quoted-key form. A contract test pins the form.

## The device group must be usable before the policy exists

Enrollment time grouping needs an assigned security group (not dynamic, not a Microsoft 365 group, not role-assignable) whose owner is the Intune Provisioning Client service principal. Intune rejects the link to a group without that owner, and a policy with no device group never starts device preparation for its users. The silent failure is the later one: an owner removed after the link, which leaves devices unable to join the group so nothing assigned to it arrives. The package checks the owner by app ID on every run, reports a group without it as drift, and refuses to create the policy on top of it. An existing group is never given an owner by the package, consistent with never modifying an existing object.

The owner reference is written immediately after the group is created. In the live test it succeeded first time; a 404 on that call is still retried on the throttling backoff, because a freshly created group can briefly be invisible to another service.

## The Intune Provisioning Client service principal

App ID `f1346770-5b25-470b-88bd-d5744ab7952c`. In some tenants it is named Intune Autopilot ConfidentialClient. The package matches on app ID only and records a different display name as a note, not drift. `Application.ReadWrite.All` is requested only in an apply run that finds it missing.

## Assignment

The policy is assigned to the user group through the `assign` action, which replaces the whole assignment list. The package assigns only a policy it created and linked in the same run, so the replacement never touches an existing policy, and a re-run after a failed or rejected link never assigns a policy that may have no device group. An existing policy without the assignment is reported Missing with an instruction to confirm its device group and assign it by hand. Only a `groupAssignmentTarget` for the user group counts; an exclusion of the user group is drift. The assignment is reported Created only after it reads back, which also catches an assign call that answers 200 and does nothing.

## Settings and why

- **User account type: Standard User.** Entra join adds the user to local Administrators; this removes them before the desktop.
- **Allow skip after failure: No.** Yes puts a device on the desktop without its essential apps. Turn it on only where Conditional Access requires a compliant device for data.
- **Desktop onboarding: off.** It needs Company Portal 11.2.2099.0 or later in the allowed applications. Configuration validation refuses it with no applications listed.
- **Associated-device settings are written anyway.** They have no effect until a device is associated, and they are ready when it is. The README says so plainly so nobody reads them as active on unassociated devices.
- **Device name template `%SERIAL%`.** Matches the classic package. Validated against the template's rule.
- **Essential apps by display name.** Matched only among the Windows types device preparation supports (Win32, MSI and MSIX line-of-business, WinGet Store, Microsoft 365, Enterprise App Catalog and its auto-update variant), so an iOS or Android app with the same name does not make a name ambiguous. Resolved to exactly one Intune app at run time and written as the compact JSON reference the admin center stores, `{"id":"<id>","type":"<odata type>"}`. Drift compares app IDs, not JSON text.
- **No essential scripts in 1.0.0.** The policy accepts up to 10. Their stored format has not been confirmed live, and the package does not write formats it has not seen.

## Naming

Names follow the device preparation build sheet convention, with the device class as the suffix: `DP-W11-UD-<Class>`, `GRP-DEV-DP-W11-UD-<Class>`, `GRP-USR-DP-W11-UD-<Class>`, `FLT-W11-DP-UD-<Class>`. The filter rule is generated from the policy name. A policy name beginning `OfflineAutopilotprofile-` is refused, for the same impersonation reason as in the classic package.

## Lab evidence

On 2026-12-09, in a commercial test tenant, the exact bodies this package builds for a `LabTest` class were sent through Graph Explorer: device group create, owner reference, user group create, policy create, device group link, and assign. Each succeeded. The admin center showed the policy with Assigned Yes, Device group Yes, the package's device group, 16 settings matching the README table including the device name child setting, and the user group assignment. The filter body is the classic package's, which created filters in the same tenant on 2026-10-22; Graph Explorer itself could not reach the assignmentFilters collection. The lab objects were then removed.

In the same session an unfiltered `configurationPolicies` list with the package's `$select` returned the tenant's existing device preparation policy with `technologies` `enrollment` on its first page, which is how the package finds an existing policy.

The package has not yet been run end to end with PowerShell against a tenant, and no device has yet been provisioned through a policy it created.
