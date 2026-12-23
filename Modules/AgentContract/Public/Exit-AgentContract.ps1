function Exit-AgentContract {
    <#
    .SYNOPSIS
        Stops an agent-callable script with one of the contract's failure kinds.

    .DESCRIPTION
        Call it inside a script block given to Invoke-AgentContract when the script itself finds a
        reason to stop, such as a record that does not exist. It throws an error that
        Invoke-AgentContract turns into the JSON error line and the matching exit code. The message
        and hint are printed as given, so never put a secret in them. Any other error is reported
        as internal, without its text.

    .PARAMETER Kind
        The failure kind from the exit code table: confirmation_required, usage, not_found,
        internal, refused or config.

    .PARAMETER Message
        What went wrong.

    .PARAMETER Hint
        What the caller can do about it.

    .EXAMPLE
        Exit-AgentContract -Kind not_found -Message 'The list file has no entry for this name.' -Hint 'Check -Name.'

        Ends the script with exit code 66.

    .EXAMPLE
        Exit-AgentContract -Kind refused -Message 'The folder is in use.' -Hint 'Try again later.'

        Ends the script with exit code 77.

    .NOTES
        Part of the AgentContract module. PowerShell 7.4 or later. Changes nothing.
    .LINK
        https://jesse-slaton.github.io/powershell-utilities/reference/modules/AgentContract/Exit-AgentContract/
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Kind,

        [Parameter(Mandatory)]
        [string]$Message,

        [Parameter(Mandatory)]
        [string]$Hint
    )

    $entry = @(Get-AgentExitCode | Where-Object { $_.kind -ceq $Kind -and $_.code -ne 0 })
    if ($entry.Count -eq 1) {
        $exception = [System.InvalidOperationException]::new($Message)
        $exception.Data['AgentContractKind'] = $Kind
        $exception.Data['AgentContractHint'] = $Hint
    } else {
        $exception = [System.InvalidOperationException]::new("The script used an unknown failure kind, '$Kind'.")
        $exception.Data['AgentContractKind'] = 'internal'
        $exception.Data['AgentContractHint'] = 'Report this to the script owner.'
    }
    $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            $exception, 'AgentContract', [System.Management.Automation.ErrorCategory]::OperationStopped, $null))
}
