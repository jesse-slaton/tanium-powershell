#Requires -Version 5.1
<#
.SYNOPSIS
    Rejects known-bad PowerShell code patterns from the syntax tree (issue #176).

.DESCRIPTION
    Parses every tracked .ps1 and .psm1 with the PowerShell parser (nothing is run or
    dot-sourced) and reports the patterns that keep reaching review:

    Error-level rules:
      move-force-replace       Move-Item -Force in endpoint code (not a transactional replacement
                               on Windows PowerShell; use [IO.File]::Replace or [IO.File]::Move)
      literal-path             a path cmdlet given a variable through -Path (or positionally)
                               where -LiteralPath exists
      web-timeout              Invoke-WebRequest / Invoke-RestMethod without -TimeoutSec
      shouldprocess-try        $PSCmdlet.ShouldProcess outside a try block
      silentlycontinue-comment -ErrorAction SilentlyContinue or Ignore, or a preference set to
                               them, with no comment on the line or the line above
      ps51-syntax              syntax Windows PowerShell 5.1 cannot parse: ternary, ?? and ??=,
                               && and || pipeline chains, ?. and ?[]
      parse-error              the script does not parse at all (reported whatever the syntax rules)
      agent-marker             a call of Invoke-AgentContract in a script without the marker comment
                               "# agent-callable". The next rules apply only to scripts that have it
      agent-requires           no #Requires -Version 7.4 line
      agent-contract           no import of AgentContract.psd1 through $PSScriptRoot, a last statement
                               that is not a call of Invoke-AgentContract, an exit, or a return
                               that ends the script
      agent-parameter          no SupportsShouldProcess, -Describe, -Apply or -PlanToken
      agent-output             a print to the console, or output or a warning at script level
      agent-json-depth         ConvertTo-Json without -Depth

    Warning-level rules:
      fixed-temp-name          a string constant ending in .tmp
      nested-confirm           a file-writing cmdlet inside a SupportsShouldProcess function
                               outside the ShouldProcess gate, without -WhatIf:$false -Confirm:$false
      test-child-stderr        in test code, a command captured with 2>&1 in a block that does not
                               set $ErrorActionPreference = 'Continue'

    Output is one line per finding, `path:line rule message`. Exits 1 when any error-level finding
    remains, 0 when clean, and 2 when the check itself cannot run.

    Suppression. A comment `# pattern-ok: <rule-id> <reason>` on the finding line or the line above
    suppresses that finding. A suppression naming an unknown rule, or carrying no reason, is itself
    a finding. This file is repo-agnostic: the rules live here, and per-repo settings live in
    .pattern-gate.toml at the repository root:

        endpoint = ["Packages/", "Sensors/"]   # move-force-replace scope; absent means every file
        test     = ["Tests/"]                  # test-child-stderr scope; absent means no file
        skip     = ["Tests/Fixtures/"]         # paths no rule scans
        [severity]                             # per-rule override: error, warning or off
        fixed-temp-name = "warning"

    With no settings file every rule runs at its default severity over every tracked .ps1/.psm1.
    The file is deliberately a tiny TOML subset; anything it does not understand is an error, so a
    typo cannot silently weaken the gate.

    Baseline. A file next to the settings file, .pattern-baseline.psd1, records the findings that
    predate the gate, one count per file and rule. An error-level finding beyond that count is new
    and fails (a new warning is reported but does not fail by itself); an entry that records more
    than the tree has is stale and also fails, so the baseline only shrinks.
    Without the file every finding is new. It is the same shrinking-baseline mechanism the sibling
    repository uses for its standards gate.

.PARAMETER Root
    Repository root. Defaults to the parent of this script's folder.

.PARAMETER ConfigFile
    Settings file. Defaults to .pattern-gate.toml in the repository root; a missing file means
    the defaults.

.PARAMETER BaselineFile
    Baseline data file. Defaults to .pattern-baseline.psd1 next to the settings file; a missing
    file means no known findings.

.PARAMETER BaselineBase
    Git ref whose baseline is the floor for this one: a PR may lower a count or remove an entry,
    never add or raise one. Defaults to origin/<base branch> (GITHUB_BASE_REF) or origin/main.
    When no ref resolves, the base comparison is skipped and a same-count replacement is not
    reported; pass this parameter when a shallow checkout lacks the base branch. A ref that does
    not yet contain the gate itself, such as the commit that first adds it, also skips it.

.PARAMETER PassThru
    Emit the finding objects instead of printing lines, and never exit. For tests.

.EXAMPLE
    ./Tools/Test-ScriptPatterns.ps1

    Checks the tree and exits 1 when an error-level finding remains.

.EXAMPLE
    ./Tools/Test-ScriptPatterns.ps1 -Root ../other-repo

    Runs the same rules against another repository, using its own .pattern-gate.toml.

.NOTES
    Version: 1.1.0
    Provenance: the rules were first written here for #176. This revision syncs the parse-error
    split from jesse-slaton/powershell-utilities#233 (commit 22f01e9, 2026-12-11). This copy
    deliberately keeps #Requires -Version 5.1 where that one declares 7.0 (see STANDARDS.md,
    Pattern gate); the two otherwise differ only in this note and cosmetic edits (parameter
    names, comment wording, formatting), with the per-repo settings in .pattern-gate.toml.
    Version 1.1.0 adds the agent-* rules, copied from commit 8232c12 there (#228). The rule
    shouldprocess-rethrow of that version is not here.
#>
[CmdletBinding()]
param(
    [string]$Root,
    [string]$ConfigFile,
    [string]$BaselineFile,
    [string]$BaselineBase,
    [switch]$PassThru
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:Version = '1.1.0'

$script:DefaultSeverity = @{
    'move-force-replace'       = 'error'
    'literal-path'             = 'error'
    'web-timeout'              = 'error'
    'shouldprocess-try'        = 'error'
    'silentlycontinue-comment' = 'error'
    'ps51-syntax'              = 'error'
    'parse-error'              = 'error'
    'fixed-temp-name'          = 'warning'
    'nested-confirm'           = 'warning'
    'test-child-stderr'        = 'warning'
    'agent-marker'             = 'error'
    'agent-requires'           = 'error'
    'agent-contract'           = 'error'
    'agent-parameter'          = 'error'
    'agent-output'             = 'error'
    'agent-json-depth'         = 'error'
    'suppression'              = 'error'
}

$script:Hint = @{
    'move-force-replace'       = 'replace the file with [IO.File]::Replace or [IO.File]::Move, as Move-DriveHealthArtifact does'
    'literal-path'             = 'use -LiteralPath, or pass a literal string, so a wildcard character in the value cannot match another file'
    'web-timeout'              = 'add -TimeoutSec so a hung endpoint cannot stall the run'
    'shouldprocess-try'        = 'wrap the ShouldProcess call in try/catch: a non-interactive -Confirm throws and the run would carry on'
    'silentlycontinue-comment' = 'add a comment saying why the error is ignored, or let the error surface'
    'ps51-syntax'              = 'rewrite with Windows PowerShell 5.1 syntax (if/else, -or/-and, no ?., ?? or pipeline chains)'
    'parse-error'              = 'fix the syntax error: the file cannot be parsed'
    'fixed-temp-name'          = 'use a unique temporary path, for example [IO.Path]::GetTempFileName()'
    'nested-confirm'           = 'gate the write with if ($PSCmdlet.ShouldProcess(...)) or pass -WhatIf:$false -Confirm:$false'
    'test-child-stderr'        = 'set $ErrorActionPreference = ''Continue'' before capturing a native command with 2>&1'
    'agent-marker'             = 'add the line "# agent-callable" below the #Requires line'
    'agent-requires'           = 'start the script with #Requires -Version 7.4, which the AgentContract module needs'
    'agent-contract'           = 'import the module as the agent-callable scripts guide shows, let Invoke-AgentContract end the script, and stop early with Exit-AgentContract inside a script block'
    'agent-parameter'          = 'declare [CmdletBinding(SupportsShouldProcess)], [switch]$Apply, [string]$PlanToken and [switch]$Describe'
    'agent-output'             = 'return data from the script blocks of Invoke-AgentContract, and write warnings only inside them'
    'agent-json-depth'         = 'add -Depth, because the default of 2 cuts deeper data off'
    'suppression'              = 'write "# pattern-ok: <rule-id> <reason>" on the line or the line above'
}

$script:PathCommand = @('Export-Clixml', 'Get-Content', 'Set-Content', 'Out-File', 'Remove-Item',
    'Copy-Item', 'Move-Item', 'Test-Path')
$script:WriteCommand = @('Set-Content', 'Add-Content', 'Out-File', 'Remove-Item', 'Copy-Item',
    'Move-Item', 'New-Item', 'Export-Clixml', 'Export-Csv', 'Rename-Item', 'Set-Item', 'Set-ItemProperty')
$script:WebCommand = @('Invoke-WebRequest', 'Invoke-RestMethod')
$script:AgentMarker = '^#\s*agent-callable\s*$'
# Short names, so that an alias does not hide a command from the agent-* rules.
$script:AgentAlias = @{ '%' = 'ForEach-Object'; 'foreach' = 'ForEach-Object'; 'echo' = 'Write-Output'; 'write' = 'Write-Output'; 'oh' = 'Out-Host'; 'ipmo' = 'Import-Module' }
$script:HostOutputCommand = @('Write-Host', 'Out-Host', 'Out-Default')
$script:SilentValue = @('SilentlyContinue', 'Ignore')
$script:PreferenceName = @('ErrorActionPreference', 'WarningActionPreference',
    'InformationActionPreference', 'ProgressActionPreference')
$script:CommandMetadata = @{}

function Get-CommandMetadata {
    <#
    .SYNOPSIS
        Returns the metadata for a command name, or nothing when the command is unknown.
    #>
    param([string]$Name)

    if (-not $script:CommandMetadata.ContainsKey($Name)) {
        $metadata = $null
        # Get-Command imports an unimported module to answer, which runs its initializer. The gate
        # reads code, it must not execute anything, so auto-loading is off for the lookup.
        $previous = 'All'
        if (Test-Path -LiteralPath 'variable:PSModuleAutoLoadingPreference') { $previous = $PSModuleAutoLoadingPreference }
        $PSModuleAutoLoadingPreference = 'None'
        try {
            $metadata = @(Get-Command -Name $Name -ErrorAction Stop)[0]
        } catch {
            # An unknown command has no metadata; callers fall back to the syntax tree.
            $metadata = $null
        } finally {
            $PSModuleAutoLoadingPreference = $previous
        }
        $script:CommandMetadata[$Name] = $metadata
    }
    return $script:CommandMetadata[$Name]
}

function Test-NullConditional {
    <#
    .SYNOPSIS
        True when an AST node carries a null-conditional flag (PowerShell 7 only).
    #>
    param($Node)

    $property = $Node.PSObject.Properties['NullConditional']
    return ($null -ne $property -and $property.Value)
}

function Test-SameExecutionPath {
    <#
    .SYNOPSIS
        True when an assignment sits in a statement block that also encloses the command.
    .DESCRIPTION
        A nested function or script block has its own scope, and a sibling branch of an if or
        switch may never run, so neither can set the preference for the command.
    #>
    param($Assignment, $Command)

    # A script's top-level statements live in a NamedBlockAst, which is not a StatementBlockAst.
    $block = $Assignment.Parent
    while ($block -and
        $block -isnot [System.Management.Automation.Language.StatementBlockAst] -and
        $block -isnot [System.Management.Automation.Language.NamedBlockAst]) {
        $block = $block.Parent
    }
    if (-not $block) { return $false }

    $parent = $Command.Parent
    while ($parent) {
        if ($parent -eq $block) { return $true }
        $parent = $parent.Parent
    }
    return $false
}

function Get-IfCondition {
    <#
    .SYNOPSIS
        Returns the condition of an if clause on either host.
    #>
    param($Clause)

    if ($Clause.PSObject.Properties['Condition']) { return $Clause.Condition }
    if ($Clause.PSObject.Properties['Item1']) { return $Clause.Item1 }
    return $null
}

function Get-IfBlock {
    <#
    .SYNOPSIS
        Returns the statement block of an if clause on either host.
    #>
    param($Clause)

    if ($Clause.PSObject.Properties['StatementBlock']) { return $Clause.StatementBlock }
    if ($Clause.PSObject.Properties['Item2']) { return $Clause.Item2 }
    return $null
}

function Resolve-GateNode {
    <#
    .SYNOPSIS
        Unwraps parentheses, a one-element pipeline and a command expression.
    #>
    param($Node)

    while ($null -ne $Node) {
        if ($Node -is [System.Management.Automation.Language.ParenExpressionAst]) { $Node = $Node.Pipeline; continue }
        if ($Node -is [System.Management.Automation.Language.PipelineAst]) {
            $elements = @($Node.PipelineElements)
            if ($elements.Count -eq 1 -and $elements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                $Node = $elements[0].Expression
                continue
            }
            return $Node
        }
        if ($Node -is [System.Management.Automation.Language.CommandExpressionAst]) { $Node = $Node.Expression; continue }
        return $Node
    }
    return $null
}

function Get-BooleanLiteral {
    <#
    .SYNOPSIS
        Returns $true or $false for a $true/$false literal, or $null for anything else.
    #>
    param($Node)

    $Node = Resolve-GateNode $Node
    if ($Node -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $Node.VariablePath.IsVariable -and $Node.VariablePath.UserPath -in 'true', 'false') {
        return ($Node.VariablePath.UserPath -eq 'true')
    }
    return $null
}

function Test-GatePolarity {
    <#
    .SYNOPSIS
        Whether a condition can be true only after a positive ShouldProcess call.
    .DESCRIPTION
        Returns P, meaning "true implies a positive ShouldProcess call returned true", and N, the
        same for false. A comparison to a literal, a negation and a conjunction or disjunction are
        folded with two-valued logic; anything the analysis does not model is neutral, so a
        condition that can be true without the call is reported as ungated.
    #>
    param($Node)

    $neutral = [pscustomobject]@{ P = $false; N = $false }
    $Node = Resolve-GateNode $Node
    if ($null -eq $Node) { return $neutral }

    if ($Node -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) {
        if ($Node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $Node.Member.Value -eq 'ShouldProcess' -and
            $Node.Expression -is [System.Management.Automation.Language.VariableExpressionAst] -and
            $Node.Expression.VariablePath.UserPath -eq 'PSCmdlet') {
            return [pscustomobject]@{ P = $true; N = $false }
        }
        return $neutral
    }

    if ($Node -is [System.Management.Automation.Language.UnaryExpressionAst]) {
        $kind = $Node.TokenKind.ToString()
        if ($kind -eq 'Not' -or $kind -eq 'Exclaim') {
            $inner = Test-GatePolarity $Node.Child
            return [pscustomobject]@{ P = $inner.N; N = $inner.P }
        }
        return $neutral
    }

    if ($Node -is [System.Management.Automation.Language.BinaryExpressionAst]) {
        $operator = $Node.Operator.ToString()
        if ($operator -in 'And', 'Iand', 'Cand') {
            # 'A -and B' is true only if both are: either side being gated is enough.
            $left = Test-GatePolarity $Node.Left
            $right = Test-GatePolarity $Node.Right
            return [pscustomobject]@{ P = ($left.P -or $right.P); N = ($left.N -and $right.N) }
        }
        if ($operator -in 'Or', 'Ior', 'Cor') {
            # 'A -or B' is true if either is, so both sides must be gated.
            $left = Test-GatePolarity $Node.Left
            $right = Test-GatePolarity $Node.Right
            return [pscustomobject]@{ P = ($left.P -and $right.P); N = ($left.N -or $right.N) }
        }
        if ($operator -in 'Ieq', 'Ceq', 'Ine', 'Cne') {
            # 'X -eq $false' and 'X -ne $true' invert X; the literal may be parenthesized.
            $leftNode = Resolve-GateNode $Node.Left
            $rightNode = Resolve-GateNode $Node.Right
            $rightLiteral = Get-BooleanLiteral $rightNode
            if ($null -ne $rightLiteral) {
                $subject = $leftNode
                $literal = $rightLiteral
            } else {
                $leftLiteral = Get-BooleanLiteral $leftNode
                if ($null -eq $leftLiteral) { return $neutral }
                $subject = $rightNode
                $literal = $leftLiteral
            }
            $invert = ($operator -in 'Ieq', 'Ceq' -and -not $literal) -or ($operator -in 'Ine', 'Cne' -and $literal)
            $polarity = Test-GatePolarity $subject
            if ($invert) { return [pscustomobject]@{ P = $polarity.N; N = $polarity.P } }
            return $polarity
        }
    }

    return $neutral
}

function Test-PositiveShouldProcess {
    <#
    .SYNOPSIS
        True when a condition can be true only after a positive ShouldProcess call.
    #>
    param($Condition)

    $calls = $Condition.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
            $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $node.Member.Value -eq 'ShouldProcess'
        }, $true)
    if (@($calls).Count -eq 0) { return $false }
    return (Test-GatePolarity $Condition).P
}

function Resolve-ParameterName {
    <#
    .SYNOPSIS
        Resolves an unambiguous parameter abbreviation to the full name, or returns it unchanged.
    #>
    param($Metadata, [string]$Name)

    if (-not $Metadata -or -not $Metadata.Parameters) { return $Name }
    if ($Metadata.Parameters.ContainsKey($Name)) { return $Name }
    foreach ($parameter in $Metadata.Parameters.Values) {
        if ($parameter.Aliases -contains $Name) { return $parameter.Name }
    }

    $full = $null
    $ambiguous = $false
    foreach ($candidate in $Metadata.Parameters.Keys) {
        if ($candidate -like "$Name*") {
            if ($full) { $ambiguous = $true; break }
            $full = $candidate
        }
    }
    if ($full -and -not $ambiguous) { return $full }
    return $Name
}

function Get-CommandDetail {
    <#
    .SYNOPSIS
        Splits a command AST into its name, parameters, positional arguments and splat flag.
    #>
    param([System.Management.Automation.Language.CommandAst]$Command)

    $name = $Command.GetCommandName()
    if ($name) { $name = ($name -split '\\')[-1] }

    $detail = [pscustomobject]@{
        Name       = $name
        Parameters = @{}
        Positional = New-Object 'System.Collections.Generic.List[object]'
        Splatted   = $false
    }

    $metadata = if ($name) { Get-CommandMetadata -Name $name } else { $null }
    $elements = @($Command.CommandElements)
    for ($index = 1; $index -lt $elements.Count; $index++) {
        $element = $elements[$index]
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            $parameterName = Resolve-ParameterName -Metadata $metadata -Name $element.ParameterName
            $argument = $element.Argument
            $takesValue = $true
            if ($metadata -and $metadata.Parameters -and $metadata.Parameters.ContainsKey($parameterName)) {
                $takesValue = -not $metadata.Parameters[$parameterName].SwitchParameter
            }
            if ($null -eq $argument -and $takesValue -and $index + 1 -lt $elements.Count -and
                $elements[$index + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                $index++
                $argument = $elements[$index]
            }
            $detail.Parameters[$parameterName] = $argument
        } elseif ($element -is [System.Management.Automation.Language.VariableExpressionAst] -and $element.Splatted) {
            $detail.Splatted = $true
        } else {
            $detail.Positional.Add($element)
        }
    }

    return $detail
}

function Test-VariablePath {
    <#
    .SYNOPSIS
        True when a command argument is a variable or a string that interpolates one.
    #>
    param($Argument)

    if ($null -eq $Argument) { return $false }
    if ($Argument -is [System.Management.Automation.Language.VariableExpressionAst]) { return $true }
    if ($Argument -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
        return $Argument.NestedExpressions.Count -gt 0
    }
    if ($Argument -is [System.Management.Automation.Language.ParenExpressionAst]) {
        return (Test-VariablePath -Argument $Argument.Pipeline)
    }
    if ($Argument -is [System.Management.Automation.Language.PipelineAst] -and $Argument.PipelineElements.Count -eq 1) {
        return (Test-VariablePath -Argument $Argument.PipelineElements[0])
    }
    if ($Argument -is [System.Management.Automation.Language.CommandExpressionAst]) {
        return (Test-VariablePath -Argument $Argument.Expression)
    }
    return $false
}

function Invoke-GitText {
    <#
    .SYNOPSIS
        Runs git and returns its exit code and stdout, without 5.1 treating stderr as an error.
    #>
    param([string]$RepoRoot, [string[]]$Argument)

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & git -C $RepoRoot @Argument 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    $text = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Text = $text }
}

function Get-CodeHash {
    <#
    .SYNOPSIS
        Returns a short, stable hash of a source line, used to tell a finding from its replacement.
    #>
    param([string]$Text)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    } finally {
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').Substring(0, 16)
}

function Get-CommentLine {
    <#
    .SYNOPSIS
        Returns the line numbers of the comment tokens.
    #>
    param([System.Management.Automation.Language.Token[]]$Token)

    foreach ($item in $Token) {
        if ($item.Kind.ToString() -eq 'Comment') { $item.Extent.StartLineNumber }
    }
}

function Get-SuppressionMarker {
    <#
    .SYNOPSIS
        Parses every pattern-ok comment once, for both validation and application.
    #>
    param([System.Management.Automation.Language.Token[]]$Token, [string]$Path)

    foreach ($item in $Token) {
        if ($item.Kind.ToString() -ne 'Comment') { continue }
        if ($item.Text -notmatch '^#\s*pattern-ok:') { continue }
        $match = [regex]::Match($item.Text, '^#\s*pattern-ok:\s*(?<rule>[A-Za-z0-9-]+)(?:\s+(?<reason>\S.*))?$')
        $rule = if ($match.Success) { $match.Groups['rule'].Value } else { '' }
        $reason = if ($match.Success -and $match.Groups['reason'].Success) { $match.Groups['reason'].Value.Trim() } else { '' }
        [pscustomobject]@{
            Path   = $Path
            Line   = $item.Extent.StartLineNumber
            Rule   = $rule
            Reason = $reason
            Code   = Get-CodeHash -Text $item.Text
            Valid  = ($match.Success -and $reason -and $script:DefaultSeverity.ContainsKey($rule))
        }
    }
}

function Get-SuppressionFinding {
    <#
    .SYNOPSIS
        Reports a pattern-ok comment that is malformed, names an unknown rule, or has no reason.
    #>
    param([System.Management.Automation.Language.Token[]]$Token, [string]$Path)

    foreach ($marker in (Get-SuppressionMarker -Token $Token -Path $Path)) {
        $message = $null
        if (-not $marker.Rule) {
            $message = 'pattern-ok is not in the form "# pattern-ok: <rule-id> <reason>"'
        } elseif (-not $script:DefaultSeverity.ContainsKey($marker.Rule)) {
            $message = "pattern-ok names an unknown rule: $($marker.Rule)"
        } elseif (-not $marker.Reason) {
            $message = "pattern-ok for $($marker.Rule) carries no reason"
        }
        if ($message) {
            [pscustomobject]@{
                Path    = $Path
                Line    = $marker.Line
                Rule    = 'suppression'
                Message = $message
                Code    = $marker.Code
            }
        }
    }
}

function Get-AgentMarkerLine {
    <#
    .SYNOPSIS
        Returns the line numbers of the "# agent-callable" comments that are alone on their line.
    #>
    param([System.Management.Automation.Language.Token[]]$Token)

    $codeLine = @($Token | Where-Object { $_.Kind.ToString() -notin 'Comment', 'NewLine', 'EndOfInput' } | ForEach-Object { $_.Extent.StartLineNumber })
    foreach ($item in $Token) {
        if ($item.Kind.ToString() -eq 'Comment' -and $item.Text -match $script:AgentMarker -and $codeLine -notcontains $item.Extent.StartLineNumber) {
            $item.Extent.StartLineNumber
        }
    }
}

function Get-AgentFinding {
    <#
    .SYNOPSIS
        Returns the findings of the agent-callable rules in one parsed script (#375).

    .DESCRIPTION
        A script is agent-callable when it has the comment "# agent-callable" on a line of its own.
        An unmarked script gets one finding, and only when it calls Invoke-AgentContract.

        Script level means code that is not in a function or a script block. Inside those, output
        and warnings can be right, because AgentContract collects them from its script blocks. The
        blocks of ForEach-Object, & and . run in place, so they count as the code around them.
    #>
    param(
        [System.Management.Automation.Language.ScriptBlockAst]$Ast,
        [System.Management.Automation.Language.Token[]]$Token
    )

    $new = {
        param([int]$Line, [string]$Rule, [string]$Message)
        [pscustomobject]@{ Line = $Line; Rule = $Rule; Message = $Message }
    }
    $getDetail = {
        param($Node)
        $detail = Get-CommandDetail -Command $Node
        if ($detail.Name -and $script:AgentAlias.ContainsKey($detail.Name)) { $detail.Name = $script:AgentAlias[$detail.Name] }
        $detail
    }
    $isScriptLevel = {
        param($Node)
        for ($parent = $Node.Parent; $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $false }
            if ($parent -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
                $caller = $parent.Parent
                if ($caller -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
                if ($caller.CommandElements[0] -ne $parent -and (& $getDetail $caller).Name -ne 'ForEach-Object') { return $false }
            }
        }
        return $true
    }
    # Output that goes into an expression, a redirection or the next command is not printed. A
    # warning is not printed when stream 3 is redirected, or merged into output that is captured.
    $isCaptured = {
        param($Node, [string]$Stream = 'Output')
        for ($child = $Node; $child.Parent; $child = $child.Parent) {
            $parent = $child.Parent
            if ($child -is [System.Management.Automation.Language.CommandBaseAst]) {
                # Merges first: with 3>&1 > $null the parser lists the file before the merge.
                foreach ($redirection in @($child.Redirections | Sort-Object -Property { $_ -is [System.Management.Automation.Language.FileRedirectionAst] })) {
                    if ($redirection.FromStream.ToString() -notin $Stream, 'All') { continue }
                    if ($redirection -is [System.Management.Automation.Language.FileRedirectionAst]) { return $true }
                    $Stream = 'Output'
                }
            }
            if ($Stream -ne 'Output') { continue }
            if ($parent -is [System.Management.Automation.Language.PipelineAst] -and $parent.PipelineElements[-1] -ne $child) { return $true }
            if ($parent -is [System.Management.Automation.Language.ParenExpressionAst] -or
                $parent -is [System.Management.Automation.Language.AssignmentStatementAst] -or
                $parent -is [System.Management.Automation.Language.SubExpressionAst] -or
                $parent -is [System.Management.Automation.Language.ArrayExpressionAst]) { return $true }
        }
        return $false
    }

    $command = @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    $marker = @(Get-AgentMarkerLine -Token $Token)
    if ($marker.Count -eq 0) {
        foreach ($node in $command) {
            if ((& $getDetail $node).Name -eq 'Invoke-AgentContract') {
                & $new $node.Extent.StartLineNumber 'agent-marker' 'calls Invoke-AgentContract without the "# agent-callable" marker'
            }
        }
        return
    }
    $markerLine = $marker[0]

    $required = if ($Ast.ScriptRequirements) { $Ast.ScriptRequirements.RequiredPSVersion } else { $null }
    if ($required -ne [version]'7.4') {
        & $new $markerLine 'agent-requires' 'no #Requires -Version 7.4 line'
    }

    # The parameters that AgentContract reads, and SupportsShouldProcess.
    $supports = $false
    $declared = @{}
    if ($Ast.ParamBlock) {
        foreach ($attribute in $Ast.ParamBlock.Attributes) {
            if ($attribute.TypeName.Name -ne 'CmdletBinding') { continue }
            foreach ($named in $attribute.NamedArguments) {
                if ($named.ArgumentName -eq 'SupportsShouldProcess') {
                    $supports = $named.ExpressionOmitted -or (Get-BooleanLiteral $named.Argument) -eq $true
                }
            }
        }
        foreach ($parameter in $Ast.ParamBlock.Parameters) {
            $declared[$parameter.Name.VariablePath.UserPath] = $parameter.StaticType.Name
        }
    }
    if (-not $supports) { & $new $markerLine 'agent-parameter' 'the script does not declare SupportsShouldProcess' }
    foreach ($entry in @(@('Describe', 'SwitchParameter'), @('Apply', 'SwitchParameter'), @('PlanToken', 'String'))) {
        if ($declared[$entry[0]] -ne $entry[1]) {
            & $new $markerLine 'agent-parameter' "the script does not declare [$($entry[1] -replace 'Parameter$')]`$$($entry[0])"
        }
    }

    # The import must be a statement of the script itself, so that no branch can skip it, and the
    # contract call must be the last statement, because nothing after it runs.
    $imported = $false
    $last = $null
    foreach ($item in @(foreach ($block in $Ast.BeginBlock, $Ast.ProcessBlock, $Ast.EndBlock) { if ($block) { $block.Statements } })) {
        $last = $null
        if ($item -isnot [System.Management.Automation.Language.PipelineAst] -or
            $item.PipelineElements[0] -isnot [System.Management.Automation.Language.CommandAst]) { continue }
        $detail = & $getDetail $item.PipelineElements[0]
        if ($item.PipelineElements.Count -eq 1) { $last = $detail.Name }
        if ($detail.Name -ne 'Import-Module') { continue }
        $target = if ($detail.Parameters.ContainsKey('Name')) { $detail.Parameters['Name'] } elseif ($detail.Positional.Count -gt 0) { $detail.Positional[0] } else { $null }
        # In single quotes $PSScriptRoot is only text, so look for the variable itself.
        $isRooted = $target -and $target.Find({
                param($inner)
                $inner -is [System.Management.Automation.Language.VariableExpressionAst] -and $inner.VariablePath.UserPath -eq 'PSScriptRoot'
            }, $true)
        if ($isRooted -and
            $target.Extent.Text -match '\bAgentContract[''"\s\\/]+AgentContract\.psd1\b') { $imported = $true }
    }
    if (-not $imported) {
        & $new $markerLine 'agent-contract' 'no Import-Module, outside any branch, that names $PSScriptRoot and AgentContract/AgentContract.psd1 itself'
    }
    if ($last -ne 'Invoke-AgentContract') {
        & $new $markerLine 'agent-contract' 'the last statement of the script is not a call of Invoke-AgentContract'
    }

    # A script that ends early gives the caller no JSON, and after a return the exit code is 0.
    foreach ($node in $Ast.FindAll({
                param($inner)
                $inner -is [System.Management.Automation.Language.ExitStatementAst] -or $inner -is [System.Management.Automation.Language.ReturnStatementAst]
            }, $true)) {
        $isExit = $node -is [System.Management.Automation.Language.ExitStatementAst]
        if (-not $isExit) {
            # In a function or any script block, return ends only that.
            for ($parent = $node.Parent; $parent; $parent = $parent.Parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
                    $parent -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { break }
            }
            if ($parent) { continue }
        }
        & $new $node.Extent.StartLineNumber 'agent-contract' "$(if ($isExit) { 'exit' } else { 'return' }) ends the script without the JSON result"
    }

    foreach ($node in $command) {
        $detail = & $getDetail $node
        $line = $node.Extent.StartLineNumber
        if ($script:HostOutputCommand -contains $detail.Name) {
            & $new $line 'agent-output' "$($detail.Name) prints outside the JSON result"
        } elseif ((($detail.Name -eq 'Write-Warning' -and -not (& $isCaptured $node 'Warning')) -or
                ($detail.Name -eq 'Write-Output' -and -not (& $isCaptured $node))) -and (& $isScriptLevel $node)) {
            & $new $line 'agent-output' "$($detail.Name) at script level prints on stdout before the JSON result"
        }
        if ($detail.Name -eq 'ConvertTo-Json' -and -not $detail.Parameters.ContainsKey('Depth') -and -not $detail.Splatted) {
            & $new $line 'agent-json-depth' 'ConvertTo-Json has no -Depth'
        }
    }
    # [Console]::WriteLine(), [Console]::Out and $Host.UI.WriteLine(). $PSCmdlet.WriteObject() prints
    # past AgentContract, also from its script blocks.
    foreach ($node in $Ast.FindAll({ param($inner) $inner -is [System.Management.Automation.Language.MemberExpressionAst] }, $true)) {
        if ($node.Extent.Text -match '(?i)^(\[(System\.)?Console\]::(Write|Out\b|Error\b|OpenStandard(Output|Error))|(\$Host|\$PSCmdlet\.Host|\(Get-Host\))\.UI\.Write|\$PSCmdlet\.Write(Object|Warning)\b)') {
            & $new $node.Extent.StartLineNumber 'agent-output' 'writes to the console, outside the JSON result'
        }
    }
    # A bare value, such as 'text' or $result, is output too.
    foreach ($item in $Ast.FindAll({
                param($inner)
                $inner -is [System.Management.Automation.Language.PipelineAst] -and
                ($inner.Parent -is [System.Management.Automation.Language.NamedBlockAst] -or
                $inner.Parent -is [System.Management.Automation.Language.StatementBlockAst])
            }, $true)) {
        $value = $item.PipelineElements[-1]
        if ($value -isnot [System.Management.Automation.Language.CommandExpressionAst] -or
            (& $isCaptured $value) -or -not (& $isScriptLevel $item)) { continue }
        # [void] prints nothing. $i++ and a method call may print nothing, so the gate cannot tell.
        if ($value.Expression -is [System.Management.Automation.Language.ConvertExpressionAst] -and
            $value.Expression.Type.TypeName.Name -eq 'void') { continue }
        if (($value.Expression -is [System.Management.Automation.Language.UnaryExpressionAst] -and
                $value.Expression.TokenKind.ToString() -match '(PlusPlus|MinusMinus)$') -or
            $value.Expression -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) { continue }
        & $new $item.Extent.StartLineNumber 'agent-output' 'a value at script level prints on stdout before the JSON result'
    }
}

function Get-PatternFinding {
    <#
    .SYNOPSIS
        Returns every rule finding in one parsed file.
    #>
    param(
        [string]$Path,
        [string]$Text,
        [bool]$IsEndpoint,
        [bool]$IsTest
    )

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)

    $finding = New-Object 'System.Collections.Generic.List[object]'
    $lineText = @($Text -split "`r?`n")
    $add = {
        param([int]$Line, [string]$Rule, [string]$Message)
        $code = if ($Line -ge 1 -and $Line -le $lineText.Count) { $lineText[$Line - 1].Trim() } else { '' }
        $finding.Add([pscustomobject]@{
                Path    = $Path
                Line    = $Line
                Rule    = $Rule
                Message = $Message
                Code    = Get-CodeHash -Text $code
            })
    }

    # A parse error is its own rule, so turning ps51-syntax off in a repository that no longer
    # targets 5.1 cannot hide a file that cannot be parsed.
    if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
        foreach ($error in $parseErrors) {
            & $add $error.Extent.StartLineNumber 'parse-error' $error.Message
        }
    }

    $command = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
    foreach ($node in $command) {
        $detail = Get-CommandDetail -Command $node
        $name = $detail.Name

        if ($IsEndpoint -and $name -eq 'Move-Item' -and $detail.Parameters.ContainsKey('Force')) {
            $force = $detail.Parameters['Force']
            # -Force:$false has the same semantics as omitting it.
            $forceEnabled = -not ($force -and $force.Extent.Text -match '(?i)^\$false$')
            if ($forceEnabled) {
                & $add $node.Extent.StartLineNumber 'move-force-replace' 'Move-Item -Force is not a transactional replacement on Windows PowerShell'
            }
        }

        if ($script:PathCommand -contains $name -and -not $detail.Parameters.ContainsKey('LiteralPath')) {
            $pathArgument = $null
            if ($detail.Parameters.ContainsKey('Path')) {
                $pathArgument = $detail.Parameters['Path']
            } elseif ($detail.Parameters.ContainsKey('FilePath')) {
                # Out-File names its path parameter -FilePath.
                $pathArgument = $detail.Parameters['FilePath']
            } elseif ($detail.Positional.Count -gt 0) {
                $metadata = Get-CommandMetadata -Name $name
                $first = $null
                if ($metadata -and $metadata.Parameters) {
                    foreach ($parameter in $metadata.Parameters.Values) {
                        foreach ($attribute in $parameter.Attributes) {
                            if ($attribute -is [System.Management.Automation.ParameterAttribute] -and $attribute.Position -eq 0) {
                                $first = $parameter
                                break
                            }
                        }
                        if ($first) { break }
                    }
                }
                if ($first -and ($first.Name -eq 'Path' -or $first.Name -eq 'FilePath')) {
                    $pathArgument = $detail.Positional[0]
                }
            }
            if (Test-VariablePath -Argument $pathArgument) {
                & $add $node.Extent.StartLineNumber 'literal-path' "$name is given a variable path; use -LiteralPath"
            }
        }

        # PowerShell 7.7 renamed -TimeoutSec to -ConnectionTimeoutSeconds; the alias resolves to
        # the new name, so accept either.
        $hasTimeout = $detail.Parameters.ContainsKey('TimeoutSec') -or $detail.Parameters.ContainsKey('ConnectionTimeoutSeconds')
        if ($script:WebCommand -contains $name -and -not $hasTimeout -and -not $detail.Splatted) {
            & $add $node.Extent.StartLineNumber 'web-timeout' "$name has no -TimeoutSec"
        }

        if ($detail.Parameters.ContainsKey('ErrorAction') -or $detail.Parameters.ContainsKey('ea')) {
            $argument = if ($detail.Parameters.ContainsKey('ErrorAction')) { $detail.Parameters['ErrorAction'] } else { $detail.Parameters['ea'] }
            $value = if ($argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $argument.Value } else { $null }
            if ($value -and ($script:SilentValue -contains $value)) {
                & $add $node.Extent.StartLineNumber 'silentlycontinue-comment' "ErrorAction $value with no comment"
            }
        }

        # test-child-stderr only applies to a native command: a PowerShell cmdlet or function
        # does not write to the process's stderr. A call operator with no static name runs a path
        # or command from a variable, which is native, so it is checked too.
        $isNative = $false
        if ($name) {
            $metadata = Get-CommandMetadata -Name $name
            $isNative = ($metadata -and $metadata.CommandType -eq 'Application')
        } else {
            $isNative = $true
        }

        if ($IsTest -and $isNative) {
            $merged = @($node.Redirections | Where-Object {
                    $_ -is [System.Management.Automation.Language.MergingRedirectionAst] -and
                    $_.FromStream.ToString() -eq 'Error' -and
                    $_.ToStream.ToString() -eq 'Output'
                })
            if ($merged.Count -gt 0) {
                $block = $node
                $scriptBlock = $null
                while ($block) {
                    if ($block -is [System.Management.Automation.Language.ScriptBlockAst]) { $scriptBlock = $block; break }
                    $block = $block.Parent
                }
                $hasContinue = $false
                if ($scriptBlock) {
                    # Only assignments before the command count, in the same execution path; the
                    # last one in effect decides, so a later Stop wins over an earlier Continue.
                    $assignments = @($scriptBlock.FindAll({
                                param($inner)
                                if ($inner -isnot [System.Management.Automation.Language.AssignmentStatementAst]) { return $false }
                                if ($inner.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { return $false }
                                if ($inner.Left.VariablePath.UserPath -ne 'ErrorActionPreference') { return $false }
                                if ($inner.Extent.StartOffset -ge $node.Extent.StartOffset) { return $false }
                                return (Test-SameExecutionPath -Assignment $inner -Command $node)
                            }, $true))
                    $last = $null
                    foreach ($assignment in $assignments) {
                        if (-not $last -or $assignment.Extent.StartOffset -gt $last.Extent.StartOffset) { $last = $assignment }
                    }
                    # SilentlyContinue holds "Continue" but is not Continue.
                    $hasContinue = ($null -ne $last -and $last.Right.Extent.Text -match '(?i)^[''"]?Continue[''"]?$')
                }
                if (-not $hasContinue) {
                    & $add $node.Extent.StartLineNumber 'test-child-stderr' '2>&1 without $ErrorActionPreference = Continue'
                }
            }
        }
    }

    # ps51-syntax on 7: constructs 5.1 cannot parse.
    foreach ($node in $ast.FindAll({ param($inner) $true }, $true)) {
        $typeName = $node.GetType().Name
        if ($typeName -eq 'TernaryExpressionAst') {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'ternary expression; 5.1 cannot parse it'
        } elseif ($typeName -eq 'PipelineChainAst') {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'pipeline chain (&& or ||); 5.1 cannot parse it'
        } elseif ($typeName -eq 'BinaryExpressionAst' -and $node.Operator.ToString() -eq 'QuestionQuestion') {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'null-coalescing operator; 5.1 cannot parse it'
        } elseif ($typeName -eq 'AssignmentStatementAst' -and $node.Operator.ToString() -eq 'QuestionQuestionEquals') {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'null-coalescing assignment; 5.1 cannot parse it'
        } elseif ($typeName -eq 'MemberExpressionAst' -and (Test-NullConditional -Node $node)) {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'null-conditional member access; 5.1 cannot parse it'
        } elseif ($typeName -eq 'InvokeMemberExpressionAst' -and (Test-NullConditional -Node $node)) {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'null-conditional method call; 5.1 cannot parse it'
        } elseif ($typeName -eq 'IndexExpressionAst' -and (Test-NullConditional -Node $node)) {
            & $add $node.Extent.StartLineNumber 'ps51-syntax' 'null-conditional index; 5.1 cannot parse it'
        }
    }

    foreach ($node in $ast.FindAll({ param($inner) $inner -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
        if ($node.Value -match '\.tmp$') {
            & $add $node.Extent.StartLineNumber 'fixed-temp-name' "fixed temporary name: $($node.Value)"
        }
    }

    foreach ($node in $ast.FindAll({
                param($inner)
                $inner -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $inner.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $inner.Member.Value -eq 'ShouldProcess' -and
                $inner.Expression -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $inner.Expression.VariablePath.UserPath -eq 'PSCmdlet'
            }, $true)) {
        $inTry = $false
        $parent = $node.Parent
        while ($parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
                # The call is deferred: the enclosing try protects the definition, not the run.
                break
            }
            if ($parent -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
                # '& { ... }' and '. { ... }' run now, inside the try. A script block handed to a
                # command as an argument ('& Save-Work { ... }') may be stored and run later, so it
                # is deferred even though the command has an invocation operator.
                $invoker = $parent.Parent
                $immediate = $false
                if ($invoker -is [System.Management.Automation.Language.CommandAst] -and
                    $invoker.InvocationOperator.ToString() -ne 'Unknown' -and
                    $invoker.CommandElements.Count -gt 0) {
                    $target = $invoker.CommandElements[0]
                    $immediate = $target.Extent.StartOffset -le $parent.Extent.StartOffset -and
                        $target.Extent.EndOffset -ge $parent.Extent.EndOffset
                }
                if (-not $immediate) { break }
            }
            if ($parent -is [System.Management.Automation.Language.PipelineAst] -and
                $parent.PSObject.Properties['Background'] -and $parent.Background) {
                # A background pipeline runs in a job; a throw there does not reach an outer catch.
                break
            }
            if ($parent -is [System.Management.Automation.Language.TryStatementAst]) {
                # Only the try body is protected; a throw in catch or finally is not caught there.
                if ($node.Extent.StartOffset -ge $parent.Body.Extent.StartOffset -and
                    $node.Extent.EndOffset -le $parent.Body.Extent.EndOffset) {
                    $inTry = $true
                    break
                }
            }
            $parent = $parent.Parent
        }
        if (-not $inTry) {
            & $add $node.Extent.StartLineNumber 'shouldprocess-try' 'ShouldProcess outside a try block'
        }
    }

    foreach ($node in $ast.FindAll({
                param($inner)
                $inner -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $inner.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $script:PreferenceName -contains $inner.Left.VariablePath.UserPath -and
                $inner.Right.Extent.Text -match '(?i)^[''"]?(SilentlyContinue|Ignore)[''"]?$'
            }, $true)) {
        & $add $node.Extent.StartLineNumber 'silentlycontinue-comment' "$($node.Left.VariablePath.UserPath) set to $($node.Right.Extent.Text.Trim()) with no comment"
    }

    # nested-confirm: a file write in a SupportsShouldProcess function outside its gate.
    foreach ($function in $ast.FindAll({ param($inner) $inner -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $supports = $false
        if ($function.Body.ParamBlock) {
            foreach ($attribute in $function.Body.ParamBlock.Attributes) {
                if ($attribute.TypeName.Name -ne 'CmdletBinding') { continue }
                foreach ($named in $attribute.NamedArguments) {
                    if ($named.ArgumentName -ne 'SupportsShouldProcess') { continue }
                    if (-not $named.Argument -or $named.Argument.Extent.Text -notmatch '(?i)^\$false$') { $supports = $true }
                }
            }
        }
        if (-not $supports) { continue }

        foreach ($inner in $function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $innerDetail = Get-CommandDetail -Command $inner
            if ($script:WriteCommand -notcontains $innerDetail.Name) { continue }
            if ($innerDetail.Parameters.ContainsKey('WhatIf') -and $innerDetail.Parameters.ContainsKey('Confirm')) {
                $whatIf = $innerDetail.Parameters['WhatIf']
                $confirm = $innerDetail.Parameters['Confirm']
                if ($whatIf -and $whatIf.Extent.Text -match '(?i)^\$false$' -and $confirm -and $confirm.Extent.Text -match '(?i)^\$false$') { continue }
            }
            $gated = $false
            $parent = $inner.Parent
            while ($parent -and $parent -ne $function.Body) {
                if ($parent -is [System.Management.Automation.Language.IfStatementAst]) {
                    foreach ($clause in $parent.Clauses) {
                        $condition = Get-IfCondition -Clause $clause
                        $block = Get-IfBlock -Clause $clause
                        if (-not $condition -or -not $block) { continue }
                        # The write must be inside the block that the ShouldProcess call gates.
                        if ($inner.Extent.StartOffset -lt $block.Extent.StartOffset -or
                            $inner.Extent.EndOffset -gt $block.Extent.EndOffset) { continue }
                        if (Test-PositiveShouldProcess -Condition $condition) { $gated = $true }
                    }
                }
                $parent = $parent.Parent
            }
            if (-not $gated) {
                & $add $inner.Extent.StartLineNumber 'nested-confirm' "$($innerDetail.Name) outside the ShouldProcess gate in $($function.Name)"
            }
        }
    }

    if (-not $IsTest) {
        foreach ($item in (Get-AgentFinding -Ast $ast -Token $tokens)) { & $add $item.Line $item.Rule $item.Message }
    }

    # Suppression: a valid pattern-ok comment on the line or the line above.
    $commentLines = @(Get-CommentLine -Token $tokens)
    $suppression = @{}
    foreach ($marker in (Get-SuppressionMarker -Token $tokens -Path $Path)) {
        if (-not $marker.Valid) { continue }
        $suppression[$marker.Rule] = @($suppression[$marker.Rule]) + $marker.Line
    }

    $kept = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in $finding) {
        $lines = @()
        if ($suppression.ContainsKey($item.Rule)) { $lines = @($suppression[$item.Rule]) }
        if ($lines -contains $item.Line -or $lines -contains ($item.Line - 1)) { continue }
        if ($item.Rule -eq 'silentlycontinue-comment' -and ($commentLines -contains $item.Line -or $commentLines -contains ($item.Line - 1))) { continue }
        $kept.Add($item)
    }

    foreach ($item in (Get-SuppressionFinding -Token $tokens -Path $Path)) { $kept.Add($item) }
    return $kept.ToArray()
}

function Get-GlobProblem {
    <#
    .SYNOPSIS
        Returns why a glob is too expensive or unsupported, or nothing when it is fine.
    #>
    param([string]$Glob)

    if ($Glob.Trim() -eq '') { return 'is empty' }
    if ($Glob.Length -gt 200) { return 'is longer than 200 characters' }
    $wildcards = ([regex]::Matches($Glob, '[*?]')).Count
    if ($wildcards -gt 8) { return 'has more than 8 wildcard characters' }
    return $null
}

function ConvertFrom-GlobList {
    <#
    .SYNOPSIS
        Reads a TOML array of quoted strings into a string array.
    #>
    param([string]$Value, [string]$Source)

    $trimmed = $Value.Trim()
    if (-not $trimmed.StartsWith('[') -or -not $trimmed.EndsWith(']')) {
        throw "$Source expects an array of quoted strings, found: $trimmed"
    }
    $inner = $trimmed.Substring(1, $trimmed.Length - 2).Trim()
    if ($inner -eq '') { return @() }
    $list = New-Object 'System.Collections.Generic.List[string]'
    $rest = $inner
    while ($rest -ne '') {
        $match = [regex]::Match($rest, '\A\s*"(?<item>[^"]*)"\s*(,|\z)')
        if (-not $match.Success) { throw "$Source has an array entry that is not a quoted string: $rest" }
        $item = $match.Groups['item'].Value
        $problem = Get-GlobProblem -Glob $item
        if ($problem) { throw "$Source glob `"$item`" $problem" }
        $list.Add($item)
        $rest = $rest.Substring($match.Length).TrimStart()
    }
    return $list.ToArray()
}

function ConvertFrom-PatternToml {
    <#
    .SYNOPSIS
        Reads .pattern-gate.toml into the settings object.
    #>
    param([string]$Text, [string]$Source)

    $settings = [pscustomobject]@{
        Endpoint = @()
        Test     = @()
        Skip     = @()
        Severity = @{}
    }

    $section = ''
    foreach ($raw in ($Text -split "`r?`n")) {
        $clean = New-Object System.Text.StringBuilder
        $inString = $false
        for ($index = 0; $index -lt $raw.Length; $index++) {
            $character = $raw[$index]
            if ($inString) {
                [void]$clean.Append($character)
                if ($character -eq '\' -and $index + 1 -lt $raw.Length) { $index++; [void]$clean.Append($raw[$index]) }
                elseif ($character -eq '"') { $inString = $false }
            } elseif ($character -eq '"') {
                $inString = $true
                [void]$clean.Append($character)
            } elseif ($character -eq '#') {
                break
            } else {
                [void]$clean.Append($character)
            }
        }
        $line = $clean.ToString().Trim()
        if ($line -eq '') { continue }

        $header = [regex]::Match($line, '^\[(?<name>[A-Za-z0-9_-]+)\]$')
        if ($header.Success) {
            $section = $header.Groups['name'].Value
            if ($section -ne 'severity') { throw "$Source has an unknown section [$section]" }
            continue
        }

        $pair = [regex]::Match($line, '^(?<key>[A-Za-z0-9_-]+)\s*=\s*(?<value>.+)$')
        if (-not $pair.Success) { throw "$Source has a line that is not key = value: $line" }
        $key = $pair.Groups['key'].Value
        $value = $pair.Groups['value'].Value.Trim()

        if ($section -eq 'severity') {
            if (-not $script:DefaultSeverity.ContainsKey($key)) { throw "$Source names an unknown rule: $key" }
            if ($key -eq 'suppression') { throw "$Source cannot override the internal suppression rule." }
            $quoted = [regex]::Match($value, '^"(?<level>error|warning|off)"$')
            if (-not $quoted.Success) { throw "$Source severity for $key must be a quoted error, warning or off: $value" }
            $settings.Severity[$key] = $quoted.Groups['level'].Value
            continue
        }

        if ($key -notin 'endpoint', 'test', 'skip') { throw "$Source has an unknown key: $key" }
        $list = @(ConvertFrom-GlobList -Value $value -Source $Source)
        switch ($key) {
            'endpoint' { $settings.Endpoint = $list }
            'test' { $settings.Test = $list }
            'skip' { $settings.Skip = $list }
            default { throw "$Source has an unknown key: $key" }
        }
    }
    return $settings
}

function ConvertTo-GlobRegex {
    <#
    .SYNOPSIS
        Converts a path glob to an anchored regular expression.
    #>
    param([string]$Glob)

    $normal = ($Glob -replace '\\', '/').TrimStart('/')
    # A folder written as "Packages/" means everything below it, not the folder entry itself.
    if ($normal.EndsWith('/')) { $normal += '**' }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('\A')
    for ($index = 0; $index -lt $normal.Length; $index++) {
        $character = $normal[$index]
        if ($character -eq '*') {
            if ($index + 1 -lt $normal.Length -and $normal[$index + 1] -eq '*') {
                $index++
                if ($index + 1 -lt $normal.Length -and $normal[$index + 1] -eq '/') {
                    $index++
                    [void]$builder.Append('(?:.*/)?')
                } else {
                    [void]$builder.Append('.*')
                }
            } else {
                [void]$builder.Append('[^/]*')
            }
        } elseif ($character -eq '?') {
            [void]$builder.Append('[^/]')
        } else {
            [void]$builder.Append([regex]::Escape([string]$character))
        }
    }
    [void]$builder.Append('\z')
    return $builder.ToString()
}

function Test-PathMatch {
    <#
    .SYNOPSIS
        True when a repository-relative path matches any glob.
    #>
    param([string]$Path, [string[]]$Glob)

    foreach ($item in $Glob) {
        if ($Path -cmatch (ConvertTo-GlobRegex -Glob $item)) { return $true }
    }
    return $false
}

function Get-TrackedPowerShellFile {
    <#
    .SYNOPSIS
        Lists the tracked .ps1 and .psm1 files.
    #>
    param([string]$RepoRoot)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    # The root goes in WorkingDirectory, not the argument string: a root containing a quote
    # cannot be escaped portably there.
    $psi.WorkingDirectory = $RepoRoot
    $psi.Arguments = 'ls-files -z'
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($psi)
    $errorTask = $process.StandardError.ReadToEndAsync()
    $buffer = New-Object System.IO.MemoryStream
    $process.StandardOutput.BaseStream.CopyTo($buffer)
    $process.WaitForExit()
    $errorText = $errorTask.Result
    if ($process.ExitCode -ne 0) {
        throw "git ls-files failed with exit code $($process.ExitCode) in '$RepoRoot': $($errorText.Trim())"
    }
    # Paths are bytes on the wire; PowerShell's line-splitting capture would fold a name that
    # contains a newline into one that does not exist.
    $strictPath = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList @($false, $true)
    try { $pathText = $strictPath.GetString($buffer.ToArray()) }
    catch { throw 'git ls-files returned a path that is not valid UTF-8; rename that tracked path or convert it to UTF-8.' }
    $files = @($pathText -split "`0" | Where-Object { $_ -and $_ -match '(?i)\.psm?1$' })
    if ($files.Count -eq 0) { throw "git ls-files returned no PowerShell files in '$RepoRoot'." }
    return $files
}

function Resolve-ConfigPath {
    <#
    .SYNOPSIS
        Resolves the settings path once, against the PowerShell location when it is relative.
    .DESCRIPTION
        [System.IO.File] resolves a relative path against the process working directory, which
        Set-Location and Push-Location do not always update. Resolving here keeps the settings
        file and its baseline beside each other and beside the path the caller sees.
    #>
    param([string]$ConfigFile, [string]$Root)

    if (-not $ConfigFile) { return (Join-Path -Path $Root -ChildPath '.pattern-gate.toml') }
    if ([System.IO.Path]::IsPathRooted($ConfigFile)) { return $ConfigFile }
    return (Join-Path -Path (Get-Location).ProviderPath -ChildPath $ConfigFile)
}

function Get-BaselinePath {
    <#
    .SYNOPSIS
        Returns the baseline path next to the settings file, or under the root when it has no folder.
    #>
    param([string]$ConfigFile, [string]$Root)

    $resolved = $ConfigFile
    if (-not [System.IO.Path]::IsPathRooted($resolved)) {
        $resolved = [System.IO.Path]::Combine((Get-Location).ProviderPath, $resolved)
    }
    $directory = Split-Path -Parent -Path $resolved
    if (-not $directory) { $directory = $Root }
    return (Join-Path -Path $directory -ChildPath '.pattern-baseline.psd1')
}

function Get-BaseFindingCount {
    <#
    .SYNOPSIS
        Counts the findings in the base ref's version of each file, by fingerprint.
    .DESCRIPTION
        The rules run over the ref's content, so a new occurrence is detected even when the
        checked-in baseline was edited to cover it. A file absent from the ref contributes none.
    #>
    param([string]$RepoRoot, [string]$Ref, [psobject]$Settings, [string[]]$Path)

    $counts = New-Object -TypeName System.Collections.Hashtable -ArgumentList ([System.StringComparer]::Ordinal)
    foreach ($relative in $Path) {
        $text = Get-GitBlobText -RepoRoot $RepoRoot -Ref $Ref -RelativePath $relative
        if ($null -eq $text) { continue }
        $normal = $relative -replace '\\', '/'
        $endpointGlob = @($Settings.Endpoint)
        $testGlob = @($Settings.Test)
        $isEndpoint = if ($endpointGlob.Count -eq 0) { $true } else { Test-PathMatch -Path $normal -Glob $endpointGlob }
        $isTest = $testGlob.Count -gt 0 -and (Test-PathMatch -Path $normal -Glob $testGlob)
        foreach ($item in (Get-PatternFinding -Path $normal -Text $text -IsEndpoint $isEndpoint -IsTest $isTest)) {
            $key = '{0}|{1}|{2}' -f $item.Path, $item.Rule, $item.Code
            if (-not $counts.ContainsKey($key)) { $counts[$key] = 0 }
            $counts[$key]++
        }
    }
    return $counts
}

function Get-FindingIncrease {
    <#
    .SYNOPSIS
        Lists the current findings whose fingerprint occurs more often than in the base.
    #>
    param([object[]]$Current, [hashtable]$Base)

    # PowerShell hashtables compare keys without case, which would merge A.ps1 with a.ps1
    # on a case-sensitive filesystem.
    $seen = New-Object -TypeName System.Collections.Hashtable -ArgumentList ([System.StringComparer]::Ordinal)
    $increase = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in $Current) {
        $key = '{0}|{1}|{2}' -f $item.Path, $item.Rule, $item.Code
        if (-not $seen.ContainsKey($key)) { $seen[$key] = 0 }
        $seen[$key]++
        $limit = if ($Base.ContainsKey($key)) { [int]$Base[$key] } else { 0 }
        if ($seen[$key] -gt $limit) {
            # A finding from Get-PatternFinding directly carries no severity; the caller adds it.
            $severity = if ($item.PSObject.Properties['Severity']) { $item.Severity } else { 'error' }
            $increase.Add([pscustomobject]@{
                    Path     = $item.Path
                    Rule     = $item.Rule
                    Line     = $item.Line
                    Base     = $limit
                    Current  = $seen[$key]
                    Severity = $severity
                })
        }
    }
    return $increase.ToArray()
}

function ConvertTo-GitArgument {
    <#
    .SYNOPSIS
        Quotes one argument for a ProcessStartInfo command line.
    .DESCRIPTION
        A repository path or file name may contain a quote. Arguments is one string, parsed with
        the Windows rules on both hosts, so a quote is backslash-escaped and the value wrapped.
    #>
    param([string]$Value)

    if ($Value -notmatch '[\s"]') { return $Value }
    $builder = New-Object System.Text.StringBuilder
    $null = $builder.Append([char]'"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq [char]'\') { $backslashes++; continue }
        if ($character -eq [char]'"') {
            $null = $builder.Append([char]'\', 2 * $backslashes + 1)
            $null = $builder.Append([char]'"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) {
            $null = $builder.Append([char]'\', $backslashes)
            $backslashes = 0
        }
        $null = $builder.Append($character)
    }
    if ($backslashes -gt 0) { $null = $builder.Append([char]'\', 2 * $backslashes) }
    $null = $builder.Append([char]'"')
    return $builder.ToString()
}

function Get-GitBlobText {
    <#
    .SYNOPSIS
        Returns a blob's text at a ref, decoded the same way as a working-tree file.
    .DESCRIPTION
        git show keeps a UTF-8 BOM as U+FEFF, while File.ReadAllText strips it; parsing the two
        differently would move the first command on line 1 and change its findings. The bytes are
        read through a Process so the console code page never applies.
    #>
    param([string]$RepoRoot, [string]$Ref, [string]$RelativePath)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $psi.WorkingDirectory = $RepoRoot
    $psi.Arguments = 'show ' + (ConvertTo-GitArgument ('{0}:{1}' -f $Ref, $RelativePath))
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($psi)
    $errorTask = $process.StandardError.ReadToEndAsync()
    $buffer = New-Object System.IO.MemoryStream
    $process.StandardOutput.BaseStream.CopyTo($buffer)
    $process.WaitForExit()
    $null = $errorTask.Result
    if ($process.ExitCode -ne 0) { return $null }

    # StreamReader with BOM detection matches File.ReadAllText for UTF-8, UTF-16 and UTF-32 in
    # both byte orders, and strips the mark either way.
    $stream = New-Object -TypeName System.IO.MemoryStream -ArgumentList @(, $buffer.ToArray())
    $utf8 = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList @($false, $false)
    $reader = New-Object -TypeName System.IO.StreamReader -ArgumentList @($stream, $utf8, $true)
    try {
        return $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
        $stream.Dispose()
    }
}

function Get-RepoRelativePath {
    <#
    .SYNOPSIS
        Returns a path relative to the repository root, with forward slashes.
    .DESCRIPTION
        git rev-parse reports the root with forward slashes while Join-Path uses the platform
        separator, so a byte-for-byte prefix test fails on Windows and the path stays absolute.
    #>
    param([string]$Path, [string]$Root)

    $normalPath = $Path -replace '\\', '/'
    $normalRoot = $Root -replace '\\', '/'
    if ($normalPath.StartsWith($normalRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $normalPath.Substring($normalRoot.Length).TrimStart('/')
    }
    return $normalPath
}

function ConvertTo-OrdinalBaseline {
    <#
    .SYNOPSIS
        Rebuilds a file-to-rule baseline table with case-sensitive keys.
    .DESCRIPTION
        A PowerShell hashtable compares keys without case, so A.ps1 and a.ps1 would share one
        entry. Both levels are rebuilt with an ordinal comparer.
    #>
    param($Table)

    $result = New-Object -TypeName System.Collections.Hashtable -ArgumentList ([System.StringComparer]::Ordinal)
    if ($null -eq $Table) { return $result }
    foreach ($file in $Table.Keys) {
        $rules = New-Object -TypeName System.Collections.Hashtable -ArgumentList ([System.StringComparer]::Ordinal)
        foreach ($rule in $Table[$file].Keys) { $rules[$rule] = [int]$Table[$file][$rule] }
        $result[$file] = $rules
    }
    return $result
}

function Get-BaselineFromRef {
    <#
    .SYNOPSIS
        Reads a baseline committed at a git ref, or returns nothing when the ref has none.
    #>
    param([string]$RepoRoot, [string]$Ref, [string]$RelativePath)

    $result = Invoke-GitText -RepoRoot $RepoRoot -Argument @('show', ('{0}:{1}' -f $Ref, $RelativePath))
    if ($result.ExitCode -ne 0) { return $null }

    $temp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($temp, $result.Text)
        return (ConvertTo-OrdinalBaseline -Table (Import-PowerShellDataFile -LiteralPath $temp))
    } finally {
        Remove-Item -LiteralPath $temp -Force
    }
}

function Get-BaselineIncrease {
    <#
    .SYNOPSIS
        Lists the checked-in baseline entries that were added or raised over the base baseline.
    #>
    param([hashtable]$Baseline, [hashtable]$Base)

    $increase = New-Object 'System.Collections.Generic.List[object]'
    foreach ($file in $Baseline.Keys) {
        foreach ($rule in $Baseline[$file].Keys) {
            $baseCount = 0
            if ($Base.ContainsKey($file) -and $Base[$file].ContainsKey($rule)) { $baseCount = [int]$Base[$file][$rule] }
            if ([int]$Baseline[$file][$rule] -gt $baseCount) {
                $increase.Add([pscustomobject]@{
                        Path     = $file
                        Rule     = $rule
                        Line     = 0
                        Base     = $baseCount
                        Current  = [int]$Baseline[$file][$rule]
                        Severity = 'error'
                    })
            }
        }
    }
    return $increase.ToArray()
}

function Get-PatternBaseline {
    <#
    .SYNOPSIS
        Reads the known findings, one count per file and rule.
    #>
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return (New-Object -TypeName System.Collections.Hashtable -ArgumentList ([System.StringComparer]::Ordinal))
    }
    return (ConvertTo-OrdinalBaseline -Table (Import-PowerShellDataFile -LiteralPath $Path))
}

function Invoke-PatternCheck {
    <#
    .SYNOPSIS
        Runs every rule over the tracked files and splits the findings into known and new.
    #>
    param([string]$RepoRoot, [psobject]$Settings, [hashtable]$Baseline = @{})

    $files = @(Get-TrackedPowerShellFile -RepoRoot $RepoRoot)
    $endpointGlob = @($Settings.Endpoint)
    $testGlob = @($Settings.Test)
    $skipGlob = @($Settings.Skip)
    $finding = New-Object 'System.Collections.Generic.List[object]'
    foreach ($relative in $files) {
        $normal = $relative -replace '\\', '/'
        if (Test-PathMatch -Path $normal -Glob $skipGlob) { continue }

        $full = [System.IO.Path]::Combine($RepoRoot, $relative)
        if (-not [System.IO.File]::Exists($full)) {
            throw "Tracked file '$normal' does not resolve under '$RepoRoot'."
        }
        $text = [System.IO.File]::ReadAllText($full)

        $isEndpoint = if ($endpointGlob.Count -eq 0) { $true } else { Test-PathMatch -Path $normal -Glob $endpointGlob }
        $isTest = $testGlob.Count -gt 0 -and (Test-PathMatch -Path $normal -Glob $testGlob)

        foreach ($item in (Get-PatternFinding -Path $normal -Text $text -IsEndpoint $isEndpoint -IsTest $isTest)) {
            $level = $script:DefaultSeverity[$item.Rule]
            if ($Settings.Severity.ContainsKey($item.Rule)) { $level = $Settings.Severity[$item.Rule] }
            if ($level -eq 'off') { continue }
            $item | Add-Member -NotePropertyName Severity -NotePropertyValue $level
            $finding.Add($item)
        }
    }
    # Split the findings against the baseline: the first N occurrences of a file and rule are
    # known, any beyond it are new, and an entry recording more than the tree has is stale.
    $actual = @{}
    foreach ($item in $finding) {
        $key = '{0}|{1}' -f $item.Path, $item.Rule
        if (-not $actual.ContainsKey($key)) { $actual[$key] = 0 }
        $actual[$key]++
    }

    $seen = @{}
    $unknown = New-Object 'System.Collections.Generic.List[object]'
    $known = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in $finding) {
        $key = '{0}|{1}' -f $item.Path, $item.Rule
        if (-not $seen.ContainsKey($key)) { $seen[$key] = 0 }
        $seen[$key]++
        $limit = 0
        if ($Baseline.ContainsKey($item.Path) -and $Baseline[$item.Path].ContainsKey($item.Rule)) {
            $limit = [int]$Baseline[$item.Path][$item.Rule]
        }
        if ($seen[$key] -le $limit) { $known.Add($item) } else { $unknown.Add($item) }
    }

    $stale = New-Object 'System.Collections.Generic.List[object]'
    foreach ($file in $Baseline.Keys) {
        foreach ($rule in $Baseline[$file].Keys) {
            $level = $script:DefaultSeverity[$rule]
            if ($Settings.Severity.ContainsKey($rule)) { $level = $Settings.Severity[$rule] }
            if ($level -eq 'off') { continue }
            $key = '{0}|{1}' -f $file, $rule
            $found = if ($actual.ContainsKey($key)) { $actual[$key] } else { 0 }
            if ($found -lt [int]$Baseline[$file][$rule]) {
                $stale.Add([pscustomobject]@{ Path = $file; Rule = $rule; Baseline = [int]$Baseline[$file][$rule]; Found = $found })
            }
        }
    }

    return [pscustomobject]@{
        Findings = $finding.ToArray()
        Unknown  = $unknown.ToArray()
        Known    = $known.ToArray()
        Stale    = $stale.ToArray()
        Files    = $files.Count
    }
}

# Dot-sourcing (the tests do) loads the functions and runs nothing.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if (-not (Get-Command -Name git -CommandType Application)) {
        throw 'git is not on PATH. Tools/Test-ScriptPatterns.ps1 needs git ls-files to list the tracked files.'
    }
    $repositoryRoot = if ($Root) { $Root } else { Split-Path -Path $PSScriptRoot -Parent }
    $top = & git -C $repositoryRoot rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0) { throw "'$repositoryRoot' is not inside a git work tree." }
    $top = ($top -join '').Trim()
    $configPath = Resolve-ConfigPath -ConfigFile $ConfigFile -Root $top
    $baselinePath = if ($BaselineFile) { $BaselineFile } else { Get-BaselinePath -ConfigFile $configPath -Root $top }

    $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        $settings = ConvertFrom-PatternToml -Text ([System.IO.File]::ReadAllText($configPath)) -Source $configPath
    }
    $baseline = Get-PatternBaseline -Path $baselinePath

    # The baseline may only shrink. Compare it with the base branch when that branch has one.
    $baseRef = $BaselineBase
    if ($baseRef) {
        $verify = Invoke-GitText -RepoRoot $top -Argument @('rev-parse', '--verify', '--quiet', $baseRef)
        if ($verify.ExitCode -ne 0) { throw "BaselineBase '$baseRef' is not a git ref in '$top'." }
    }
    if (-not $baseRef) {
        $candidates = New-Object 'System.Collections.Generic.List[string]'
        if ($env:GITHUB_BASE_REF) {
            $candidates.Add("origin/$($env:GITHUB_BASE_REF)")
            $candidates.Add($env:GITHUB_BASE_REF)
        }
        $candidates.Add('origin/main')
        $candidates.Add('main')
        foreach ($candidate in $candidates) {
            $verify = Invoke-GitText -RepoRoot $top -Argument @('rev-parse', '--verify', '--quiet', $candidate)
            if ($verify.ExitCode -eq 0) { $baseRef = $candidate; break }
        }
    }
    $result = Invoke-PatternCheck -RepoRoot $top -Settings $settings -Baseline $baseline
    $increase = @()
    if ($baseRef) {
        # The checked-in baseline may only shrink, and the source may only lose findings: a raised
        # entry and a replaced finding are both failures.
        $relativeBaseline = Get-RepoRelativePath -Path $baselinePath -Root $top
        $gateAtBase = Invoke-GitText -RepoRoot $top -Argument @('cat-file', '-e', ('{0}:Tools/Test-ScriptPatterns.ps1' -f $baseRef))
        if ($gateAtBase.ExitCode -eq 0) {
            # Once the gate exists at the base, a missing baseline means an empty one: no entry
            # may be added. Only the adoption PR, which adds the gate too, skips this.
            $baseBaseline = Get-BaselineFromRef -RepoRoot $top -Ref $baseRef -RelativePath $relativeBaseline
            if (-not $baseBaseline) { $baseBaseline = @{} }
            $increase += @(Get-BaselineIncrease -Baseline $baseline -Base $baseBaseline)
        }

        # Sort-Object -Unique is case-insensitive and would merge A.ps1 with a.ps1 on Linux.
        $pathSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($item in $result.Findings) { $null = $pathSet.Add($item.Path) }
        $paths = @($pathSet)
        $baseCounts = Get-BaseFindingCount -RepoRoot $top -Ref $baseRef -Settings $settings -Path $paths
        $increase += @(Get-FindingIncrease -Current $result.Findings -Base $baseCounts)
    }
    $result | Add-Member -NotePropertyName BaselineIncrease -NotePropertyValue @($increase)
} catch {
    [Console]::Error.WriteLine("Test-ScriptPatterns: $($_.Exception.Message)")
    if ($PassThru) { throw }
    exit 2
}

if ($PassThru) { return $result }

foreach ($item in $result.Unknown) {
    Write-Output ('{0}:{1} {2} {3}' -f $item.Path, $item.Line, $item.Rule, $item.Message)
}
foreach ($item in $result.Stale) {
    Write-Output ('STALE {0} {1} (baseline {2}, found {3})' -f $item.Path, $item.Rule, $item.Baseline, $item.Found)
}
foreach ($item in $result.BaselineIncrease) {
    Write-Output ('INCREASE {0} {1} (base {2}, current {3})' -f $item.Path, $item.Rule, $item.Base, $item.Current)
}
$errorCount = @($result.Unknown | Where-Object { $_.Severity -eq 'error' }).Count
$warningCount = @($result.Unknown | Where-Object { $_.Severity -eq 'warning' }).Count
if ($result.Unknown.Count -gt 0) {
    Write-Output ''
    foreach ($rule in ($result.Unknown | ForEach-Object { $_.Rule } | Sort-Object -Unique)) {
        Write-Output ('fix ({0}): {1}' -f $rule, $script:Hint[$rule])
    }
    Write-Output ('{0} new error(s), {1} new warning(s), {2} known, {3} stale in {4} tracked file(s). Suppress one line with "# pattern-ok: <rule-id> <reason>", or fix it.' -f
        $errorCount, $warningCount, $result.Known.Count, $result.Stale.Count, $result.Files)
}
$errorIncrease = @($result.BaselineIncrease | Where-Object { $_.Severity -eq 'error' }).Count
if ($errorCount -gt 0 -or $result.Stale.Count -gt 0 -or $errorIncrease -gt 0) { exit 1 }
Write-Output ('Test-ScriptPatterns {0}: {1} tracked file(s) checked, {2} known, {3} new warning(s), no new errors.' -f
    $script:Version, $result.Files, $result.Known.Count, $warningCount)
exit 0
