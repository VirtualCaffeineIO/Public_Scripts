@{
    SchemaVersion = '1.0'

    # One device class per run. The class name is the suffix on every object
    # below, so a second class is a second copy of this file with a different
    # Class and names, run separately.
    Class = 'Standard'

    # Canonical names. The policy name is written into every device's
    # enrollmentProfileName at enrollment, so the assignment filter rule is
    # generated from it and the two cannot drift. Choose the policy name once
    # and do not rename it: a renamed object is a different object to this
    # package.
    Naming = @{
        Policy      = 'DP-W11-UD-Standard'
        DeviceGroup = 'GRP-DEV-DP-W11-UD-Standard'
        UserGroup   = 'GRP-USR-DP-W11-UD-Standard'
        Filter      = 'FLT-W11-DP-UD-Standard'
    }

    # Settings that apply to every device preparation deployment.
    Policy = @{
        Description              = 'User-driven Microsoft Entra join device preparation policy. Created by intune-devprep-bootstrap.'
        UserAccountType          = 'Standard User'
        TimeoutMinutes           = 60
        CustomErrorMessage       = 'Setup could not be completed. Please try again or contact your support person for help.'
        # No by design. Yes adds a Continue anyway button that puts a device on
        # the desktop without its essential apps. Turn it on only where
        # Conditional Access already requires a compliant device for data.
        AllowSkipAfterFailure    = $false
        ShowDiagnosticsLink      = $true
        RoleScopeTagIds          = @('0')

        # Essential apps installed during setup, by exact Intune display name.
        # Each must resolve to exactly one app, be assigned Required to the
        # device group, and install in System context. Up to 25. Empty means
        # the deployment installs nothing before the desktop.
        AllowedAppDisplayNames   = @()

        # Company Portal desktop onboarding. Requires Company Portal 11.2.2099.0
        # or later, System context, Required on the device group, and listed in
        # AllowedAppDisplayNames above. Off until those conditions are met.
        EnableDesktopOnboarding  = $false
    }

    # These settings are written to the policy but take effect only on devices
    # associated with the tenant through device association. An unassociated
    # device ignores them and shows the normal Windows setup pages.
    AssociatedDevicesOnly = @{
        # The display name of a Language (Region) option on the policy template,
        # for example 'Operating system default', 'User select' or
        # 'English (United States)'. Resolved against the live template.
        Language                  = 'Operating system default'
        AutomaticallyConfigureKeyboard = $true
        HideLicenseTerms          = $true
        HidePrivacySettings       = $true
        # Requires company branding in Microsoft Entra ID.
        HideChangeAccountOptions  = $true
        # Empty means no template is applied. Validated against the template's
        # own rule before anything is written.
        DeviceNameTemplate        = '%SERIAL%'
    }

    IntuneProvisioningClient = @{
        AppId       = 'f1346770-5b25-470b-88bd-d5744ab7952c'
        # In some tenants the same service principal is named
        # Intune Autopilot ConfidentialClient. The package matches on AppId only.
        DisplayName = 'Intune Provisioning Client'
    }

    Graph = @{
        # The current Device Preparation settings template, confirmed against a
        # live tenant 2026-12-09. The older 80d33118-b7b4-40d8-b15f-81be745e053f_1
        # template lacks every association-only setting.
        DevicePreparationTemplateId = '70d256b3-6120-4f88-9e00-0972ec64fc83_1'
        MinimumModuleVersion        = '2.36.1'
        MaximumRetryCount           = 6
        InitialRetrySeconds         = 2
        ConsistencyTimeoutSeconds   = 90
    }
}
