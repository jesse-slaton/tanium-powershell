<#
.SYNOPSIS
    Pre-push hook logic (issue #37): runs the same steps as .gates.toml before a push.

.DESCRIPTION
    Runner discovery, in order: $env:TANIUM_GATE_RUNNER, ~/.claude/scripts/gate-runner.py,
    a gate-runner command on PATH. With none found it announces the fallback and runs the
    Pester gate (Tools/Invoke-PesterGate.ps1) plus actionlint when installed. The full Pester
    suite runs, so a push takes seconds to a minute; pre-commit is the fast hook.

    Git passes the remote name and URL as two arguments, and the shim forwards them. They are
    accepted and ignored; the hook does not print them, because a URL can carry credentials. Git
    may also export repository variables (GIT_DIR and others), which override git -C and would send
    the test suite's throwaway-repository commands to the real repository, so every variable listed by
    git rev-parse --local-env-vars is removed before the gate runner or the Pester suite starts.
#>
# No [CmdletBinding()] and no parameters, on purpose: whatever git passes lands in $args unread. With
# common parameters enabled, a remote named -ErrorAction would make PowerShell print the URL.
param ()

$ErrorActionPreference = 'Stop'

function Write-HookError { param ([string]$Message) [Console]::Error.WriteLine($Message) }

# Git feeds the refs being pushed on stdin; this hook does not use them, but drain them so git
# never sees a closed pipe.
if ([Console]::IsInputRedirected) { $null = [Console]::In.ReadToEnd() }

try {
    Import-Module -Name (Join-Path $PSScriptRoot 'GitHooks.psm1') -Force
    $root = Get-HookRepoRoot
    Set-Location -LiteralPath $root

    # Fail closed: if the list cannot be read, running the suite could write to the real repository.
    $envListOutput = & git rev-parse --local-env-vars 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "could not list the repository environment variables (git rev-parse --local-env-vars failed: $envListOutput); refusing to run the gate"
    }
    $localEnvVars = @($envListOutput | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($localEnvVars.Count -eq 0) {
        throw 'git rev-parse --local-env-vars listed nothing; refusing to run the gate'
    }
    # Remove-Item, not SetEnvironmentVariable($name, $null): PowerShell coerces that $null to an empty
    # string, which leaves the variable set (and an empty GIT_DIR still breaks git).
    foreach ($name in $localEnvVars) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }

    $runner = $null
    if ($env:TANIUM_GATE_RUNNER) {
        if (-not (Test-Path -LiteralPath $env:TANIUM_GATE_RUNNER)) {
            throw "TANIUM_GATE_RUNNER is set but not a file: $env:TANIUM_GATE_RUNNER"
        }
        $runner = $env:TANIUM_GATE_RUNNER
    }
    else {
        $home1 = [Environment]::GetFolderPath('UserProfile')
        $candidate = if ($home1) { Join-Path $home1 '.claude/scripts/gate-runner.py' }
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { $runner = $candidate }
        elseif (Get-Command -Name gate-runner -CommandType Application -ErrorAction SilentlyContinue) {
            $runner = (Get-Command -Name gate-runner -CommandType Application | Select-Object -First 1).Source
        }
    }

    $code = 0
    if ($runner) {
        # Pick the first interpreter that actually runs. Get-Command alone is not enough: on
        # Windows the Microsoft Store app-execution alias is a stub that resolves as python3 or
        # python, prints "Python was not found" and exits 9009, which would otherwise leak out as
        # the hook exit code (issue #180). Precedence is unchanged: python3, python, py -3.
        $py = $null
        $pyArgs = @()
        foreach ($cand in @(@{ Name = 'python3'; Args = @() }, @{ Name = 'python'; Args = @() }, @{ Name = 'py'; Args = @('-3') })) {
            # A missing candidate is simply skipped; the loop falls through to the next one.
            if (-not (Get-Command -Name $cand.Name -CommandType Application -ErrorAction SilentlyContinue)) { continue }
            $savedPref = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $null = & $cand.Name @($cand.Args) -c 'import sys' 2>&1
                $works = ($LASTEXITCODE -eq 0)
            }
            catch { $works = $false }
            finally { $ErrorActionPreference = $savedPref }
            if ($works) { $py = $cand.Name; $pyArgs = @($cand.Args); break }
        }
        if ($runner -like '*.py') {
            if (-not $py) { throw 'No Python interpreter (python3, python or py) on PATH to run the gate runner.' }
            & $py @pyArgs $runner
        }
        else {
            & $runner
        }
        $code = $LASTEXITCODE
    }
    else {
        [Console]::Error.WriteLine('pre-push: gate-runner not found; running the Pester suite directly (the .gates.toml actionlint step runs only if actionlint is on PATH).')
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../Invoke-PesterGate.ps1')
        $code = $LASTEXITCODE
        # A repository without workflows has nothing for actionlint to read, and actionlint exits
        # non-zero on a missing directory, so only run it when the directory exists.
        $hasWorkflows = Test-Path -LiteralPath (Join-Path $root '.github/workflows')
        if ($code -eq 0 -and $hasWorkflows -and (Get-Command -Name actionlint -CommandType Application -ErrorAction SilentlyContinue)) {
            & actionlint
            $code = $LASTEXITCODE
        }
    }

    if ($code -ne 0) {
        Write-HookError "pre-push: the gate failed (exit $code)"
        Write-HookError (Get-HookBypassText -Hook push)
    }
    exit $code
}
catch {
    Write-HookError "pre-push: hook failed: $($_.Exception.Message)"
    Write-HookError (Get-HookBypassText -Hook push)
    exit 1
}
