<#
.SYNOPSIS
    Pre-commit hook logic (issue #37): encoding, formatting and analyzer checks on the staged
    PowerShell files. Installed via Tools/Install-GitHooks.ps1.

.DESCRIPTION
    Judges the staged (index) content, not the working tree. The text checks (typos,
    markdownlint-cli2, prose-tooling; see README.md) run first and skip with a notice when their
    tool is absent. Then it exits 0 when no .ps1/.psm1/.psd1 file is staged; only PowerShell
    files need PowerShell 7 and the pinned PSScriptAnalyzer (Tests/Install-TestDependencies.ps1).
    The PowerShell checks never use the network; the grammar client may start (and on first use
    pull) its local LanguageTool container.

.PARAMETER Fix
    Rewrites the working-tree copy of each file whose formatting differs, then tells you to
    git add it. Refuses a file whose working copy differs from its staged content. Never stages.
#>
[CmdletBinding()]
param ([switch]$Fix)

$ErrorActionPreference = 'Stop'

function Write-HookError { param ([string]$Message) [Console]::Error.WriteLine($Message) }

try {
    Import-Module -Name (Join-Path $PSScriptRoot 'GitHooks.psm1') -Force
    $root = Get-HookRepoRoot
    Set-Location -LiteralPath $root

    # Spelling, Markdown and grammar checks run on every commit that stages text, before the
    # PowerShell early exit, so a docs-only commit is checked too. -Fix repairs formatting only.
    $lintBlocked = $false
    if (-not $Fix) { $lintBlocked = [bool](Invoke-StagedLintCheck -RepoRoot $root | Select-Object -Last 1) }

    $files = @(Get-StagedPowerShellFile)
    if ($files.Count -eq 0) {
        if ($lintBlocked) { Write-HookError (Get-HookBypassText -Hook commit); exit 1 }
        exit 0
    }

    $helpers = Join-Path $root 'Tests/TestHelpers.psm1'
    if (-not (Test-Path -LiteralPath $helpers)) { throw "Missing $helpers (owns the encoding rule)." }
    Import-Module -Name $helpers -Force
    Import-PinnedScriptAnalyzer -RepoRoot $root
    $settings = Get-HookFormatterSettings -RepoRoot $root
    $analyzerSettings = Join-Path $root 'PSScriptAnalyzerSettings.psd1'
    $useAnalyzerSettings = Test-Path -LiteralPath $analyzerSettings

    $problems = New-Object System.Collections.Generic.List[string]
    $unformatted = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        $bytes = Get-StagedBlobBytes -Path $file
        $encoding = Get-PowerShellEncodingProblem -Bytes $bytes
        if ($encoding) {
            # Formatting a file with a broken encoding is meaningless, so skip the other checks.
            $problems.Add("  ${file}: encoding: $encoding")
            continue
        }
        $text = ConvertFrom-HookBytes -Bytes $bytes
        # An empty blob, or one holding only a BOM, cannot be passed to Invoke-Formatter or
        # Invoke-ScriptAnalyzer: both reject an empty string at parameter binding.
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        $formatted = Invoke-Formatter -ScriptDefinition $text -Settings $settings
        if (-not [string]::Equals($formatted, $text, [System.StringComparison]::Ordinal)) {
            $problems.Add("  ${file}: formatting differs from Invoke-Formatter")
            $unformatted.Add($file)
        }
        $analyzerArgs = @{ ScriptDefinition = $text }
        if ($useAnalyzerSettings) { $analyzerArgs.Settings = $analyzerSettings } else { $analyzerArgs.Severity = 'Error' }
        foreach ($finding in @(Invoke-ScriptAnalyzer @analyzerArgs)) {
            $problems.Add("  ${file}: $($finding.RuleName) (line $($finding.Line)) $($finding.Message)")
        }
    }

    if ($Fix) {
        # -Fix repairs formatting only. Encoding and analyzer problems, and a file whose working
        # copy differs from the staged one, are left alone, so report them and exit non-zero
        # rather than claiming the tree is ready to commit.
        $unfixable = @($problems | Where-Object { $_ -notmatch 'formatting differs from Invoke-Formatter' })
        $refused = $false
        foreach ($file in $unformatted) {
            $staged = Get-StagedBlobBytes -Path $file
            $workPath = Join-Path $root $file
            if (-not (Test-Path -LiteralPath $workPath -PathType Leaf)) {
                # Staged and then deleted from the working tree: nothing to rewrite.
                Write-HookError "pre-commit -Fix: $file is staged but missing from the working tree; restore or unstage it."
                $refused = $true
                continue
            }
            $work = [System.IO.File]::ReadAllBytes($workPath)
            if (-not [System.Linq.Enumerable]::SequenceEqual([byte[]]$staged, [byte[]]$work)) {
                Write-HookError "pre-commit -Fix: $file has unstaged changes; stage or stash them first."
                $refused = $true
                continue
            }
            $hasBom = $staged.Length -ge 3 -and $staged[0] -eq 0xEF -and $staged[1] -eq 0xBB -and $staged[2] -eq 0xBF
            $fixed = Invoke-Formatter -ScriptDefinition (ConvertFrom-HookBytes -Bytes $staged) -Settings $settings
            [System.IO.File]::WriteAllText((Join-Path $root $file), $fixed, (New-Object System.Text.UTF8Encoding -ArgumentList $hasBom))
            Write-HookError "pre-commit -Fix: reformatted $file (now: git add $file)"
        }
        if ($refused -or $unfixable.Count -gt 0) {
            if ($refused) {
                Write-HookError 'pre-commit -Fix: at least one file was not rewritten; see the messages above.'
            }
            if ($unfixable.Count -gt 0) {
                Write-HookError "pre-commit -Fix: $($unfixable.Count) problem(s) that -Fix cannot repair remain:"
                $unfixable | ForEach-Object { Write-HookError $_ }
            }
            Write-HookError (Get-HookBypassText -Hook commit)
            exit 1
        }
        exit 0
    }

    if ($problems.Count -gt 0) {
        Write-HookError "pre-commit: $($problems.Count) problem(s) in staged PowerShell files"
        $problems | ForEach-Object { Write-HookError $_ }
        if ($unformatted.Count -gt 0) {
            # Only offer -Fix when something is actually reformattable.
            Write-HookError 'Fix formatting:  pwsh -NoProfile -File Tools/Hooks/pre-commit.ps1 -Fix   (then git add the files)'
        }
    }
    if ($problems.Count -gt 0 -or $lintBlocked) {
        Write-HookError (Get-HookBypassText -Hook commit)
        exit 1
    }
    exit 0
}
catch {
    Write-HookError "pre-commit: hook failed: $($_.Exception.Message)"
    Write-HookError (Get-HookBypassText -Hook commit)
    exit 1
}
