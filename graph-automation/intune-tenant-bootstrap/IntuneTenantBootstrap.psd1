@{
    SchemaVersion = '1.2'

    # Canonical names. Profile names are used to generate the assignment-filter
    # rules, so the filter rules cannot drift from the profile names.
    Naming = @{
        PilotTag                  = 'EntraID-PilotDevice'
        ProductionTag             = 'EntraID-ProdDevice'

        PilotTagGroup             = 'Autopilot Tag - EntraID-PilotDevice'
        ProductionTagGroup        = 'Autopilot Tag - EntraID-ProdDevice'
        AllAutopilotGroup         = 'Autopilot Devices - All Corporate Autopilot Devices'
        ExistingDeviceIntakeGroup = 'All Corporate Windows Devices Not in Autopilot'

        PilotProfile               = 'Deployment EntraID Pilot Devices'
        ProductionProfile          = 'Deployment EntraID Prod Devices'
        ExistingDeviceProfile      = 'Onboard Existing Devices to Autopilot'

        PilotFilter                = 'Autopilot Filter - EntraID-PilotDevice'
        ProductionFilter           = 'Autopilot Filter - EntraID-ProdDevice'
        CombinedFilter             = 'Autopilot Filter - EntraID-PilotAndProdDevices'

        PilotEsp                   = 'Windows 11 EntraID Pilot Devices'
        ProductionEsp              = 'Windows 11 EntraID Prod Devices'
    }

    ExistingDeviceIntake = @{
        Enabled                  = $true
        CompanyOwnedDevicesOnly = $true
    }

    Autopilot = @{
        Locale                    = 'os-default'
        DeviceNameTemplate        = '%SERIAL%'
        UserType                  = 'standard'
        DeviceUsageType           = 'singleUser'
        HidePrivacySettings       = $true
        HideEula                  = $true
        SkipKeyboardSelectionPage = $true
        HideEscapeLink            = $true
        EnablePreprovisioning      = $true
        ConvertTargetedDevices     = $true
        RoleScopeTagIds            = @('0')
    }

    Esp = @{
        ShowInstallationProgress                 = $true
        BlockDeviceSetupRetryByUser              = $false
        AllowDeviceResetOnInstallFailure         = $true
        AllowLogCollectionOnInstallFailure       = $true
        AllowDeviceUseOnInstallFailure           = $true
        CustomErrorMessage                       = 'Setup could not be completed. Please try again or contact your support person for help.'
        InstallProgressTimeoutInMinutes          = 60
        # Off by design, not by omission. This package enables Autopilot
        # pre-provisioning, whose technician flow is an autologon scenario, and
        # Microsoft documents that quality updates during OOBE add 20 to 40
        # minutes and can restart the device, and that a restart breaks some
        # autologon provisioning. Microsoft recommends No in those scenarios.
        # Turning it on also pulls in a dependency this package does not meet:
        # monthly security updates are only reliably installed when "Block
        # device use until all apps and profiles are installed" is Yes, which
        # contradicts the fail-open posture below. Patch through Update rings
        # instead, which the ESP honours and which applies to the whole estate
        # rather than only to devices passing through OOBE.
        InstallQualityUpdates                    = $false
        TrackInstallProgressForAutopilotOnly     = $true
        DisableUserStatusTrackingAfterFirstUser  = $true
        RoleScopeTagIds                          = @('0')

        # Enrollment Status Page priority orders every ESP in the tenant, not
        # just the two this package owns. A tenant that already runs custom ESPs
        # needs free values here; the package refuses to create over a
        # priority another profile already holds.
        PilotPriority                            = 1
        ProductionPriority                       = 2

        # Empty means the package has no tenant-specific selected blocking-app
        # list. Required applications are assigned separately in Intune.
        BlockingAppDisplayNames                  = @()
    }

    IntuneEnrollmentServicePrincipal = @{
        Enabled     = $true
        AppId       = 'd4ebce55-015a-49b5-a083-c84d1797ae8c'
        DisplayName = 'Microsoft Intune Enrollment'
    }

    Graph = @{
        MinimumModuleVersion = '2.36.1'
        MaximumRetryCount    = 6
        InitialRetrySeconds  = 2
        ConsistencyTimeoutSeconds = 90
    }
}
