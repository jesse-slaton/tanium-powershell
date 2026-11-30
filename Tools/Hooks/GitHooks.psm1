# Shared helpers for the repository git hooks (issue #37). Kept small on purpose: the hook
# scripts next to this file hold the logic, this module only wraps git and the pinned
# PSScriptAnalyzer. Targets PowerShell 7 (the hook runtime), not Windows PowerShell 5.1.

Set-StrictMode -Version Latest

function Get-HookBypassText {
    <# .SYNOPSIS Returns the one-line bypass instruction for a hook ('commit' or 'push'). #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][ValidateSet('commit', 'push')][string]$Hook)
    "Bypass once (your call, never an agent's): git $Hook --no-verify"
}

function Invoke-GitRaw {
    <#
    .SYNOPSIS
        Runs git and returns its stdout as raw bytes (no text decoding, no newline rewriting).

    .DESCRIPTION
        Uses a Process with a raw stdout stream because the call operator decodes native output
        as text in PowerShell 7, which would corrupt a blob read for the encoding check.
        Throws, with git's stderr, on a non-zero exit.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$WorkingDirectory = (Get-Location).ProviderPath
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    foreach ($a in $Arguments) { [void]$psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    $ms = New-Object System.IO.MemoryStream
    $proc.StandardOutput.BaseStream.CopyTo($ms)
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed (exit $($proc.ExitCode)): $($errTask.Result.Trim())"
    }
    , $ms.ToArray()
}

function Get-HookRepoRoot {
    <# .SYNOPSIS Returns the top level of the work tree that contains the current location. #>
    [CmdletBinding()]
    param ()
    $bytes = Invoke-GitRaw -Arguments @('rev-parse', '--show-toplevel')
    [System.Text.Encoding]::UTF8.GetString($bytes).Trim()
}

function Get-StagedPowerShellFile {
    <#
    .SYNOPSIS
        Returns the repo-relative paths of staged (added, copied, modified, renamed) .ps1, .psm1
        and .psd1 files.
    #>
    [CmdletBinding()]
    param ()
    $bytes = Invoke-GitRaw -Arguments @('diff', '--cached', '--name-only', '--diff-filter=ACMRT', '-z')
    $names = [System.Text.Encoding]::UTF8.GetString($bytes) -split "`0" | Where-Object { $_ }
    @($names | Where-Object { $_ -match '\.(ps1|psm1|psd1)$' })
}

function Get-StagedBlobBytes {
    <# .SYNOPSIS Returns the staged (index) bytes of a repo-relative path. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    Invoke-GitRaw -Arguments @('cat-file', 'blob', ":$Path")
}

function Get-PinnedScriptAnalyzerVersion {
    <#
    .SYNOPSIS
        Reads the pinned PSScriptAnalyzer version from the default of the ScriptAnalyzerVersion
        parameter in Tests/Install-TestDependencies.ps1, so the pin lives in one place.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $path = Join-Path $RepoRoot 'Tests/Install-TestDependencies.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    $param = $ast.ParamBlock.Parameters |
        Where-Object { $_.Name.VariablePath.UserPath -eq 'ScriptAnalyzerVersion' }
    $default = if ($param) { $param.DefaultValue }
    if (-not $default -or -not ($default -is [System.Management.Automation.Language.StringConstantExpressionAst])) {
        throw "Cannot read the pinned ScriptAnalyzerVersion default from $path"
    }
    [version]$default.Value
}

function Import-PinnedScriptAnalyzer {
    <#
    .SYNOPSIS
        Imports exactly the pinned PSScriptAnalyzer. Fails loudly when it is missing: a hook
        never touches the network.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $version = Get-PinnedScriptAnalyzerVersion -RepoRoot $RepoRoot
    $available = Get-Module -ListAvailable -Name PSScriptAnalyzer | Where-Object Version -EQ $version
    if (-not $available) {
        throw "PSScriptAnalyzer $version is not installed. Run ./Tests/Install-TestDependencies.ps1 once (needs network), then retry."
    }
    Get-Module -Name PSScriptAnalyzer | Where-Object Version -NE $version | Remove-Module -Force
    Import-Module -Name PSScriptAnalyzer -RequiredVersion $version -Global -ErrorAction Stop
}

function Get-HookFormatterSettings {
    <#
    .SYNOPSIS
        Returns the Invoke-Formatter settings: the repo PSScriptAnalyzerSettings.psd1 path when
        it exists (issue #44 owns it), otherwise an inline table of the four layout rules.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $file = Join-Path $RepoRoot 'PSScriptAnalyzerSettings.psd1'
    if (Test-Path -LiteralPath $file) { return $file }
    @{
        IncludeRules = @('PSPlaceOpenBrace', 'PSPlaceCloseBrace', 'PSUseConsistentWhitespace', 'PSUseConsistentIndentation')
        Rules = @{
            PSPlaceOpenBrace = @{ Enable = $true; OnSameLine = $true; NewLineAfter = $true; IgnoreOneLineBlock = $true }
            PSPlaceCloseBrace = @{ Enable = $true; NewLineAfter = $true; IgnoreOneLineBlock = $true; NoEmptyLineBefore = $false }
            PSUseConsistentWhitespace = @{ Enable = $true; CheckInnerBrace = $true; CheckOpenBrace = $true; CheckOpenParen = $true; CheckOperator = $true; CheckPipe = $true; CheckSeparator = $true }
            PSUseConsistentIndentation = @{ Enable = $true; IndentationSize = 4; Kind = 'space'; PipelineIndentation = 'IncreaseIndentationForFirstPipeline' }
        }
    }
}

function ConvertFrom-HookBytes {
    <# .SYNOPSIS Decodes UTF-8 bytes to text, dropping a leading byte order mark. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
    $text = (New-Object System.Text.UTF8Encoding -ArgumentList $false).GetString($Bytes)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text.Substring(1) } else { $text }
}

Export-ModuleMember -Function Get-HookBypassText, Invoke-GitRaw, Get-HookRepoRoot, Get-StagedPowerShellFile,
Get-StagedBlobBytes, Get-PinnedScriptAnalyzerVersion, Import-PinnedScriptAnalyzer,
Get-HookFormatterSettings, ConvertFrom-HookBytes
