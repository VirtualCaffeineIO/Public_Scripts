# Intune Device Preparation Bootstrap Runbook

## Purpose

Use this runbook to audit and establish the Windows Autopilot device preparation foundation for one class of device in a commercial Microsoft 365 tenant. Always run report-only first and keep the output with the tenant's change record.

## 1. Decide the class and the path

Device preparation and classic Windows Autopilot can both run in one tenant, but any one device runs only one of them. A device that is registered for classic Autopilot and not associated runs its classic profile. An associated device runs device preparation whether or not it is also registered.

Build this package for a class only if that class belongs on device preparation: new, user-driven, Microsoft Entra joined Windows 11 devices with one primary user. Hybrid join, pre-provisioning, self-deploying, Windows 10, and devices that must not reach the desktop before user-targeted configuration lands stay on classic Autopilot and the [`intune-tenant-bootstrap`](../../intune-tenant-bootstrap) package.

## 2. Prepare

1. Confirm the exact Microsoft Entra tenant GUID from the target tenant's Overview page.
2. Confirm the operator holds the Intune and Entra roles needed and may grant or receive consent for the documented delegated Graph scopes. Creating the device group's owner needs the right to set group owners.
3. Use PowerShell 7 or later.
4. Review `IntuneDevPrepBootstrap.psd1`: the class, the four names, the policy settings and the associated-device settings.
5. Leave `AllowedAppDisplayNames` empty unless the essential apps already exist in Intune, are assigned **Required** to the device group name you are about to create, and install in **System** context. An app that is selected but not assigned shows as Skipped and the deployment continues without it.
6. Confirm these tenant settings, which the package reads nowhere and changes nowhere:
   - **Windows automatic enrollment**: MDM user scope is All, or Some with a group that will contain the user group's members. A user outside MDM scope joins Entra ID during setup and never enrolls.
   - **Users may join devices to Microsoft Entra**: All, or Selected with those users included.
   - **Company branding** in Microsoft Entra ID, if you keep Hide change account options on.
7. Choose a persistent log directory for the change record.

## 3. Run the offline checks

From the package root:

```powershell
./tests/Test-Package.ps1
./tests/Test-OfflineRun.ps1
./tests/Invoke-Lint.ps1
```

No tenant is contacted by any of the three. Do not proceed with a modified package unless every check passes.

## 4. Audit the tenant

```powershell
./Invoke-IntuneDevPrepBootstrap.ps1 `
    -TenantId 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' `
    -LogDirectory 'C:\IntuneBootstrapLogs\CustomerName'
```

Use `-UseDeviceCodeAuth` when interactive browser sign-in is not suitable. Add `-InstallGraphModules` only if the authentication module is missing. Stop immediately if the authenticated tenant is not the one you meant.

The run reads the live settings template before anything else. If it stops there, Microsoft has changed or retired the template; do not edit around it. Check `configurationPolicyTemplates` for the current Device Preparation template and revalidate the package.

## 5. Review the report

| Status | Meaning | Operator action |
|---|---|---|
| `Exists` | A matching object with the expected configuration was found | None |
| `Missing` | An apply run would create it | Confirm that creation is intended |
| `Drift` | The name exists but settings, type or owner differ | Review by hand; the package will not change it |
| `Unverified` | The device group link on an existing policy, which Graph cannot read | Open the policy in the admin center and confirm its Device group |
| `Created` | An apply run created it | Validate and keep its recorded ID |
| `Failed` | Intune rejected the device group link | See Recovery |

A device group that reports drift because the Intune Provisioning Client is not an owner will stop an apply before the policy is created. Add the owner by hand, or remove the group and let the package create it.

## 6. Apply

```powershell
./Invoke-IntuneDevPrepBootstrap.ps1 `
    -TenantId 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' `
    -Apply `
    -LogDirectory 'C:\IntuneBootstrapLogs\CustomerName'
```

Read the confirmation target and confirm only if the tenant ID is the one you intend. The run is additive: it creates missing objects, links the device group to a newly created policy, and assigns that new policy to the user group. It never assigns a policy that existed before the run. If the policy exists without its assignment, the summary says so; confirm the policy's Device group in the admin center and assign it by hand.

## 7. Validate in the portals

1. Microsoft Entra admin center: the device group is an **Assigned** security group with **Intune Provisioning Client** (or Intune Autopilot ConfidentialClient) as owner and no members. The user group exists.
2. Add the users who will set up devices of this class to the user group.
3. Intune admin center, Device preparation policies: the policy shows **Assigned Yes** and **Device group Yes**. Open it and confirm the Device group is the package's device group, the settings match the README table, and the assignment is the user group.
4. Intune admin center, Assignment filters: the filter exists and its rule names the policy exactly.

## 8. Run the end-to-end test

Use a Windows 11 test device that meets the device preparation requirements, starting at the first setup screen with a wired network.

1. Sign in as a member of the user group. Setup shows the device preparation progress page, installs the essential apps if any, and reaches the desktop.
2. On the device, `dsregcmd /status` reports `AzureAdJoined : YES`.
3. As the signed-in user, `whoami /groups /fo csv | ConvertFrom-Csv | Where-Object SID -eq 'S-1-5-32-544'` returns nothing: the user is not a local administrator.
4. In Intune, the device's enrollment profile is the policy name. Its ownership is Corporate when the tenant has no Windows corporate identifiers uploaded, or when the device is listed as a corporate identifier or associated. In a tenant that uses corporate identifiers, an unlisted, unassociated device enrolls as Personal.
5. The device is a member of the device group. If it is not, check the **Enrollment time grouping failures** report, which can take up to 20 minutes to show a failure, and recheck the group owner.

The settings marked associated devices only take effect only on a device associated with the tenant. A virtual machine cannot be associated.

## 9. Re-run and keep evidence

After the test, run report-only again. Readable objects should report `Exists` and the device group link `Unverified`. Keep:

- the package version and the configuration file used
- the pre-apply report
- the apply transcript and CSV and JSON summary
- the post-apply report
- the operator, tenant ID, date and change record

Do not keep access tokens or paste authentication output into tickets.

## Recovery and rollback

The package has no delete path, because removing a policy or group can affect devices already provisioned through it.

If the device group link fails, whether Intune rejects it, the request errors or it times out, the policy exists without a device group and without an assignment. A re-run will report it as existing, the link as Unverified and the assignment as Missing, and will not assign it. Either fix the group (owner, type) and set the device group on the policy in the admin center, then assign the policy by hand; or delete the policy and run the apply again so the package creates, links and assigns it in one pass.

The link can also be removed with Graph: `POST https://graph.microsoft.com/beta/deviceManagement/configurationPolicies('{id}')/clearEnrollmentTimeDeviceMembershipTarget`, using the quoted-key form.

To reverse an apply:

1. Capture the apply summary. Use only object IDs it marks `Created`.
2. Remove the policy assignment, then delete the policy.
3. Check whether any device has already joined the device group. A device provisioned through this policy keeps its configuration until something replaces it.
4. Delete the filter, then the groups, only where they were created by this run and are approved for removal.
5. Leave the Intune Provisioning Client service principal in place. Other device preparation policies depend on it.
6. Run report-only again and record the final state.

## Troubleshooting

### The sign-in window hangs on Windows

`Connect-MgGraph` uses the Web Account Manager broker on Windows, which can hang on a jump box or through a remote session. Turn it off with `Set-MgGraphOption -DisableLoginByWAM $true`, or use `-UseDeviceCodeAuth`.

### The template check stops the run

The package expects the Device Preparation template to define every setting it writes. A stop here means the template changed. Do not edit the configuration to get past it.

### A setting option is not found

Option names are matched exactly against the live template, for example `Standard User`, `Operating system default` or `English (United States)`. The error lists the options available.

### Setup runs plain Entra join with no device preparation page

The user is not in the user group, or is outside MDM user scope.

### Setup runs classic Autopilot instead

The device has a classic Autopilot registration and is not associated. Registration wins over an unassociated device preparation deployment.

### Configuration never reaches the device after setup

The device did not join its device group. Check the enrollment time grouping failures report and the group owner, and confirm the configuration is assigned to the device group or filtered on the policy name.

### Object reports drift

The package will not overwrite it. Compare the CSV notes against `IntuneDevPrepBootstrap.psd1` and `docs/DESIGN-DECISIONS.md`.
