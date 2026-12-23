function Invoke-AgentContract {
    <#
    .SYNOPSIS
        Runs an agent-callable script: checks its input, plans, and applies a plan only with its token.

    .DESCRIPTION
        The one call an agent-callable script makes, as its last statement. It prints the result
        and ends the script with an exit code from the contract's table, so nothing after it runs.

        The script declares -Apply, -PlanToken and -Describe next to its own parameters, and
        SupportsShouldProcess. By default the run is a dry run: it lists the items and returns a
        plan token. With -Apply and that token it changes the items that still need it. -WhatIf
        always means a dry run. -Describe prints the parameters and exit codes.

        Success prints one JSON document on stdout. Failure prints nothing on stdout and one JSON
        line with kind, message and hint on stderr. Warnings from the script blocks go into the
        warnings array of the result. Other text they print is dropped, except what a program
        started with Start-Process -NoNewWindow prints. The module never asks a question.

        Every path must be under the folder in the machine-level AGENT_ALLOWED_ROOT environment
        variable, with no link or junction in it. Without that variable only -Describe works.
        The agent-callable scripts guide describes the contract and its limits.

    .PARAMETER Cmdlet
        The script's own $PSCmdlet.

    .PARAMETER Operation
        A short name of what the script does. It is part of the plan token.

    .PARAMETER Parameter
        One entry for each of the script's own parameters: a hashtable with Type (path, string, int
        or switch) and Description, and optionally Required, Default, Minimum and Maximum (int) and
        MustExist (path). The checks and -Describe both use this table. In the param block, declare
        a switch as [switch] and the rest as [string], without Mandatory, a default or a validation
        attribute, because PowerShell reports those failures itself, outside the contract.

    .PARAMETER MaxItem
        The most items one run may change. A dry run over it is cut short and has no plan token.

    .PARAMETER PathProperty
        The item properties that hold a path. Every item must have each of them, and each is
        checked against the allowed root. The root itself is refused. The default is Path.

    .PARAMETER GetItem
        Lists the items, changing nothing. It receives one object with the checked parameter values
        and returns hashtables or custom objects whose values are strings, whole numbers, booleans
        or null. Put every value that decides what will be written into the item, and leave out
        anything that a finished run changes.

    .PARAMETER TestItem
        Returns $true when the item it receives is already as wanted, and $false when it needs the
        change. It runs again after SetItem, and the run fails unless it then returns $true.

    .PARAMETER SetItem
        Changes the one item it receives. It runs only with -Apply and the plan token of the
        current plan. The token does not show that a person approved the plan.

    .EXAMPLE
        Invoke-AgentContract -Cmdlet $PSCmdlet -Operation 'create folders' -MaxItem 20 -Parameter @{
            Path = @{ Type = 'path'; Required = $true; Description = 'The folder to create.' }
        } -GetItem { param($Value) @{ Path = $Value.Path } } `
            -TestItem { param($Item) Test-Path -LiteralPath $Item.Path -PathType Container } `
            -SetItem { param($Item) New-Item -Path $Item.Path -ItemType Directory }

        The body of a script that creates one folder under the allowed root.

    .EXAMPLE
        Invoke-AgentContract @contract -PathProperty Path, Destination

        Also checks the Destination of every item, for a script that moves files.

    .NOTES
        Part of the AgentContract module. PowerShell 7.4 or later. Windows only in use, because
        the allowed root is a machine-level environment variable. Start agent-callable scripts with
        pwsh -NoProfile -NonInteractive -File. Mark them with the comment line "# agent-callable".
    .LINK
        https://jesse-slaton.github.io/powershell-utilities/reference/modules/AgentContract/Invoke-AgentContract/
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [System.Management.Automation.PSCmdlet]$Cmdlet,

        [Parameter(Mandatory)]
        [string]$Operation,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Parameter,

        [Parameter(Mandatory)]
        [int]$MaxItem,

        [string[]]$PathProperty = @('Path'),

        [Parameter(Mandatory)]
        [scriptblock]$GetItem,

        [Parameter(Mandatory)]
        [scriptblock]$TestItem,

        [Parameter(Mandatory)]
        [scriptblock]$SetItem
    )

    $contract = @{
        Cmdlet       = $Cmdlet
        Operation    = $Operation
        Parameter    = $Parameter
        MaxItem      = $MaxItem
        PathProperty = $PathProperty
        GetItem      = $GetItem
        TestItem     = $TestItem
        SetItem      = $SetItem
    }
    $outcome = Invoke-AgentRun -Contract $contract
    if ($outcome.ExitCode -eq 0) {
        [System.Console]::Out.WriteLine($outcome.Json)
    } else {
        [System.Console]::Error.WriteLine($outcome.Json)
    }
    exit $outcome.ExitCode
}
