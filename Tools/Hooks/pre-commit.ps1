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
    Repairs the formatting of each file whose formatting differs, then tells you to git add it.
    On Windows it rewrites the working-tree copy in place under an exclusive lock. On macOS and
    Linux, where that lock is only advisory, it leaves the file unchanged and writes the
    formatted text to <file>.formatted for you to review and move over the file; the sidecar
    keeps the source file mode. Refuses a file whose working copy differs from its staged
    content or changes during the run, a path with a symbolic link, junction or other reparse
    point, a hard-linked file on Windows, where it rewrites in place (or one whose link count
    cannot be read), or a staged blob that changes during the run. Never stages.
#>
[CmdletBinding()]
param ([switch]$Fix)

$ErrorActionPreference = 'Stop'

function Write-HookError { param ([string]$Message) [Console]::Error.WriteLine($Message) }

# Set before the try: under strict mode the finally block reads it on every exit path.
$stagedSettingsFile = $null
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

    Import-PinnedScriptAnalyzer -RepoRoot $root
    # The staged settings, not the working-tree file: the hook checks the commit being made.
    $stagedSettingsFile = Export-StagedSettingsFile -RepoRoot $root
    $settings = Get-HookFormatterSettings -RepoRoot $root -SettingsPath $stagedSettingsFile
    $analyzerSettings = $stagedSettingsFile
    $useAnalyzerSettings = [bool]$stagedSettingsFile

    $problems = New-Object System.Collections.Generic.List[string]
    $unformatted = New-Object System.Collections.Generic.List[string]
    $validatedShas = New-Object 'System.Collections.Generic.Dictionary[string,string]' -ArgumentList ([System.StringComparer]::Ordinal)
    foreach ($file in $files) {
        $sha = Get-IndexEntrySha -Path $file
        if (-not $sha) {
            $problems.Add("  ${file}: no longer staged")
            continue
        }
        # Read the blob by the index entry's id, and keep that id for the -Fix write check.
        $bytes = Get-BlobBytesBySha -Sha $sha
        $validatedShas[$file] = $sha
        $encoding = Get-HookEncodingProblem -Bytes $bytes
        if ($encoding) {
            # Formatting a file with a broken encoding is meaningless, so skip the other checks.
            $problems.Add("  ${file}: encoding: $encoding")
            continue
        }
        $text = ConvertFrom-HookBytes -Bytes $bytes
        # Invoke-Formatter throws on mixed CRLF and LF, which would abort the hook with
        # "hook failed" and hide the other findings. Report it as a normal problem instead.
        # This check runs before the whitespace-only fast path below on purpose, so a file such
        # as "\r\n\n" is still reported as mixed line endings.
        if ($text.Contains("`r`n") -and [regex]::IsMatch($text, '(?<!\r)\n')) {
            $problems.Add("  ${file}: mixed line endings (CRLF and LF)")
            continue
        }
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
            if ($env:OS -ne 'Windows_NT' -and $file.Contains('\')) {
                Write-HookError "pre-commit -Fix: $file has a backslash in its path, which is ambiguous on this platform; rename it before rewriting."
                $refused = $true
                continue
            }
            $validatedSha = $validatedShas[$file]
            $staged = Get-BlobBytesBySha -Sha $validatedSha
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
            # Test seam: lets the tests pause between validation/formatting and the final checks.
            if ($env:TANIUM_HOOK_TEST_BARRIER) {
                [System.IO.File]::WriteAllText("$($env:TANIUM_HOOK_TEST_BARRIER).ready", '')
                $deadline = [DateTime]::UtcNow.AddSeconds(30)
                while (-not (Test-Path -LiteralPath "$($env:TANIUM_HOOK_TEST_BARRIER).go") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 25 }
            }
            # The index entry must still hold the blob that was validated and formatted.
            if ((Get-IndexEntrySha -Path $file) -ne $validatedSha) {
                Write-HookError "pre-commit -Fix: staged content changed for $file; re-run -Fix."
                $refused = $true
                continue
            }
            $encoding = New-Object System.Text.UTF8Encoding -ArgumentList $hasBom
            $fixedBytes = [byte[]]($encoding.GetPreamble() + $encoding.GetBytes($fixed))
            if ($env:OS -ne 'Windows_NT') {
                # On macOS and Linux a FileShare.None lock is advisory, so an editor saving in place
                # between the check and a rewrite could lose its edit. Leave the working file alone
                # and write the formatted text beside it for the user to review and move.
                $currentWork = [System.IO.File]::ReadAllBytes($workPath)
                if (-not [System.Linq.Enumerable]::SequenceEqual([byte[]]$work, [byte[]]$currentWork)) {
                    Write-HookError "pre-commit -Fix: $file changed during -Fix; re-run -Fix."
                    $refused = $true
                    continue
                }
                # A sidecar under a symlinked directory would be written outside the repository:
                # CreateNew guards the file name, not a link in a parent. Refuse as Windows does.
                # Accepted residual risk: a link swapped in after this check and before the
                # CreateNew below (time-of-check/time-of-use) is not caught here.
                if (Test-HookPathReparsePoint -Root $root -Path $workPath) {
                    Write-HookError "pre-commit -Fix: $file is a symbolic link, junction or other reparse point (or sits under one); -Fix will not rewrite it. Fix it by hand, then re-run."
                    $refused = $true
                    continue
                }
                # Test seam: lets the tests stage a new blob just before the sidecar re-check.
                if ($env:TANIUM_HOOK_TEST_SIDECAR_BARRIER) {
                    [System.IO.File]::WriteAllText("$($env:TANIUM_HOOK_TEST_SIDECAR_BARRIER).ready", '')
                    $deadline = [DateTime]::UtcNow.AddSeconds(30)
                    while (-not (Test-Path -LiteralPath "$($env:TANIUM_HOOK_TEST_SIDECAR_BARRIER).go") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 25 }
                }
                # Re-check the index immediately before creating the sidecar, after the working copy
                # and path checks, so a blob staged meanwhile is not paired with stale output.
                if ((Get-IndexEntrySha -Path $file) -ne $validatedSha) {
                    Write-HookError "pre-commit -Fix: staged content changed for $file; re-run -Fix."
                    $refused = $true
                    continue
                }
                # CreateNew refuses any existing path, including a symbolic link, which WriteAllBytes
                # would follow and so truncate whatever it points at (possibly the file itself).
                $outputPath = "$workPath.formatted"
                try {
                    $output = [System.IO.File]::Open($outputPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                }
                catch [System.IO.IOException] {
                    Write-HookError "pre-commit -Fix: $file.formatted already exists; move or delete it, then re-run -Fix."
                    $refused = $true
                    continue
                }
                # The README tells the user to move the sidecar over the original, so keep the
                # source's Unix mode: the default 0644 would silently drop an executable bit. Set it
                # through the open handle, before it is closed: a path-based change after Dispose
                # would follow a symbolic link that another process swapped in for the sidecar.
                $modeError = $null
                try {
                    $output.Write($fixedBytes, 0, $fixedBytes.Length)
                    # Test seam: lets the tests swap the sidecar path for a link before the mode change.
                    if ($env:TANIUM_HOOK_TEST_MODE_BARRIER) {
                        [System.IO.File]::WriteAllText("$($env:TANIUM_HOOK_TEST_MODE_BARRIER).ready", '')
                        $deadline = [DateTime]::UtcNow.AddSeconds(30)
                        while (-not (Test-Path -LiteralPath "$($env:TANIUM_HOOK_TEST_MODE_BARRIER).go") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 25 }
                    }
                    try {
                        $unixModeType = 'System.IO.UnixFileMode' -as [type]
                        if ($unixModeType) {
                            [System.IO.File]::SetUnixFileMode($output.SafeFileHandle, [System.IO.File]::GetUnixFileMode($workPath))
                        }
                        else {
                            # PowerShell 7.2 runs on .NET 6, which has neither UnixFileMode nor a
                            # handle-based mode change; read the mode with stat (GNU form, then the
                            # BSD form macOS uses) and apply it with chmod. Accepted residual risk on
                            # that runtime only: chmod goes by path, so the swap above is not caught.
                            # PowerShell 7.0 and 7.1 send a native command's redirected stderr through
                            # the error stream, so under Stop the GNU probe's usage message on macOS
                            # would throw before the BSD form runs. Probe with Continue.
                            $savedErrorActionPreference = $ErrorActionPreference
                            try {
                                $ErrorActionPreference = 'Continue'
                                $modeText = & stat '-c' '%a' -- $workPath 2>$null
                                if ($LASTEXITCODE -ne 0 -or -not $modeText) { $modeText = & stat '-f' '%Lp' -- $workPath 2>$null }
                            }
                            finally {
                                $ErrorActionPreference = $savedErrorActionPreference
                            }
                            $modeText = [string]@($modeText)[0]
                            if ($LASTEXITCODE -ne 0 -or -not $modeText) { throw "could not read the Unix mode of ${workPath} to preserve it on ${outputPath}" }
                            & chmod -- $modeText $outputPath
                            if ($LASTEXITCODE -ne 0) { throw "chmod $modeText failed on $outputPath" }
                        }
                    }
                    catch {
                        $modeError = $_.Exception.Message
                    }
                }
                finally {
                    $output.Dispose()
                }
                if ($modeError) {
                    # Leave the sidecar rather than delete it by path: a parent directory swapped for a
                    # link after CreateNew would redirect the delete to a file outside the repository.
                    Write-HookError "pre-commit -Fix: ${file}: could not preserve the Unix mode on $file.formatted ($modeError). Delete $file.formatted, then re-run -Fix."
                    $refused = $true
                    continue
                }
                Write-HookError "pre-commit -Fix: wrote the formatted $file to $file.formatted and left $file unchanged (on this platform a rewrite could lose an editor's concurrent save). Review it, move it over $file, then git add $file."
                continue
            }
            # Windows: compare and write through one handle opened with FileShare.None, which denies
            # every other open, so a concurrent save fails instead of being overwritten.
            # Accepted residual risk: a link swapped in after this check and before the open below
            # (time-of-check/time-of-use) is not caught here.
            if (Test-HookPathReparsePoint -Root $root -Path $workPath) {
                Write-HookError "pre-commit -Fix: $file is a symbolic link, junction or other reparse point (or sits under one); -Fix will not rewrite it. Fix it by hand, then re-run."
                $refused = $true
                continue
            }
            $changed = $false
            $indexChanged = $false
            $linkIssue = $false
            $linkError = $null
            $stream = [System.IO.File]::Open($workPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            try {
                # One link is a plain file. A second link may point outside the repository, so
                # rewriting this inode would mutate that file too; an unreadable count blocks too.
                $linkCount = $null
                try { $linkCount = Get-HookFileLinkCount -Handle $stream.SafeFileHandle }
                catch { $linkCount = $null; $linkError = $_.Exception.Message }
                if ($linkCount -ne 1) {
                    $linkIssue = $true
                }
                else {
                    $currentWork = [byte[]]::new($stream.Length)
                    $read = 0
                    while ($read -lt $currentWork.Length) {
                        $n = $stream.Read($currentWork, $read, $currentWork.Length - $read)
                        if ($n -le 0) { break }
                        $read += $n
                    }
                    if ($read -ne $currentWork.Length -or -not [System.Linq.Enumerable]::SequenceEqual([byte[]]$work, [byte[]]$currentWork)) {
                        $changed = $true
                    }
                    else {
                        # Test seam: lets the tests stage a new blob while the exclusive handle is held.
                        if ($env:TANIUM_HOOK_TEST_LOCK_BARRIER) {
                            [System.IO.File]::WriteAllText("$($env:TANIUM_HOOK_TEST_LOCK_BARRIER).ready", '')
                            $deadline = [DateTime]::UtcNow.AddSeconds(30)
                            while (-not (Test-Path -LiteralPath "$($env:TANIUM_HOOK_TEST_LOCK_BARRIER).go") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 25 }
                        }
                        # The index entry must still hold the blob that was validated and formatted:
                        # another process can stage a new blob before this handle is written.
                        if ((Get-IndexEntrySha -Path $file) -ne $validatedSha) {
                            $indexChanged = $true
                        }
                        else {
                            $stream.SetLength(0)
                            $stream.Write($fixedBytes, 0, $fixedBytes.Length)
                            $stream.Flush()
                        }
                    }
                }
            }
            finally {
                $stream.Dispose()
            }
            if ($linkIssue) {
                if ($linkError) {
                    Write-HookError "pre-commit -Fix: ${file}: could not read the link count: $linkError; -Fix will not rewrite it in place, because another link may point outside the repository. Fix the error, then re-run."
                }
                else {
                    Write-HookError "pre-commit -Fix: $file is hard-linked; -Fix will not rewrite it in place, because another link may point outside the repository. Break the link, then re-run."
                }
                $refused = $true
                continue
            }
            if ($indexChanged) {
                Write-HookError "pre-commit -Fix: staged content changed for $file; re-run -Fix."
                $refused = $true
                continue
            }
            if ($changed) {
                Write-HookError "pre-commit -Fix: $file changed during -Fix; re-run -Fix."
                $refused = $true
                continue
            }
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
finally {
    # Best-effort cleanup of the staged settings copy; a leftover temp file must not fail the hook.
    # .NET, not Remove-Item: a top-level cmdlet state change would need ShouldProcess.
    if ($stagedSettingsFile) {
        try { [System.IO.File]::Delete($stagedSettingsFile) }
        catch { Write-HookError "pre-commit: could not delete the temporary settings file ${stagedSettingsFile}: $($_.Exception.Message)" }
    }
}
