function Get-AgentExitCode {
    <#
    .SYNOPSIS
        Returns the exit code table of the agent contract.

    .DESCRIPTION
        The only copy of the table. The exit codes, the failure kinds and -Describe all come from
        it. Exit code 1 is not in it: PowerShell uses 1 for failures outside the script body.

    .EXAMPLE
        Get-AgentExitCode

        Returns every code with its kind and description.

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    [pscustomobject]@{ code = 0; kind = 'ok'; description = 'The run finished. The result is on stdout.' }
    [pscustomobject]@{ code = 10; kind = 'confirmation_required'; description = 'Apply needs the plan token of a current dry run, or a confirmation was not given.' }
    [pscustomobject]@{ code = 64; kind = 'usage'; description = 'A parameter value is missing, malformed or out of range.' }
    [pscustomobject]@{ code = 66; kind = 'not_found'; description = 'Something the script needs does not exist.' }
    [pscustomobject]@{ code = 70; kind = 'internal'; description = 'The script failed in an unexpected way.' }
    [pscustomobject]@{ code = 77; kind = 'refused'; description = 'The request breaks a safety rule, such as the allowed root or the item cap.' }
    [pscustomobject]@{ code = 78; kind = 'config'; description = 'The allowed root is not set up correctly on this computer.' }
}

function ConvertTo-AgentJson {
    <#
    .SYNOPSIS
        Converts a value to one line of ASCII JSON.

    .DESCRIPTION
        Escapes every non-ASCII character, so the console code page cannot damage the text.

    .PARAMETER InputObject
        The value to convert.

    .EXAMPLE
        ConvertTo-AgentJson -InputObject @{ changed = $false }

    .EXAMPLE
        ConvertTo-AgentJson -InputObject $result

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)]
        [object]$InputObject
    )

    ConvertTo-Json -InputObject $InputObject -Depth 6 -Compress -EscapeHandling EscapeNonAscii
}

function ConvertTo-AgentFailure {
    <#
    .SYNOPSIS
        Turns a caught error into the exit code and JSON error line of the contract.

    .DESCRIPTION
        An error from Exit-AgentContract keeps its kind, message and hint. For any other error
        only the exception type and the script line are reported, because the text of an unknown
        error can hold a secret.

    .PARAMETER ErrorRecord
        The caught error.

    .PARAMETER ChangedCount
        How many items this run had finished changing.

    .PARAMETER HasStarted
        The run had started to make changes, so the hint says how far it got.

    .EXAMPLE
        ConvertTo-AgentFailure -ErrorRecord $_

    .EXAMPLE
        ConvertTo-AgentFailure -ErrorRecord $_ -ChangedCount 2 -HasStarted

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,

        [int]$ChangedCount = 0,

        [switch]$HasStarted
    )

    $known = $ErrorRecord.Exception
    while ($known -and -not $known.Data.Contains('AgentContractKind')) {
        $known = $known.InnerException
    }
    if ($known) {
        $kind = $known.Data['AgentContractKind']
        $message = $known.Message
        $hint = $known.Data['AgentContractHint']
    } else {
        $kind = 'internal'
        $place = 'an unknown place'
        if ($ErrorRecord.InvocationInfo -and $ErrorRecord.InvocationInfo.ScriptName) {
            $place = 'line {0} of {1}' -f $ErrorRecord.InvocationInfo.ScriptLineNumber, (Split-Path -Path $ErrorRecord.InvocationInfo.ScriptName -Leaf)
        }
        $message = "Unexpected $($ErrorRecord.Exception.GetType().FullName) at $place."
        $hint = 'Report this to the script owner. The error text is left out because it can hold a secret.'
    }
    if ($HasStarted) {
        $hint += " This run had finished changing $ChangedCount item(s), and the next one may be partly changed. Nothing is rolled back."
    }
    $entry = Get-AgentExitCode | Where-Object { $_.kind -ceq $kind }
    [pscustomobject]@{
        ExitCode = $entry.code
        Json     = ConvertTo-AgentJson -InputObject ([ordered]@{ kind = $kind; message = $message; hint = $hint })
    }
}

function Invoke-AgentQuietly {
    <#
    .SYNOPSIS
        Runs a script block while nothing can reach the real stdout or stderr.

    .DESCRIPTION
        PowerShell writes "What if:" text and some host text straight to the console, past every
        stream redirection. This points the console writers at nothing while the block runs, and
        puts them back even when it throws.

    .PARAMETER QuietBlock
        The block to run. Its pipeline output is returned. The name differs from the callers' own
        variables on purpose: the block looks its variables up through this function.

    .EXAMPLE
        Invoke-AgentQuietly -QuietBlock { & $Callback $item *>&1 }

    .EXAMPLE
        Invoke-AgentQuietly -QuietBlock { $Cmdlet.ShouldProcess($target, $action) }

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [scriptblock]$QuietBlock
    )

    $standardOutput = [System.Console]::Out
    $standardError = [System.Console]::Error
    try {
        [System.Console]::SetOut([System.IO.TextWriter]::Null)
        [System.Console]::SetError([System.IO.TextWriter]::Null)
        & $QuietBlock # relative-import-ok: a script block from this module, not a path
    } finally {
        [System.Console]::SetOut($standardOutput)
        [System.Console]::SetError($standardError)
    }
}

function Invoke-AgentCallback {
    <#
    .SYNOPSIS
        Runs one of the script's own script blocks on a copy of its argument and returns only its
        output.

    .DESCRIPTION
        Adds warnings, and the stderr lines of native commands, to the warning list. Verbose, debug
        and information text is dropped. An error that did not stop the block, such as Write-Error
        -ErrorAction Continue, stops the run, so it cannot pass as success. So does a break,
        continue or exit that leaves the block. The preferences are set again before each block,
        because an earlier block may have changed them.

    .PARAMETER ScriptBlock
        The script's block.

    .PARAMETER ArgumentObject
        The one argument the block receives, as a copy, so the block cannot change the original.

    .PARAMETER Warning
        The list that collects warnings.

    .PARAMETER Scope
        The variables of the script's scope, where its blocks run.

    .EXAMPLE
        Invoke-AgentCallback -ScriptBlock $GetItem -ArgumentObject $values -Warning $warnings -Scope $scope

    .EXAMPLE
        $null = Invoke-AgentCallback -ScriptBlock $SetItem -ArgumentObject $item -Warning $warnings -Scope $scope

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [scriptblock]$ScriptBlock,

        [Parameter(Mandatory)]
        [object]$ArgumentObject,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$Warning,

        [Parameter(Mandatory)]
        [System.Management.Automation.PSVariableIntrinsics]$Scope
    )

    # Errors and failing native commands stop the run, warnings are always collected, and nothing
    # asks a question.
    $Scope.Set('ErrorActionPreference', 'Stop')
    $Scope.Set('PSNativeCommandUseErrorActionPreference', $true)
    $Scope.Set('WarningPreference', 'Continue')
    $Scope.Set('ConfirmPreference', 'None')
    $Scope.Set('ProgressPreference', 'SilentlyContinue')  # with -OutputFormat XML, progress goes to stderr
    # This text is dropped anyway, and the value Inquire would ask a question.
    foreach ($name in 'InformationPreference', 'VerbosePreference', 'DebugPreference') { $Scope.Set($name, 'SilentlyContinue') }

    # A stray break, continue or exit skips the catch, and would end the run as a success.
    $hasEnded = $false
    try {
        # relative-import-ok: the calling script's own script block, not a path
        $records = @(Invoke-AgentQuietly -QuietBlock { & $ScriptBlock $ArgumentObject.PSObject.Copy() *>&1 })
        $hasEnded = $true
    } catch {
        $hasEnded = $true
        throw
    } finally {
        if (-not $hasEnded) {
            Exit-AgentContract -Kind internal -Message 'A script block was left with break, continue or exit.' -Hint 'Report this to the script owner.'
        }
    }
    foreach ($record in $records) {
        if ($record -is [System.Management.Automation.WarningRecord]) {
            $Warning.Add($record.Message)
        } elseif ($record -is [System.Management.Automation.ErrorRecord]) {
            if ($record.FullyQualifiedErrorId -notlike 'NativeCommandError*') {
                Exit-AgentContract -Kind internal -Message "The script reported a $($record.Exception.GetType().FullName) and went on." -Hint 'Report this to the script owner. The error text is left out because it can hold a secret.'
            }
            $Warning.Add($record.Exception.Message)
        } elseif ($record -isnot [System.Management.Automation.InformationalRecord] -and
            $record -isnot [System.Management.Automation.InformationRecord]) {
            $record
        }
    }
}
