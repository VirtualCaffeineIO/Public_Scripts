@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # Operator-facing console tool. Status lines are the product, and the run is captured
        # by transcript.
        'PSAvoidUsingWriteHost'

        # Script parameters are consumed inside functions declared in the same script scope.
        # The rule does not follow that and reports every one.
        'PSReviewUnusedParameter'

        # Every change goes through Invoke-PkiStep, which calls ShouldProcess once for a whole
        # step of the build sheet. The functions around it do not each need their own.
        'PSUseShouldProcessForStateChangingFunctions'
    )

    Rules        = @{
        # Windows PowerShell 5.1 is what these run on. This rejects newer syntax even when the
        # linter itself is running on PowerShell 7.
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1')
        }
    }
}
