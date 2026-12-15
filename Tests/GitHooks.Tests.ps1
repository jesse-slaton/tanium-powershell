#Requires -Version 5.1
# Tests for the repository git hooks (issue #37). Every test works in a throwaway repository
# under $TestDrive with an isolated global git config, so no hook is ever installed into a real
# repository and the user's own global hooks never run. The hooks are run by a child pwsh.

BeforeDiscovery {
    # A command found on PATH is not a working interpreter: the Windows Store python3.exe alias is
    # a stub that exits 9009 (issue #180). Decide by running each candidate, in the hook's order.
    $script:HasPython = $false
    foreach ($cand in @(@{ Name = 'python3'; Args = @() }, @{ Name = 'python'; Args = @() }, @{ Name = 'py'; Args = @('-3') })) {
        # A missing candidate is simply skipped; the next one is tried.
        if (-not (Get-Command -Name $cand.Name -CommandType Application -ErrorAction SilentlyContinue)) { continue }
        $savedPref = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & $cand.Name @($cand.Args) -c 'import sys' 2>&1
            if ($LASTEXITCODE -eq 0) { $script:HasPython = $true }
        }
        catch { $null = $_ }
        finally { $ErrorActionPreference = $savedPref }
        if ($script:HasPython) { break }
    }
}

BeforeAll {
    $script:SourceRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
    if (-not (Get-Command -Name pwsh -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'pwsh (PowerShell 7) must be on PATH: the git hooks run under it.'
    }
    if (-not (Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'git must be on PATH.'
    }

    # Isolate git: an empty global config and no system config. The real global core.hooksPath
    # (and its credential scan) must not run for the throwaway repositories.
    $script:SavedEnv = @{
        GIT_CONFIG_GLOBAL = $env:GIT_CONFIG_GLOBAL
        GIT_CONFIG_NOSYSTEM = $env:GIT_CONFIG_NOSYSTEM
        TYPOS_BIN = $env:TYPOS_BIN
        MARKDOWNLINT_CLI2_BIN = $env:MARKDOWNLINT_CLI2_BIN
        PROSE_TOOLING_DIR = $env:PROSE_TOOLING_DIR
        PROSE_TOOLING_PYTHON = $env:PROSE_TOOLING_PYTHON
        STUB_PROSE_EXIT = $env:STUB_PROSE_EXIT
        TANIUM_HOOK_NO_PATH_LOOKUP = $env:TANIUM_HOOK_NO_PATH_LOOKUP
        PROSE_LINT_SERVER = $env:PROSE_LINT_SERVER
        HTTP_PROXY = $env:HTTP_PROXY
        TANIUM_HOOK_TEST_BARRIER = $env:TANIUM_HOOK_TEST_BARRIER
        TANIUM_HOOK_TEST_LOCK_BARRIER = $env:TANIUM_HOOK_TEST_LOCK_BARRIER
        TANIUM_HOOK_TEST_SIDECAR_BARRIER = $env:TANIUM_HOOK_TEST_SIDECAR_BARRIER
        TANIUM_HOOK_TEST_MODE_BARRIER = $env:TANIUM_HOOK_TEST_MODE_BARRIER
    }
    $script:GlobalConfig = Join-Path $TestDrive 'global.gitconfig'
    Set-Content -LiteralPath $script:GlobalConfig -Value '' -Encoding ascii
    $env:GIT_CONFIG_GLOBAL = $script:GlobalConfig
    $env:GIT_CONFIG_NOSYSTEM = '1'

    $script:RepoCounter = 0

    # Stand-ins for typos, markdownlint-cli2 and the prose-tooling Python, so the tests run the same
    # on CI runners that have none of them. They are PowerShell scripts: the hook runs them with the
    # call operator, which works for a .ps1 on Windows and macOS alike. The stub typos flags the
    # word 'MISSPELLED' in each file named by --file-list; the stub markdownlint flags a line reading
    # 'BROKEN-MD' in any .md file under the current directory; the stub Python exits with
    # $env:STUB_PROSE_EXIT (default 0) and records its arguments beside itself.
    $script:StubDir = Join-Path $TestDrive 'stubs'
    [void](New-Item -ItemType Directory -Path $script:StubDir)
    [System.IO.File]::WriteAllText((Join-Path $script:StubDir 'typos.ps1'), @'
if ($args -contains '--version') { 'typos-cli 1.53.0'; exit 0 }
if ($env:OS -ne 'Windows_NT') {
    $modeText = & stat -c '%a' . 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $modeText) { $modeText = & stat -f '%Lp' . 2>$null }
    if ($modeText) { [System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-tree-mode.txt'), [string]@($modeText)[0]) }
}
$list = $args[[array]::IndexOf($args, '--file-list') + 1]
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-args.txt'), ($args -join '|'))
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-list.txt'), [System.IO.File]::ReadAllText($list))
$cfg = Join-Path (Get-Location).Path '.typos.toml'
if (Test-Path -LiteralPath $cfg) { [System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-config.txt'), [System.IO.File]::ReadAllText($cfg)) }
$bad = $false
foreach ($f in [System.IO.File]::ReadAllLines($list)) {
    if ($f -eq '-') { '-:1:1: error: stdin is not a path'; exit 2 }
    if ($f -and ([System.IO.File]::ReadAllText((Join-Path (Get-Location).Path $f)) -match 'MISSPELLED')) { "${f}:1:1: error: MISSPELLED flagged"; $bad = $true }
}
if ($bad) { exit 2 }
exit 0
'@)
    [System.IO.File]::WriteAllText((Join-Path $script:StubDir 'markdownlint.ps1'), @'
if ($args -contains '--version') { 'markdownlint-cli2 v0.18.1 (markdownlint v0.38.0)'; exit 0 }
$bad = $false
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'mdl-args.txt'), ($args -join '|'))
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'mdl-config.txt'), [string](Test-Path -LiteralPath '.markdownlint-cli2.jsonc'))
# Honour the glob case-sensitively, as the real tool does: '**/*.md' means a lowercase extension only.
$ext = ($args[0] -replace '^\*\*/\*\.', '')
foreach ($f in (Get-ChildItem -Path . -Recurse -File | Where-Object { $_.Name -cmatch ('\.' + $ext + '$') })) {
    if ((Get-Content -LiteralPath $f.FullName -Raw) -match '(?m)^BROKEN-MD') { ($f.FullName.Substring((Get-Location).Path.Length + 1) -replace '\\', '/') + ':1 MD000/stub broken markdown'; $bad = $true }
}
if ($bad) { exit 1 }
exit 0
'@)
    [System.IO.File]::WriteAllText((Join-Path $script:StubDir 'python.ps1'), @'
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'prose-args.txt'), ($args -join '|'))
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'prose-env.txt'), (('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'NO_PROXY') | ForEach-Object { "$_=" + [System.Environment]::GetEnvironmentVariable($_) }) -join '|')
'prose stub output'
if ($env:STUB_PROSE_EXIT) { exit ([int]$env:STUB_PROSE_EXIT) }
exit 0
'@)
    $script:FakeProse = Join-Path $TestDrive 'prose-tooling'
    [void](New-Item -ItemType Directory -Path (Join-Path $script:FakeProse 'bin'))
    [System.IO.File]::WriteAllText((Join-Path $script:FakeProse 'bin/prose_check.py'), "# stub client`n")

    function script:Use-StubTools {
        # Points the hook at the stubs (all three present). Individual tests then remove one.
        $env:TYPOS_BIN = Join-Path $script:StubDir 'typos.ps1'
        $env:MARKDOWNLINT_CLI2_BIN = Join-Path $script:StubDir 'markdownlint.ps1'
        $env:PROSE_TOOLING_DIR = $script:FakeProse
        $env:PROSE_TOOLING_PYTHON = Join-Path $script:StubDir 'python.ps1'
        $env:STUB_PROSE_EXIT = $null
        $env:PROSE_LINT_SERVER = $null
        foreach ($f in 'prose-args.txt', 'prose-env.txt', 'typos-args.txt', 'typos-list.txt', 'typos-config.txt', 'typos-tree-mode.txt', 'mdl-args.txt', 'mdl-config.txt') {
            if (Test-Path -LiteralPath (Join-Path $script:StubDir $f)) { Remove-Item -LiteralPath (Join-Path $script:StubDir $f) }
        }
    }
    # Default for every test: nothing real is ever reached. All three checks are absent.
    $env:TANIUM_HOOK_NO_PATH_LOOKUP = '1'
    $env:TANIUM_HOOK_TEST_BARRIER = $null
    $env:TANIUM_HOOK_TEST_LOCK_BARRIER = $null
    $env:TANIUM_HOOK_TEST_SIDECAR_BARRIER = $null
    $env:TANIUM_HOOK_TEST_MODE_BARRIER = $null
    $env:TYPOS_BIN = $null
    $env:MARKDOWNLINT_CLI2_BIN = $null
    $env:PROSE_TOOLING_DIR = $null
    $env:PROSE_TOOLING_PYTHON = $null
    # The hook and the clients it starts read these; a value from the developer's shell must not
    # leak in. Saved as name/value pairs (a hashtable would merge HTTP_PROXY with http_proxy on
    # macOS and Linux) and restored in AfterAll.
    $script:SavedAmbient = foreach ($n in 'PROSE_LINT_SERVER', 'PROSE_LINT_BACKEND', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY', 'no_proxy') {
        [pscustomobject]@{ Name = $n; Value = [System.Environment]::GetEnvironmentVariable($n) }
        [System.Environment]::SetEnvironmentVariable($n, $null)
    }

    function script:ConvertTo-CleanText {
        # Windows PowerShell 5.1 turns native stderr into error records when the caller's
        # ErrorActionPreference is Stop (CI sets it), which would fail the test instead of
        # returning the exit code, and any ANSI escape that reaches Pester's XML report breaks
        # the report writer. Both are handled at the boundary: run with Continue, strip escapes.
        param ([object[]]$Lines)
        (($Lines | ForEach-Object { "$_" }) -join "`n") -replace "`e\[[0-9;]*[A-Za-z]", ''
    }

    function script:Invoke-Native {
        # Runs a native command with a local Continue preference so stderr cannot terminate the
        # test, and returns its exit code and cleaned text. -InputText is piped to stdin when given.
        param ([string]$Command, [string[]]$Arguments, [string]$InputText = $null)
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            if ($null -ne $InputText) {
                $out = $InputText | & $Command @Arguments 2>&1
            }
            else {
                $out = & $Command @Arguments 2>&1
            }
            $code = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $saved
        }
        [pscustomobject]@{ Code = $code; Text = (ConvertTo-CleanText $out) }
    }

    function script:Set-Executable {
        # File.SetUnixFileMode arrived in .NET 7; PowerShell 7.2 runs on .NET 6 and needs chmod,
        # as Tools/Install-GitHooks.ps1 does for the hook shims.
        param ([string]$Path)
        $unixModeType = 'System.IO.UnixFileMode' -as [type]
        if ($unixModeType) {
            $mode = [System.Enum]::Parse($unixModeType, 'UserRead, UserWrite, UserExecute')
            [System.IO.File]::SetUnixFileMode($Path, $mode)
        }
        else {
            & chmod '755' $Path
            if ($LASTEXITCODE -ne 0) { throw "chmod 755 failed on $Path" }
        }
    }

    function script:New-HookHardLink {
        # Creates a hard link, or returns $false where the platform or filesystem refuses one.
        # New-Item supports HardLink on Windows and on Unix in PowerShell 7; Windows PowerShell
        # 5.1 falls back to mklink /H, which needs no elevation for a hard link.
        param ([string]$Path, [string]$Target)
        try {
            [void](New-Item -ItemType HardLink -Path $Path -Target $Target -ErrorAction Stop)
            return $true
        }
        catch {
            if ($env:OS -eq 'Windows_NT') {
                $r = Invoke-Native -Command 'cmd' -Arguments @('/c', 'mklink', '/H', $Path, $Target)
                if ($r.Code -eq 0) { return $true }
            }
            return $false
        }
    }

    function script:Get-HookUnixMode {
        # Reads a file's permission bits with stat, which needs no PowerShell 7 API. GNU first
        # (Linux), then the BSD form macOS uses; $null when neither works.
        param ([string]$Path)
        $modeText = & stat '-c' '%a' $Path 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $modeText) { $modeText = & stat '-f' '%Lp' $Path 2>$null }
        if ($LASTEXITCODE -ne 0 -or -not $modeText) { return $null }
        [string]@($modeText)[0]
    }

    function script:New-FakeInterpreter {
        # Writes a stand-in interpreter that exits without running anything. On Windows it is a
        # .cmd, because Get-Command treats it as an application; elsewhere an executable script.
        param ([string]$Name, [int]$ExitCode)
        if ($env:OS -eq 'Windows_NT') {
            [System.IO.File]::WriteAllText((Join-Path $script:FakeBin "$Name.cmd"), "@echo off`r`nexit /b $ExitCode`r`n")
        }
        else {
            $fake = Join-Path $script:FakeBin $Name
            [System.IO.File]::WriteAllText($fake, "#!/bin/sh`nexit $ExitCode`n")
            Set-Executable -Path $fake
        }
    }

    function script:Invoke-Git {
        param ([string]$Repo, [string[]]$GitArgs)
        Invoke-Native -Command 'git' -Arguments (@('-C', $Repo) + $GitArgs)
    }

    function script:New-HookRepo {
        param ([string]$SourceRoot = $script:SourceRoot)
        $script:RepoCounter++
        $repo = Join-Path $TestDrive "repo$($script:RepoCounter)"
        [void](New-Item -ItemType Directory -Path $repo)
        [void](Invoke-Git $repo @('init', '-q'))
        [void](Invoke-Git $repo @('config', 'user.email', 'test@example.invalid'))
        [void](Invoke-Git $repo @('config', 'user.name', 'Hook Test'))
        [void](New-Item -ItemType Directory -Path (Join-Path $repo 'Tests'))
        Copy-Item -LiteralPath (Join-Path $SourceRoot 'Tools') -Destination $repo -Recurse
        # A local npm ci in the source tree must not reach the hook under test: it finds
        # Tools/Lint/node_modules before PATH, so a real markdownlint-cli2 would run.
        $copiedModules = Join-Path $repo 'Tools/Lint/node_modules'
        if (Test-Path -LiteralPath $copiedModules) { Remove-Item -LiteralPath $copiedModules -Recurse -Force }
        foreach ($f in 'TestHelpers.psm1', 'Install-TestDependencies.ps1') {
            Copy-Item -LiteralPath (Join-Path $SourceRoot "Tests/$f") -Destination (Join-Path $repo 'Tests')
        }
        $repo
    }

    function script:Install-Hooks {
        param ([string]$Repo, [string[]]$Extra = @())
        Invoke-Native -Command 'pwsh' -Arguments (@('-NoProfile', '-File', (Join-Path $Repo 'Tools/Install-GitHooks.ps1')) + $Extra)
    }

    function script:Complete-FixOutput {
        # -Fix rewrites in place on Windows; on macOS and Linux it writes <file>.formatted and
        # leaves the file alone. Move that output into place, as the user is told to.
        param ([string]$Repo, [string]$Name)
        if ($env:OS -eq 'Windows_NT') { return }
        $path = Join-Path $Repo $Name
        Move-Item -LiteralPath "$path.formatted" -Destination $path -Force
    }

    function script:Invoke-FixCommand {
        # Runs the printed fix command from the repository top, as a user would.
        param ([string]$Repo)
        Push-Location -LiteralPath $Repo
        try { Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', 'Tools/Hooks/pre-commit.ps1', '-Fix') }
        finally { Pop-Location }
    }

    function script:Start-FixJob {
        # Starts -Fix in the background with the test barrier set, so a test can race the index or
        # working copy between the hook's checks and its write.
        param ([string]$Repo, [string]$Barrier = '', [string]$LockBarrier = '', [string]$SidecarBarrier = '', [string]$ModeBarrier = '')
        Start-Job -ScriptBlock {
            param ($JobRepo, $JobBarrier, $JobLockBarrier, $JobSidecarBarrier, $JobModeBarrier)
            $ErrorActionPreference = 'Continue'
            if ($JobBarrier) { $env:TANIUM_HOOK_TEST_BARRIER = $JobBarrier }
            if ($JobLockBarrier) { $env:TANIUM_HOOK_TEST_LOCK_BARRIER = $JobLockBarrier }
            if ($JobSidecarBarrier) { $env:TANIUM_HOOK_TEST_SIDECAR_BARRIER = $JobSidecarBarrier }
            if ($JobModeBarrier) { $env:TANIUM_HOOK_TEST_MODE_BARRIER = $JobModeBarrier }
            Set-Location -LiteralPath $JobRepo
            $out = & pwsh -NoProfile -File 'Tools/Hooks/pre-commit.ps1' '-Fix' 2>&1
            $code = $LASTEXITCODE
            [pscustomobject]@{ Code = $code; Text = (($out | ForEach-Object { "$_" }) -join "`n") }
        } -ArgumentList @($Repo, $Barrier, $LockBarrier, $SidecarBarrier, $ModeBarrier)
    }

    function script:Wait-HookBarrier {
        param ([string]$Barrier, [object]$Job)
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not (Test-Path -LiteralPath "$Barrier.ready") -and [DateTime]::UtcNow -lt $deadline) {
            if ($Job.State -ne 'Running' -and $Job.State -ne 'NotStarted') { break }
            Start-Sleep -Milliseconds 50
        }
    }

    function script:Write-RepoFile {
        param ([string]$Repo, [string]$Name, [byte[]]$Bytes)
        $path = Join-Path $Repo $Name
        [void](New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force)
        [System.IO.File]::WriteAllBytes($path, $Bytes)
    }

    function script:ConvertTo-Bytes {
        param ([string]$Text, [bool]$Bom = $false)
        $enc = New-Object System.Text.UTF8Encoding -ArgumentList $Bom
        $body = $enc.GetBytes($Text)
        if ($Bom) { [byte[]]@(0xEF, 0xBB, 0xBF) + $body } else { $body }
    }

    $script:BadFormat = "function Get-Thing{`nWrite-Output 1`n}`n"
    $script:GoodFormat = "function Get-Thing {`n    Write-Output 1`n}`n"
}

AfterAll {
    foreach ($e in $script:SavedAmbient) { [System.Environment]::SetEnvironmentVariable($e.Name, $e.Value) }
    foreach ($key in $script:SavedEnv.Keys) {
        if ($null -eq $script:SavedEnv[$key]) { Remove-Item -Path "Env:$key" -ErrorAction SilentlyContinue }
        else { Set-Item -Path "Env:$key" -Value $script:SavedEnv[$key] }
    }
}

Describe 'Install-GitHooks.ps1' {
    It 'installs executable pre-commit and pre-push shims in the git common dir' {
        $repo = New-HookRepo
        $r = Install-Hooks $repo
        $r.Code | Should -Be 0
        foreach ($name in 'pre-commit', 'pre-push') {
            $hook = Join-Path $repo ".git/hooks/$name"
            Test-Path -LiteralPath $hook | Should -BeTrue
            $text = [System.IO.File]::ReadAllText($hook)
            $text | Should -Match 'tanium-powershell hook shim'
            $text | Should -Not -Match "`r"
            $text | Should -Match "Tools/Hooks/$name\.ps1"
            if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
                # sh test -x, not File.GetUnixFileMode: that API arrived in .NET 7 and PowerShell 7.2 runs on .NET 6.
                $check = Invoke-Native -Command 'sh' -Arguments @('-c', 'test -x "$1"', 'sh', $hook)
                $check.Code | Should -Be 0
            }
        }
    }

    It 'is idempotent on a managed shim' {
        $repo = New-HookRepo
        (Install-Hooks $repo).Code | Should -Be 0
        $before = [System.IO.File]::ReadAllText((Join-Path $repo '.git/hooks/pre-commit'))
        (Install-Hooks $repo).Code | Should -Be 0
        [System.IO.File]::ReadAllText((Join-Path $repo '.git/hooks/pre-commit')) | Should -Be $before
    }

    It 'treats an empty existing hook as existing, not as absent' {
        $repo = New-HookRepo
        $hook = Join-Path $repo '.git/hooks/pre-commit'
        [System.IO.File]::WriteAllText($hook, '')
        $r = Install-Hooks $repo
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'already exists'
        [System.IO.File]::ReadAllText($hook) | Should -Be ''
    }

    It 'refuses an unmanaged hook, and -Force backs it up' {
        $repo = New-HookRepo
        $hook = Join-Path $repo '.git/hooks/pre-commit'
        [System.IO.File]::WriteAllText($hook, "#!/bin/sh`nexit 0`n")
        $r = Install-Hooks $repo
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'already exists'
        [System.IO.File]::ReadAllText($hook) | Should -Be "#!/bin/sh`nexit 0`n"
        (Install-Hooks $repo @('-Force')).Code | Should -Be 0
        $backups = @(Get-ChildItem -LiteralPath (Join-Path $repo '.git/hooks') -Filter 'pre-commit.bak-*')
        $backups.Count | Should -Be 1
        [System.IO.File]::ReadAllText($backups[0].FullName) | Should -Be "#!/bin/sh`nexit 0`n"
        [System.IO.File]::ReadAllText($hook) | Should -Match 'tanium-powershell hook shim'
    }

    It '-Force with confirmation declined leaves the original hook untouched' {
        $repo = New-HookRepo
        $hook = Join-Path $repo '.git/hooks/pre-commit'
        [System.IO.File]::WriteAllText($hook, "#!/bin/sh`nexit 0`n")
        $installer = Join-Path $repo 'Tools/Install-GitHooks.ps1'
        # One answer per hook: decline pre-commit, then decline pre-push.
        $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $installer, '-Force', '-Confirm') -InputText "n`nn`n"
        $r.Code | Should -Be 0
        [System.IO.File]::ReadAllText($hook) | Should -Be "#!/bin/sh`nexit 0`n"
        @(Get-ChildItem -LiteralPath (Join-Path $repo '.git/hooks') -Filter 'pre-commit.bak-*').Count | Should -Be 0
        @(Get-ChildItem -LiteralPath (Join-Path $repo '.git/hooks') -Filter 'pre-commit.new-*').Count | Should -Be 0
    }

    It '-Force confirms backup and replacement as one operation' {
        $repo = New-HookRepo
        $hook = Join-Path $repo '.git/hooks/pre-commit'
        [System.IO.File]::WriteAllText($hook, "#!/bin/sh`nexit 0`n")
        $installer = Join-Path $repo 'Tools/Install-GitHooks.ps1'
        # Accept the pre-commit prompt, then answer no to anything else: a nested cmdlet prompt
        # (for the folder, the backup copy or the cleanup) would take one of these and skip the
        # backup. The second expected prompt is the pre-push hook's own, declined here.
        $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $installer, '-Force', '-Confirm') -InputText ("y`n" + ("n`n" * 6))
        $r.Code | Should -Be 0
        # Windows does not write the prompt to redirected output; there the outcome checks
        # below catch an extra prompt, because it would take one of the answers meant for a hook.
        if ($env:OS -ne 'Windows_NT') {
            ([regex]::Matches($r.Text, 'Are you sure you want to perform this action\?')).Count | Should -Be 2
        }
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-push') | Should -BeFalse
        [System.IO.File]::ReadAllText($hook) | Should -Match 'tanium-powershell hook shim'
        $backups = @(Get-ChildItem -LiteralPath (Join-Path $repo '.git/hooks') -Filter 'pre-commit.bak-*')
        $backups.Count | Should -Be 1
        [System.IO.File]::ReadAllText($backups[0].FullName) | Should -Be "#!/bin/sh`nexit 0`n"
    }

    It 'skips with a notice in a checkout that predates the hook script' {
        $repo = New-HookRepo
        (Install-Hooks $repo).Code | Should -Be 0
        Remove-Item -LiteralPath (Join-Path $repo 'Tools/Hooks/pre-commit.ps1')
        Write-RepoFile $repo 'a.txt' (ConvertTo-Bytes "plain`n")
        [void](Invoke-Git $repo @('add', 'a.txt'))
        $r = Invoke-Git $repo @('commit', '-q', '-m', 'old checkout')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'predates the hook'
    }

    It 'installs when native command errors are errors and core.hooksPath is unset' {
        $repo = New-HookRepo
        $installer = Join-Path $repo 'Tools/Install-GitHooks.ps1'
        $escaped = $installer.Replace("'", "''")
        $command = "`$PSNativeCommandUseErrorActionPreference = `$true; & '$escaped'"
        $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-Command', $command)
        $r.Code | Should -Be 0
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-commit') | Should -BeTrue
    }

    It '-Uninstall -Confirm asks once per managed shim' {
        $repo = New-HookRepo
        (Install-Hooks $repo).Code | Should -Be 0
        $installer = Join-Path $repo 'Tools/Install-GitHooks.ps1'
        $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $installer, '-Uninstall', '-Confirm') -InputText ("y`ny`n" + ("n`n" * 4))
        $r.Code | Should -Be 0
        # Windows does not write the prompt to redirected output; there the outcome checks
        # below catch an extra prompt, because it would take one of the answers meant for a hook.
        if ($env:OS -ne 'Windows_NT') {
            ([regex]::Matches($r.Text, 'Are you sure you want to perform this action\?')).Count | Should -Be 2
        }
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-commit') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-push') | Should -BeFalse
    }

    It '-Uninstall removes only managed shims' {
        $repo = New-HookRepo
        (Install-Hooks $repo).Code | Should -Be 0
        [System.IO.File]::WriteAllText((Join-Path $repo '.git/hooks/pre-push'), "#!/bin/sh`nexit 0`n")
        (Install-Hooks $repo @('-Uninstall')).Code | Should -Be 0
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-commit') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-push') | Should -BeTrue
    }

    It '-WhatIf writes nothing' {
        $repo = New-HookRepo
        (Install-Hooks $repo @('-WhatIf')).Code | Should -Be 0
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-commit') | Should -BeFalse
    }

    It 'installs into the common dir when run from a linked worktree checkout' {
        $repo = New-HookRepo
        [void](Invoke-Git $repo @('add', '-A'))
        (Invoke-Git $repo @('commit', '-q', '-m', 'seed')).Code | Should -Be 0
        $wt = Join-Path $TestDrive 'linked-wt'
        (Invoke-Git $repo @('worktree', 'add', '-q', $wt, '-b', 'wt-branch')).Code | Should -Be 0
        (Install-Hooks $wt).Code | Should -Be 0
        Test-Path -LiteralPath (Join-Path $repo '.git/hooks/pre-commit') | Should -BeTrue
    }

    It 'never writes git config (static check of every git config call)' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:SourceRoot 'Tools/Install-GitHooks.ps1'), [ref]$tokens, [ref]$errors)
        $calls = $ast.FindAll({
                param ($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and
                $n.GetCommandName() -eq 'git' -and
                ($n.CommandElements.Extent.Text -contains 'config')
            }, $true)
        @($calls).Count | Should -BeGreaterThan 0
        foreach ($call in $calls) { $call.Extent.Text | Should -Match '--get\b' }
    }

    Context 'core.hooksPath is left untouched' {
        It 'is unchanged when no hooksPath is set' {
            $repo = New-HookRepo
            $before = (Invoke-Git $repo @('config', '--show-origin', '--get-all', 'core.hooksPath')).Text
            $beforeLocal = (Invoke-Git $repo @('config', '--local', '--list')).Text
            (Install-Hooks $repo).Code | Should -Be 0
            (Invoke-Git $repo @('config', '--show-origin', '--get-all', 'core.hooksPath')).Text | Should -Be $before
            (Invoke-Git $repo @('config', '--local', '--list')).Text | Should -Be $beforeLocal
            (Invoke-Git $repo @('config', '--local', '--get', 'core.hooksPath')).Code | Should -Not -Be 0
        }

        It 'is unchanged with a global hooksPath, and the repo hook still runs through its chain' {
            $repo = New-HookRepo
            $globalHooks = Join-Path $TestDrive 'global-hooks'
            [void](New-Item -ItemType Directory -Path $globalHooks)
            $stub = Join-Path $globalHooks 'pre-commit'
            [System.IO.File]::WriteAllText($stub, "#!/bin/sh`nh=`"`$(git rev-parse --git-common-dir)/hooks/pre-commit`"`n[ -x `"`$h`" ] && exec `"`$h`" `"`$@`"`nexit 0`n")
            if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
                Set-Executable -Path $stub
            }
            $hooksPathValue = $globalHooks -replace '\\', '/'
            Set-Content -LiteralPath $script:GlobalConfig -Value "[core]`n`thooksPath = $hooksPathValue" -Encoding ascii
            try {
                $before = (Invoke-Git $repo @('config', '--show-origin', '--get-all', 'core.hooksPath')).Text
                $before | Should -Match 'global-hooks'
                $beforeLocal = (Invoke-Git $repo @('config', '--local', '--list')).Text
                $r = Install-Hooks $repo
                $r.Code | Should -Be 0
                $r.Text | Should -Match 'core\.hooksPath is set'
                $r.Text | Should -Match 'git configuration is unchanged'
                (Invoke-Git $repo @('config', '--show-origin', '--get-all', 'core.hooksPath')).Text | Should -Be $before
                (Invoke-Git $repo @('config', '--local', '--list')).Text | Should -Be $beforeLocal

                Write-RepoFile $repo 'bad.ps1' (ConvertTo-Bytes $script:BadFormat)
                [void](Invoke-Git $repo @('add', 'bad.ps1'))
                (Invoke-Git $repo @('commit', '-q', '-m', 'bad')).Code | Should -Not -Be 0
            }
            finally {
                Set-Content -LiteralPath $script:GlobalConfig -Value '' -Encoding ascii
            }
        }
    }
}

Describe 'pre-commit hook' {
    BeforeEach {
        $script:Repo = New-HookRepo
        (Install-Hooks $script:Repo).Code | Should -Be 0
    }

    It 'refuses a misformatted staged file, prints the fix and bypass lines once, and passes after the fix' {
        Write-RepoFile $script:Repo 'Sensors/Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Sensors/Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'add foo')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Sensors/Foo\.ps1: formatting differs'
        ([regex]::Matches($r.Text, 'pre-commit\.ps1 -Fix')).Count | Should -Be 1
        ([regex]::Matches($r.Text, 'git commit --no-verify')).Count | Should -Be 1

        $fix = Invoke-FixCommand $script:Repo
        $LASTEXITCODE | Should -Be 0
        $fooPath = Join-Path $script:Repo 'Sensors/Foo.ps1'
        if ($env:OS -eq 'Windows_NT') {
            ($fix -join "`n") | Should -Match 'reformatted Sensors/Foo\.ps1'
        }
        else {
            ($fix -join "`n") | Should -Match 'wrote the formatted Sensors/Foo\.ps1 to Sensors/Foo\.ps1\.formatted'
            [System.IO.File]::ReadAllText($fooPath) | Should -Be $script:BadFormat
            [System.IO.File]::ReadAllText("$fooPath.formatted") | Should -Be $script:GoodFormat
        }
        Complete-FixOutput -Repo $script:Repo -Name 'Sensors/Foo.ps1'
        [System.IO.File]::ReadAllText($fooPath) | Should -Be $script:GoodFormat
        [void](Invoke-Git $script:Repo @('add', 'Sensors/Foo.ps1'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'add foo')).Code | Should -Be 0
    }

    It 'accepts an empty staged PowerShell file' {
        Write-RepoFile $script:Repo 'Empty.ps1' ([byte[]]@())
        [void](Invoke-Git $script:Repo @('add', 'Empty.ps1'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'empty file')).Code | Should -Be 0
    }

    It '-Fix exits 1 when a staged file is missing from the working tree' {
        Write-RepoFile $script:Repo 'Gone.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Gone.ps1'))
        Remove-Item -LiteralPath (Join-Path $script:Repo 'Gone.ps1')
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'missing from the working tree'
    }

    It 'passes a clean staged file' {
        Write-RepoFile $script:Repo 'Sensors/Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Sensors/Foo.ps1'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'add foo')).Code | Should -Be 0
    }

    It 'keeps a trailing space in the checkout path' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'a Windows path cannot end in a space'; return }
        $repo = New-HookRepo
        $spaced = "$repo "
        Move-Item -LiteralPath $repo -Destination $spaced
        (Install-Hooks $spaced).Code | Should -Be 0
        Write-RepoFile $spaced 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $spaced @('add', 'Foo.ps1'))
        (Invoke-Git $spaced @('commit', '-q', '-m', 'spaced')).Code | Should -Be 0
    }

    It 'skips symlinks and submodules named like PowerShell files' {
        Write-RepoFile $script:Repo 'clean.ps1' (ConvertTo-Bytes $script:GoodFormat)
        # Invalid UTF-8: the encoding check would refuse this blob if it read it.
        $badPath = Join-Path $script:Repo 'badblob.bin'
        [System.IO.File]::WriteAllBytes($badPath, [byte[]]@(0xC3, 0x28))
        $badSha = (Invoke-Git $script:Repo @('hash-object', '-w', 'badblob.bin')).Text.Trim()
        Remove-Item -LiteralPath $badPath
        $subSha = (Invoke-Git $script:Repo @('hash-object', '-w', 'clean.ps1')).Text.Trim()
        $addLink = Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "120000,$badSha,link.ps1")
        $addLink.Code | Should -Be 0
        $addSub = Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "160000,$subSha,vendor.ps1")
        $addSub.Code | Should -Be 0
        [void](Invoke-Git $script:Repo @('add', 'clean.ps1'))
        $modes = (Invoke-Git $script:Repo @('ls-files', '--stage', '--', 'link.ps1', 'vendor.ps1', 'clean.ps1')).Text
        $modes | Should -Match '(?m)^120000 [0-9a-f]+ 0\tlink\.ps1'
        $modes | Should -Match '(?m)^160000 [0-9a-f]+ 0\tvendor\.ps1'
        $modes | Should -Match '(?m)^100644 [0-9a-f]+ 0\tclean\.ps1'
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'modes')).Code | Should -Be 0
    }

    It 'passes without checking when only non-PowerShell files are staged' {
        Write-RepoFile $script:Repo 'notes.md' (ConvertTo-Bytes "# notes`n")
        [void](Invoke-Git $script:Repo @('add', 'notes.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'notes')).Code | Should -Be 0
    }

    It 'reports mixed line endings as a finding instead of failing the hook' {
        $mixed = "function Get-Thing {`r`n    Write-Output 1`n}`r`n"
        Write-RepoFile $script:Repo 'Mixed.ps1' (ConvertTo-Bytes $mixed)
        [void](Invoke-Git $script:Repo @('add', 'Mixed.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'mixed')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Mixed\.ps1: mixed line endings'
        $r.Text | Should -Not -Match 'hook failed'
    }

    It 'reports mixed line endings in a whitespace-only file' {
        Write-RepoFile $script:Repo 'Blank.ps1' (ConvertTo-Bytes "`r`n`n")
        [void](Invoke-Git $script:Repo @('add', 'Blank.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'blank')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Blank\.ps1: mixed line endings \(CRLF and LF\)'
    }

    It 'refuses a staged UTF-16LE file with the encoding helper reason' {
        $bytes = [byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes($script:GoodFormat)
        Write-RepoFile $script:Repo 'u16.ps1' $bytes
        [void](Invoke-Git $script:Repo @('add', 'u16.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'u16')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'u16\.ps1: encoding: UTF-16LE byte order mark'
    }

    It 'refuses BOM-less non-ASCII UTF-8 and accepts the same text with a BOM' {
        $text = "function Get-Thing {`n    Write-Output 'caf$([char]0xE9)'`n}`n"
        Write-RepoFile $script:Repo 'nobom.ps1' (ConvertTo-Bytes $text $false)
        [void](Invoke-Git $script:Repo @('add', 'nobom.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'nobom')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'nobom\.ps1: encoding: non-ASCII UTF-8 text without a byte order mark'

        Write-RepoFile $script:Repo 'nobom.ps1' (ConvertTo-Bytes $text $true)
        [void](Invoke-Git $script:Repo @('add', 'nobom.ps1'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'bom')).Code | Should -Be 0
    }

    It 'judges the staged content, not the working tree' {
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'staged is clean')).Code | Should -Be 0
    }

    It '-Fix refuses a file whose working copy differs from the staged one' {
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes ($script:BadFormat + "# more`n"))
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'unstaged changes'
        $fix.Text | Should -Match 'git commit --no-verify'
        [System.IO.File]::ReadAllText((Join-Path $script:Repo 'Foo.ps1')) | Should -Be ($script:BadFormat + "# more`n")
    }

    It '-Fix stops when the staged blob changes during the run' {
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $barrier = Join-Path $TestDrive ('barrier-' + [guid]::NewGuid().ToString('N'))
        $job = Start-FixJob -Repo $script:Repo -Barrier $barrier
        $result = $null
        try {
            Wait-HookBarrier -Barrier $barrier -Job $job
            Test-Path -LiteralPath "$barrier.ready" | Should -BeTrue
            $newFormat = "function Get-Other{`nWrite-Output 2`n}`n"
            Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $newFormat)
            [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
            [System.IO.File]::WriteAllText("$barrier.go", '')
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $result = Receive-Job -Job $job
        }
        finally {
            if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'staged content changed'
        $result.Text | Should -Match 're-run'
        [System.IO.File]::ReadAllText((Join-Path $script:Repo 'Foo.ps1')) | Should -Be $newFormat
    }

    It '-Fix does not write a sidecar when the staged blob changes before the sidecar is created on macOS and Linux' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows rewrites the file in place and writes no .formatted file'; return }
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $barrier = Join-Path $TestDrive ('sidecar-barrier-' + [guid]::NewGuid().ToString('N'))
        $job = Start-FixJob -Repo $script:Repo -SidecarBarrier $barrier
        $result = $null
        try {
            Wait-HookBarrier -Barrier $barrier -Job $job
            Test-Path -LiteralPath "$barrier.ready" | Should -BeTrue
            $newFormat = "function Get-Other{`nWrite-Output 2`n}`n"
            Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $newFormat)
            [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
            [System.IO.File]::WriteAllText("$barrier.go", '')
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $result = Receive-Job -Job $job
        }
        finally {
            if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'staged content changed'
        $result.Text | Should -Match 're-run'
        Test-Path -LiteralPath (Join-Path $script:Repo 'Foo.ps1.formatted') | Should -BeFalse
        [System.IO.File]::ReadAllText((Join-Path $script:Repo 'Foo.ps1')) | Should -Be $newFormat
    }

    It '-Fix does not rewrite a Windows file when the staged blob changes after the lock is taken' {
        if ($env:OS -ne 'Windows_NT') { Set-ItResult -Skipped -Because 'only Windows -Fix rewrites the working file in place'; return }
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $barrier = Join-Path $TestDrive ('lock-barrier-' + [guid]::NewGuid().ToString('N'))
        $job = Start-FixJob -Repo $script:Repo -LockBarrier $barrier
        $result = $null
        try {
            Wait-HookBarrier -Barrier $barrier -Job $job
            Test-Path -LiteralPath "$barrier.ready" | Should -BeTrue
            $newFormat = "function Get-Other{`nWrite-Output 2`n}`n"
            $newBlob = Join-Path $TestDrive ('blob-' + [guid]::NewGuid().ToString('N') + '.txt')
            [System.IO.File]::WriteAllBytes($newBlob, (ConvertTo-Bytes $newFormat))
            $newSha = (Invoke-Git $script:Repo @('hash-object', '-w', $newBlob)).Text.Trim()
            (Invoke-Git $script:Repo @('update-index', '--cacheinfo', "100644,$newSha,Foo.ps1")).Code | Should -Be 0
            [System.IO.File]::WriteAllText("$barrier.go", '')
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $result = Receive-Job -Job $job
        }
        finally {
            if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'staged content changed'
        $result.Text | Should -Match 're-run'
        [System.IO.File]::ReadAllText((Join-Path $script:Repo 'Foo.ps1')) | Should -Be $script:BadFormat
    }

    It '-Fix does not overwrite a working-copy edit saved during the run' {
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $barrier = Join-Path $TestDrive ('barrier-' + [guid]::NewGuid().ToString('N'))
        $job = Start-FixJob -Repo $script:Repo -Barrier $barrier
        $result = $null
        $edited = "# concurrent edit`n"
        try {
            Wait-HookBarrier -Barrier $barrier -Job $job
            Test-Path -LiteralPath "$barrier.ready" | Should -BeTrue
            Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $edited)
            [System.IO.File]::WriteAllText("$barrier.go", '')
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $result = Receive-Job -Job $job
        }
        finally {
            if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'Foo\.ps1'
        $result.Text | Should -Match 'changed during -Fix'
        $result.Text | Should -Match 're-run'
        [System.IO.File]::ReadAllText((Join-Path $script:Repo 'Foo.ps1')) | Should -Be $edited
        Test-Path -LiteralPath (Join-Path $script:Repo 'Foo.ps1.formatted') | Should -BeFalse
    }

    It '-Fix refuses an existing .formatted path, even a link to the file, on macOS and Linux' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows rewrites the file in place and writes no .formatted file'; return }
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $path = Join-Path $script:Repo 'Foo.ps1'
        # A link named Foo.ps1.formatted that points at Foo.ps1: following it would truncate the file.
        [void](New-Item -ItemType SymbolicLink -Path "$path.formatted" -Target $path)
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'Foo\.ps1\.formatted already exists'
        [System.IO.File]::ReadAllText($path) | Should -Be $script:BadFormat
    }

    It '-Fix refuses a working-tree path under a symbolic link on macOS and Linux' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows rewrites the file in place and writes no .formatted file'; return }
        Write-RepoFile $script:Repo 'link/Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'link/Foo.ps1'))
        # Replace the staged regular file's directory with a link to a directory outside the
        # repository: $workPath.formatted would then be created out there.
        $outside = Join-Path $TestDrive ('outside-dir-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $outside)
        [System.IO.File]::WriteAllBytes((Join-Path $outside 'Foo.ps1'), (ConvertTo-Bytes $script:BadFormat))
        $link = Join-Path $script:Repo 'link'
        Remove-Item -LiteralPath $link -Recurse -Force
        try { [void](New-Item -ItemType SymbolicLink -Path $link -Target $outside) }
        catch { Set-ItResult -Skipped -Because "symbolic links cannot be created on this platform: $($_.Exception.Message)"; return }
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'Foo\.ps1 is a symbolic link, junction or other reparse point \(or sits under one\); -Fix will not rewrite it\.'
        Test-Path -LiteralPath (Join-Path $outside 'Foo.ps1.formatted') | Should -BeFalse
        [System.IO.File]::ReadAllText((Join-Path $outside 'Foo.ps1')) | Should -Be $script:BadFormat
    }

    It '-Fix keeps the Unix executable bit on the .formatted sidecar' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows rewrites the file in place and writes no .formatted file'; return }
        Write-RepoFile $script:Repo 'Run.ps1' (ConvertTo-Bytes $script:BadFormat)
        $path = Join-Path $script:Repo 'Run.ps1'
        & chmod '755' $path
        $LASTEXITCODE | Should -Be 0
        [void](Invoke-Git $script:Repo @('add', 'Run.ps1'))
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 0 -Because $fix.Text
        Test-Path -LiteralPath "$path.formatted" | Should -BeTrue
        Get-HookUnixMode -Path "$path.formatted" | Should -Be '755'
    }

    It '-Fix leaves the sidecar and refuses the file, instead of deleting it by path, when the source mode cannot be read' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows rewrites the file in place and writes no .formatted file'; return }
        Write-RepoFile $script:Repo 'Run.ps1' (ConvertTo-Bytes $script:BadFormat)
        $path = Join-Path $script:Repo 'Run.ps1'
        [void](Invoke-Git $script:Repo @('add', 'Run.ps1'))
        $barrier = Join-Path $TestDrive ('mode-barrier-' + [guid]::NewGuid().ToString('N'))
        $job = Start-FixJob -Repo $script:Repo -ModeBarrier $barrier
        $result = $null
        try {
            Wait-HookBarrier -Barrier $barrier -Job $job
            Remove-Item -LiteralPath $path
            [System.IO.File]::WriteAllText("$barrier.go", '')
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $result = Receive-Job -Job $job
        }
        finally {
            if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
        $result.Code | Should -Be 1 -Because $result.Text
        $result.Text | Should -Match 'could not preserve the Unix mode on Run\.ps1\.formatted'
        $result.Text | Should -Match 'Delete Run\.ps1\.formatted, then re-run -Fix\.'
        Test-Path -LiteralPath "$path.formatted" | Should -BeTrue
    }

    It '-Fix sets the sidecar mode through its handle, so a link swapped in for the sidecar is not followed' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows rewrites the file in place and writes no .formatted file'; return }
        if (-not ('System.IO.UnixFileMode' -as [type])) { Set-ItResult -Skipped -Because 'this runtime has no handle-based mode change'; return }
        Write-RepoFile $script:Repo 'Run.ps1' (ConvertTo-Bytes $script:BadFormat)
        $path = Join-Path $script:Repo 'Run.ps1'
        & chmod '755' $path
        $LASTEXITCODE | Should -Be 0
        [void](Invoke-Git $script:Repo @('add', 'Run.ps1'))
        $outside = Join-Path $TestDrive ('outside-' + [guid]::NewGuid().ToString('N') + '.txt')
        [System.IO.File]::WriteAllText($outside, 'outside')
        & chmod '600' $outside
        $LASTEXITCODE | Should -Be 0
        $barrier = Join-Path $TestDrive ('mode-barrier-' + [guid]::NewGuid().ToString('N'))
        $job = Start-FixJob -Repo $script:Repo -ModeBarrier $barrier
        $result = $null
        try {
            Wait-HookBarrier -Barrier $barrier -Job $job
            Test-Path -LiteralPath "$barrier.ready" | Should -BeTrue
            # Replace the sidecar path with a link to a file outside the repository.
            Remove-Item -LiteralPath "$path.formatted"
            [void](New-Item -ItemType SymbolicLink -Path "$path.formatted" -Target $outside)
            [System.IO.File]::WriteAllText("$barrier.go", '')
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $result = Receive-Job -Job $job
        }
        finally {
            if ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') { Stop-Job -Job $job }
            Remove-Job -Job $job -Force
        }
        $result.Code | Should -Be 0 -Because $result.Text
        Get-HookUnixMode -Path $outside | Should -Be '600'
    }

    It '-Fix refuses a working-tree path that is a symbolic link on Windows' {
        if ($env:OS -ne 'Windows_NT') { Set-ItResult -Skipped -Because 'only Windows -Fix rewrites the working file in place'; return }
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $outside = Join-Path $TestDrive ('outside-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllBytes($outside, (ConvertTo-Bytes $script:BadFormat))
        $path = Join-Path $script:Repo 'Foo.ps1'
        Remove-Item -LiteralPath $path
        try { [void](New-Item -ItemType SymbolicLink -Path $path -Target $outside) }
        catch { Set-ItResult -Skipped -Because "symbolic links cannot be created on this platform: $($_.Exception.Message)"; return }
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'Foo\.ps1 is a symbolic link, junction or other reparse point \(or sits under one\); -Fix will not rewrite it\. Fix it by hand, then re-run\.'
        [System.IO.File]::ReadAllBytes($outside) | Should -Be (ConvertTo-Bytes $script:BadFormat)
    }

    It '-Fix refuses a hard-linked working file on Windows' {
        if ($env:OS -ne 'Windows_NT') { Set-ItResult -Skipped -Because 'the Unix -Fix path writes a sidecar and never rewrites the original file'; return }
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $outside = Join-Path $TestDrive ('outside-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllBytes($outside, (ConvertTo-Bytes $script:BadFormat))
        $path = Join-Path $script:Repo 'Foo.ps1'
        Remove-Item -LiteralPath $path
        if (-not (New-HookHardLink -Path $path -Target $outside)) {
            Set-ItResult -Skipped -Because 'hard links cannot be created on this platform or filesystem'; return
        }
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'hard-linked'
        [System.IO.File]::ReadAllBytes($outside) | Should -Be (ConvertTo-Bytes $script:BadFormat)
    }

    It '-Fix refuses a staged PowerShell path containing a backslash on Unix' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'a backslash is a path separator on Windows'; return }
        $name = 'Bad\File.ps1'
        $path = [System.IO.Path]::Combine($script:Repo, $name)
        [System.IO.File]::WriteAllBytes($path, (ConvertTo-Bytes $script:BadFormat))
        $add = Invoke-Git $script:Repo @('add', '--', $name)
        $add.Code | Should -Be 0
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'backslash'
        [System.IO.File]::ReadAllText($path) | Should -Be $script:BadFormat
    }

    It '-Fix exits 1 when a problem it cannot repair remains' {
        # A BOM-less non-ASCII file is an encoding problem: -Fix rewrites formatting only.
        $bytes = ConvertTo-Bytes "function Get-Thing {`n    Write-Output 'caf$([char]0x00E9)'`n}`n"
        Write-RepoFile $script:Repo 'Foo.ps1' $bytes
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 1
        $fix.Text | Should -Match 'cannot repair'
        $fix.Text | Should -Match 'encoding'
    }

    It 'fails loudly when the pinned analyzer version cannot be found' {
        $deps = Join-Path $script:Repo 'Tests/Install-TestDependencies.ps1'
        $text = [System.IO.File]::ReadAllText($deps) -replace "\[version\]\`$ScriptAnalyzerVersion = '[0-9.]+'", "[version]`$ScriptAnalyzerVersion = '0.0.1'"
        [System.IO.File]::WriteAllText($deps, $text)
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'PSScriptAnalyzer 0\.0\.1 is not installed'
    }
}

Describe 'pre-commit reads its configuration from the index' {
    BeforeEach {
        $script:Repo = New-HookRepo
        (Install-Hooks $script:Repo).Code | Should -Be 0
    }

    It 'uses the staged analyzer pin, not an unstaged edit' {
        # Track the file (committed, so it is not itself a staged change to check), then edit it.
        [void](Invoke-Git $script:Repo @('add', 'Tests/Install-TestDependencies.ps1'))
        (Invoke-Git $script:Repo @('commit', '-q', '--no-verify', '-m', 'deps')).Code | Should -Be 0
        $deps = Join-Path $script:Repo 'Tests/Install-TestDependencies.ps1'
        $text = [System.IO.File]::ReadAllText($deps) -replace "\[version\]\`$ScriptAnalyzerVersion = '[0-9.]+'", "[version]`$ScriptAnalyzerVersion = '0.0.1'"
        [System.IO.File]::WriteAllText($deps, $text)
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Not -Match '0\.0\.1'
    }

    It 'treats a tracked analyzer pin file staged for deletion as missing' {
        [void](Invoke-Git $script:Repo @('add', 'Tests/Install-TestDependencies.ps1'))
        (Invoke-Git $script:Repo @('commit', '-q', '--no-verify', '-m', 'deps')).Code | Should -Be 0
        # Staged for deletion, with the working copy kept: the commit has no pin file.
        (Invoke-Git $script:Repo @('rm', '-q', '--cached', 'Tests/Install-TestDependencies.ps1')).Code | Should -Be 0
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Install-TestDependencies\.ps1 is missing'
    }

    It 'uses the staged analyzer settings, not an unstaged edit' {
        $settings = Join-Path $script:Repo 'PSScriptAnalyzerSettings.psd1'
        [System.IO.File]::WriteAllText($settings, "@{ Severity = @('Error') }`n")
        [void](Invoke-Git $script:Repo @('add', 'PSScriptAnalyzerSettings.psd1'))
        (Invoke-Git $script:Repo @('commit', '-q', '--no-verify', '-m', 'settings')).Code | Should -Be 0
        # An unstaged edit that is not even valid data must not be read.
        [System.IO.File]::WriteAllText($settings, "@{ this is not data`n")
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $before = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter 'tanium-hook-*.psd1').Count
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $r.Code | Should -Be 0 -Because $r.Text
        @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Filter 'tanium-hook-*.psd1').Count | Should -Be $before
    }

    It 'uses the staged tool pins, not an unstaged edit' {
        $pins = Join-Path $script:Repo '.lint-tools.toml'
        [System.IO.File]::WriteAllText($pins, "typos = `"1.53.0`"`n")
        [void](Invoke-Git $script:Repo @('add', '.lint-tools.toml'))
        [System.IO.File]::WriteAllText($pins, "typos = `"9.9.9`"`n")
        # The stub typos reports 1.53.0: the staged pin matches it, the unstaged one would not.
        Use-StubTools
        try {
            $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'pins')
        }
        finally {
            $env:TYPOS_BIN = $null
            $env:MARKDOWNLINT_CLI2_BIN = $null
            $env:PROSE_TOOLING_DIR = $null
            $env:PROSE_TOOLING_PYTHON = $null
        }
        $r.Code | Should -Be 0 -Because $r.Text
        Test-Path -LiteralPath (Join-Path $script:StubDir 'typos-args.txt') | Should -BeTrue
        $r.Text | Should -Not -Match 'pins 9\.9\.9'
    }

    It 'rejects a staged symbolic-link configuration entry, naming the file' {
        Write-RepoFile $script:Repo 'target.txt' (ConvertTo-Bytes "link target`n")
        $sha = (Invoke-Git $script:Repo @('hash-object', '-w', 'target.txt')).Text.Trim()
        Remove-Item -LiteralPath (Join-Path $script:Repo 'target.txt')
        [void](Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "120000,$sha,PSScriptAnalyzerSettings.psd1"))
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'link config')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'PSScriptAnalyzerSettings\.psd1'
        $r.Text | Should -Match 'symbolic link'
        $r.Text | Should -Match 'not a regular file'
    }

    It 'rejects a staged submodule configuration entry, naming the file' {
        Write-RepoFile $script:Repo 'seed.ps1' (ConvertTo-Bytes $script:GoodFormat)
        $sha = (Invoke-Git $script:Repo @('hash-object', '-w', 'seed.ps1')).Text.Trim()
        [void](Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "160000,$sha,PSScriptAnalyzerSettings.psd1"))
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'submodule config')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'PSScriptAnalyzerSettings\.psd1'
        $r.Text | Should -Match 'submodule'
        $r.Text | Should -Match 'not a regular file'
    }
}

Describe 'pre-commit encoding check does not depend on the test helpers' {
    BeforeEach {
        $script:Repo = New-HookRepo
        (Install-Hooks $script:Repo).Code | Should -Be 0
        # Track the helper (committed, so it is not itself a new staged file), as in the real repo.
        [void](Invoke-Git $script:Repo @('add', 'Tests/TestHelpers.psm1'))
        (Invoke-Git $script:Repo @('commit', '-q', '--no-verify', '-m', 'helpers')).Code | Should -Be 0
        $script:Utf16 = [byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes($script:GoodFormat)
    }

    It 'ignores a staged change to Get-PowerShellEncodingProblem' {
        # The staged helper (also the working copy) now passes every file with a sentinel reason.
        $helper = Join-Path -Path $script:Repo -ChildPath 'Tests/TestHelpers.psm1'
        $line = "    if (`$Bytes.Length -ge 2 -and `$Bytes[0] -eq 0xFF -and `$Bytes[1] -eq 0xFE) { return 'UTF-16LE byte order mark' }"
        $text = [System.IO.File]::ReadAllText($helper)
        $text.Contains($line) | Should -BeTrue
        # Keep the helper's existing line endings: a Windows checkout with core.autocrlf=true
        # has CRLF, and inserting LF would make the staged file mixed and obscure the test.
        $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
        [System.IO.File]::WriteAllText($helper, $text.Replace($line, "    return 'HELPER-SENTINEL'$newline$line"))
        [void](Invoke-Git $script:Repo @('add', 'Tests/TestHelpers.psm1'))
        Write-RepoFile -Repo $script:Repo -Name 'u16.ps1' -Bytes $script:Utf16
        [void](Invoke-Git $script:Repo @('add', 'u16.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'u16\.ps1: encoding: UTF-16LE byte order mark'
        $r.Text | Should -Not -Match 'HELPER-SENTINEL'
    }

    It 'checks the same way when the helper is staged for deletion, kept or removed in the working tree' {
        (Invoke-Git $script:Repo @('rm', '-q', '--cached', 'Tests/TestHelpers.psm1')).Code | Should -Be 0
        Write-RepoFile -Repo $script:Repo -Name 'u16.ps1' -Bytes $script:Utf16
        Write-RepoFile -Repo $script:Repo -Name 'Foo.ps1' -Bytes (ConvertTo-Bytes $script:GoodFormat)
        [void](Invoke-Git $script:Repo @('add', 'u16.ps1', 'Foo.ps1'))
        $kept = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $kept.Code | Should -Not -Be 0
        $kept.Text | Should -Match 'u16\.ps1: encoding: UTF-16LE byte order mark'

        Remove-Item -LiteralPath (Join-Path -Path $script:Repo -ChildPath 'Tests/TestHelpers.psm1')
        $removed = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $removed.Code | Should -Not -Be 0
        $removed.Text | Should -Match 'u16\.ps1: encoding: UTF-16LE byte order mark'
        $removed.Text | Should -Not -Match 'TestHelpers'

        # With the bad file unstaged, the rest of the commit passes without the helper.
        (Invoke-Git $script:Repo @('rm', '-q', '--cached', 'u16.ps1')).Code | Should -Be 0
        $clean = Invoke-Git $script:Repo @('commit', '-q', '-m', 'x')
        $clean.Code | Should -Be 0 -Because $clean.Text
    }
}

Describe 'Get-HookEncodingProblem matches Get-PowerShellEncodingProblem' {
    # The hook keeps its own copy of the encoding rule so it never loads test code; this keeps the
    # two copies from drifting apart.
    BeforeAll {
        Import-Module -Name (Join-Path -Path $script:SourceRoot -ChildPath 'Tools/Hooks/GitHooks.psm1') -Force
        Import-Module -Name (Join-Path -Path $script:SourceRoot -ChildPath 'Tests/TestHelpers.psm1') -Force
    }

    It 'agrees on <Case>' -TestCases @(
        @{ Case = 'an empty file'; Hex = '' }
        @{ Case = 'pure ASCII with tab, CR, LF and FF'; Hex = '57 72 69 74 65 09 0D 0A 0C' }
        @{ Case = 'only a UTF-8 BOM'; Hex = 'EF BB BF' }
        @{ Case = 'ASCII with a UTF-8 BOM'; Hex = 'EF BB BF 41 0A' }
        @{ Case = 'non-ASCII UTF-8 without a BOM'; Hex = '63 61 66 C3 A9 0A' }
        @{ Case = 'non-ASCII UTF-8 with a BOM'; Hex = 'EF BB BF 63 61 66 C3 A9 0A' }
        @{ Case = 'a four-byte UTF-8 character'; Hex = 'F0 9F 98 80' }
        @{ Case = 'U+00A0, just past the C1 range'; Hex = '41 C2 A0 42' }
        @{ Case = 'UTF-16LE with a BOM'; Hex = 'FF FE 41 00' }
        @{ Case = 'UTF-16BE with a BOM'; Hex = 'FE FF 00 41' }
        @{ Case = 'a lone 0xFF byte'; Hex = 'FF' }
        @{ Case = 'BOM-less UTF-16LE text'; Hex = '70 00 61 00 72 00' }
        @{ Case = 'a truncated multi-byte sequence'; Hex = '41 C3' }
        @{ Case = 'an invalid continuation byte'; Hex = '41 C3 28' }
        @{ Case = 'an overlong encoding'; Hex = 'C0 AF' }
        @{ Case = 'an encoded surrogate'; Hex = 'ED A0 80' }
        @{ Case = 'a NUL byte'; Hex = '41 00 42' }
        @{ Case = 'a vertical tab'; Hex = '41 0B 42' }
        @{ Case = 'a DEL byte'; Hex = '41 7F 42' }
        @{ Case = 'the C1 control U+0085'; Hex = 'EF BB BF 41 C2 85 42' }
        @{ Case = 'the C1 control U+009F'; Hex = '41 C2 9F' }
    ) {
        $bytes = [byte[]]@(if ($Hex) { $Hex -split ' ' | ForEach-Object { [System.Convert]::ToByte($_, 16) } })
        $expected = Get-PowerShellEncodingProblem -Bytes $bytes
        $actual = Get-HookEncodingProblem -Bytes $bytes
        $actual | Should -BeExactly $expected
    }
}

Describe 'pre-commit spelling, Markdown and grammar checks' {
    BeforeEach {
        $script:Repo = New-HookRepo
        (Install-Hooks $script:Repo).Code | Should -Be 0
        Use-StubTools
    }
    AfterEach {
        # Back to "nothing is installed" so a later Describe never reaches a stub.
        $env:TYPOS_BIN = $null
        $env:MARKDOWNLINT_CLI2_BIN = $null
        $env:PROSE_TOOLING_DIR = $null
        $env:PROSE_TOOLING_PYTHON = $null
        $env:STUB_PROSE_EXIT = $null
        $env:PROSE_LINT_SERVER = $null
        $env:HTTP_PROXY = $null
    }

    It 'runs all three checks on a docs-only commit and passes a clean one' {
        Write-RepoFile $script:Repo 'docs/guide.md' (ConvertTo-Bytes "# Guide`n`nA clean paragraph.`n")
        [void](Invoke-Git $script:Repo @('add', 'docs/guide.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'docs')).Code | Should -Be 0
        # The grammar stub ran and was given the staged Markdown path.
        $argsFile = Join-Path $script:StubDir 'prose-args.txt'
        Test-Path -LiteralPath $argsFile | Should -BeTrue
        [System.IO.File]::ReadAllText($argsFile) | Should -Match 'prose_check\.py\|--lang\|en-US\|--server\|http://localhost:8081\|--\|docs/guide\.md$'
    }

    It 'blocks a misspelling in a docs-only commit and names the real repository path' {
        Write-RepoFile $script:Repo 'docs/guide.md' (ConvertTo-Bytes "# Guide`n`nPlease MISSPELLED it.`n")
        [void](Invoke-Git $script:Repo @('add', 'docs/guide.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'docs')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'typos found spelling problems'
        $r.Text | Should -Match 'docs/guide\.md:1:1'
        $r.Text | Should -Match 'Bypass once'
    }

    It 'checks staged text that is not Markdown or PowerShell' {
        Write-RepoFile $script:Repo 'notes/todo.txt' (ConvertTo-Bytes "MISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', 'notes/todo.txt'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'txt')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'notes/todo\.txt:1:1'
    }

    It 'blocks a misspelling that rides along with a PowerShell file' {
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes "# MISSPELLED`n$($script:GoodFormat)")
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'ps')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Foo\.ps1:1:1'
    }

    It 'blocks broken Markdown' {
        Write-RepoFile $script:Repo 'docs/guide.md' (ConvertTo-Bytes "# Guide`n`nBROKEN-MD`n")
        [void](Invoke-Git $script:Repo @('add', 'docs/guide.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'docs')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'markdownlint-cli2 found structure problems'
        $r.Text | Should -Match 'docs/guide\.md:1'
    }

    It 'judges the staged content, not the working copy' {
        # Clean staged, misspelled working copy: passes.
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nMISSPELLED`nBROKEN-MD`n")
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'staged is clean')).Code | Should -Be 0

        # Misspelled staged, repaired working copy: blocks.
        Write-RepoFile $script:Repo 'b.md' (ConvertTo-Bytes "# B`n`nMISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', 'b.md'))
        Write-RepoFile $script:Repo 'b.md' (ConvertTo-Bytes "# B`n`nclean`n")
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'staged is bad')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'b\.md:1:1'
    }

    It 'handles a path with spaces and non-ASCII characters' {
        $name = "my docs/caf$([char]0xE9) notes.md"
        Write-RepoFile $script:Repo $name (ConvertTo-Bytes "# Notes`n`nMISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', $name))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'unicode path')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match ([regex]::Escape($name) + ':1:1')
    }

    It 'passes a root file named - as ./-, not stdin' {
        Write-RepoFile $script:Repo '-' (ConvertTo-Bytes "# Clean`n")
        [void](Invoke-Git $script:Repo @('add', '--', '-'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'dash file')
        $r.Code | Should -Be 0
        $list = [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'typos-list.txt'))
        $list | Should -Match '(?m)^\./-$'
    }

    It 'blocks BOM-less UTF-16 Markdown as an unsupported encoding' {
        $bytes = [System.Text.Encoding]::Unicode.GetBytes("# U`n`nclean`n")
        Write-RepoFile $script:Repo 'bomless16.md' $bytes
        [void](Invoke-Git $script:Repo @('add', 'bomless16.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'bomless utf16')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'bomless16\.md'
        $r.Text | Should -Match 'unsupported encoding'
    }

    It 'blocks a staged path containing a backslash on Unix' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'a backslash is a path separator on Windows'; return }
        $name = 'docs\guide.md'
        [System.IO.File]::WriteAllBytes([System.IO.Path]::Combine($script:Repo, $name), (ConvertTo-Bytes "# G`n`nclean`n"))
        (Invoke-Git $script:Repo @('add', '--', $name)).Code | Should -Be 0
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'backslash')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'backslash'
        $r.Text | Should -Match ([regex]::Escape($name))
    }

    It 'exports staged content into an owner-only temporary directory' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows restricts the per-user temp directory with ACLs'; return }
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'mode')).Code | Should -Be 0
        $modeFile = Join-Path $script:StubDir 'typos-tree-mode.txt'
        Test-Path -LiteralPath $modeFile | Should -BeTrue
        [System.IO.File]::ReadAllText($modeFile).Trim() | Should -Be '700'
    }

    It 'skips a missing typos with a visible notice and does not fail' {
        $env:TYPOS_BIN = $null
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nMISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'no typos')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'typos not found; its check is skipped here'
    }

    It 'skips a missing markdownlint-cli2 with a visible notice and does not fail' {
        $env:MARKDOWNLINT_CLI2_BIN = $null
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nBROKEN-MD`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'no mdl')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'markdownlint-cli2 not found; its check is skipped here'
    }

    It 'never reaches a markdownlint-cli2 that npm installed in the source checkout' {
        # A source tree under $TestDrive stands in for a checkout where `npm ci --prefix Tools/Lint`
        # ran, so nothing is written to the real worktree. Its fake tool records any call.
        $source = Join-Path -Path $TestDrive -ChildPath "npm-source$($script:RepoCounter)"
        [void](New-Item -ItemType Directory -Path (Join-Path -Path $source -ChildPath 'Tests') -Force)
        Copy-Item -LiteralPath (Join-Path -Path $script:SourceRoot -ChildPath 'Tools') -Destination $source -Recurse
        foreach ($f in 'TestHelpers.psm1', 'Install-TestDependencies.ps1') {
            Copy-Item -LiteralPath (Join-Path -Path $script:SourceRoot -ChildPath "Tests/$f") -Destination (Join-Path -Path $source -ChildPath 'Tests')
        }
        $bin = Join-Path -Path $source -ChildPath 'Tools/Lint/node_modules/.bin'
        [void](New-Item -ItemType Directory -Path $bin -Force)
        $marker = Join-Path -Path $TestDrive -ChildPath "npm-tool-used$($script:RepoCounter).txt"
        $unixTool = Join-Path -Path $bin -ChildPath 'markdownlint-cli2'
        [System.IO.File]::WriteAllText($unixTool, "#!/bin/sh`necho used > '$marker'`necho 'markdownlint-cli2 v0.24.2'`nexit 1`n")
        if ($env:OS -ne 'Windows_NT') { Set-Executable -Path $unixTool }
        [System.IO.File]::WriteAllText((Join-Path -Path $bin -ChildPath 'markdownlint-cli2.cmd'), "@echo used> `"$marker`"`r`n@echo markdownlint-cli2 v0.24.2`r`n@exit /b 1`r`n")

        $repo = New-HookRepo -SourceRoot $source
        Test-Path -LiteralPath (Join-Path -Path $repo -ChildPath 'Tools/Lint/node_modules') | Should -BeFalse
        (Install-Hooks $repo).Code | Should -Be 0
        $env:MARKDOWNLINT_CLI2_BIN = $null
        Write-RepoFile -Repo $repo -Name 'a.md' -Bytes (ConvertTo-Bytes "# A`n`nBROKEN-MD`n")
        [void](Invoke-Git $repo @('add', 'a.md'))
        $r = Invoke-Git $repo @('commit', '-q', '-m', 'no mdl')
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'markdownlint-cli2 not found; its check is skipped here'
        Test-Path -LiteralPath $marker | Should -BeFalse
    }

    It 'prints a notice when a local tool differs from the pinned version' {
        [System.IO.File]::WriteAllText((Join-Path $script:Repo '.lint-tools.toml'), "typos = `"9.9.9`"`nmarkdownlint-cli2 = `"0.18.1`"`n")
        [void](Invoke-Git $script:Repo @('add', '.lint-tools.toml'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'pin')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'typos 1\.53\.0 is installed but .lint-tools.toml pins 9\.9\.9'
    }

    It 'skips the grammar check with a notice when prose-tooling is not installed' {
        $env:PROSE_TOOLING_DIR = $null
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'no prose')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'prose-tooling not found'
    }

    It 'blocks when the grammar check exits 1' {
        $env:STUB_PROSE_EXIT = '1'
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'grammar')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'prose stub output'
        $r.Text | Should -Match 'prose-lint blocked the commit'
    }

    It 'blocks with the start command when the grammar server is unreachable (exit 2)' {
        $env:STUB_PROSE_EXIT = '2'
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'grammar')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'could not be reached or started'
        $r.Text | Should -Match 'prose-lint-server\.sh'
    }

    It 'passes and prints the advisories when the grammar check exits 0' {
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'advisory')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'prose stub output'
    }

    It 'refuses a non-local PROSE_LINT_SERVER instead of sending content off the machine' {
        $saved = $env:PROSE_LINT_SERVER
        $env:PROSE_LINT_SERVER = 'http://lt.example.invalid:8081'
        try {
            Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
            [void](Invoke-Git $script:Repo @('add', 'a.md'))
            $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'remote server')
            $r.Code | Should -Not -Be 0
            $r.Text | Should -Match 'not a local server'
            Test-Path -LiteralPath (Join-Path $script:StubDir 'prose-args.txt') | Should -BeFalse
        }
        finally {
            $env:PROSE_LINT_SERVER = $saved
        }
    }

    It 'clears proxy variables for the grammar client only and exempts loopback' {
        $env:HTTP_PROXY = 'http://127.0.0.1:9'
        $savedHttps = $env:HTTPS_PROXY
        $env:HTTPS_PROXY = 'http://127.0.0.1:9'
        try {
            Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
            [void](Invoke-Git $script:Repo @('add', 'a.md'))
            (Invoke-Git $script:Repo @('commit', '-q', '-m', 'proxy')).Code | Should -Be 0
            $seen = [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'prose-env.txt'))
            # Case-sensitive: the lowercase http_proxy is a different variable on macOS and Linux.
            $seen | Should -MatchExactly '^HTTP_PROXY=\|HTTPS_PROXY=\|ALL_PROXY=\|http_proxy=\|NO_PROXY=localhost'
            $seen | Should -Match 'NO_PROXY=localhost,127\.0\.0\.1,::1'
        }
        finally { $env:HTTP_PROXY = $null; $env:HTTPS_PROXY = $savedHttps }
    }

    It 'refuses an unparsable PROSE_LINT_SERVER' {
        $env:PROSE_LINT_SERVER = 'not a url'
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'bad url')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'not a valid http\(s\) URL'
    }

    It 'blocks when a TYPOS_BIN or MARKDOWNLINT_CLI2_BIN override names a missing file' {
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $env:TYPOS_BIN = Join-Path $TestDrive 'no-such-typos'
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'bad override')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'typos cannot run: TYPOS_BIN is set'
        Use-StubTools
        $env:MARKDOWNLINT_CLI2_BIN = Join-Path $TestDrive 'no-such-markdownlint'
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'bad override')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'markdownlint-cli2 cannot run: MARKDOWNLINT_CLI2_BIN is set'
    }

    It 'reads a staged blob by id, so a name that looks like a revision is checked' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'a colon is not allowed in a Windows file name'; return }
        Write-RepoFile $script:Repo '0:x.md' (ConvertTo-Bytes "# X`n`nMISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', '0:x.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'odd name')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match '0:x\.md:1:1'
    }

    It 'spell-checks UTF-16 text that has a byte order mark' {
        $bytes = [byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes("# U`n`nMISSPELLED`n")
        Write-RepoFile $script:Repo 'u16.md' $bytes
        [void](Invoke-Git $script:Repo @('add', 'u16.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'utf16')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'u16\.md:1:1'
    }

    It 'checks a symlink that was replaced by a regular file, with core.symlinks off' {
        # Git for Windows defaults to core.symlinks=false, where `git add` would keep mode 120000
        # over a regular file. Stage the replacement explicitly so the type change is real everywhere.
        [void](Invoke-Git $script:Repo @('config', 'core.symlinks', 'false'))
        Write-RepoFile $script:Repo 'target.txt' (ConvertTo-Bytes "somewhere`n")
        $sha = (Invoke-Git $script:Repo @('hash-object', '-w', 'target.txt')).Text.Trim()
        Remove-Item -LiteralPath (Join-Path $script:Repo 'target.txt')
        [void](Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "120000,$sha,link.md"))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'symlink')).Code | Should -Be 0
        Write-RepoFile $script:Repo 'link.md' (ConvertTo-Bytes "# L`n`nMISSPELLED`n")
        $new = (Invoke-Git $script:Repo @('hash-object', '-w', 'link.md')).Text.Trim()
        [void](Invoke-Git $script:Repo @('update-index', '--cacheinfo', "100644,$new,link.md"))
        (Invoke-Git $script:Repo @('diff', '--cached', '--raw')).Text | Should -Match '120000 100644 .* T\s+link\.md'
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'now a file')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'link\.md:1:1'
    }

    It 'skips symlinks, submodules and binary files, and passes --force-exclude' {
        Write-RepoFile $script:Repo 'real.md' (ConvertTo-Bytes "# R`n`nclean`n")
        Write-RepoFile $script:Repo 'blob.txt' (ConvertTo-Bytes "MISSPELLED`n")
        $sha = (Invoke-Git $script:Repo @('hash-object', '-w', 'blob.txt')).Text.Trim()
        Remove-Item -LiteralPath (Join-Path $script:Repo 'blob.txt')
        $addLink = Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "120000,$sha,sym.md")
        $addLink.Code | Should -Be 0
        $addSub = Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "160000,$sha,sub")
        $addSub.Code | Should -Be 0
        $modes = (Invoke-Git $script:Repo @('ls-files', '--stage', '--', 'sym.md', 'sub')).Text
        $modes | Should -Match '(?m)^120000 [0-9a-f]+ 0\tsym\.md'
        $modes | Should -Match '(?m)^160000 [0-9a-f]+ 0\tsub'
        Write-RepoFile $script:Repo 'bin.dat' ([byte[]]@(0, 1, 2) + [System.Text.Encoding]::ASCII.GetBytes('MISSPELLED'))
        [void](Invoke-Git $script:Repo @('add', 'real.md', 'bin.dat'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'skips')
        $r.Code | Should -Be 0
        $list = [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'typos-list.txt'))
        $list | Should -Match 'real\.md'
        $list | Should -Not -Match 'sym\.md'
        $list | Should -Not -Match 'bin\.dat'
        $list | Should -Not -Match 'sub'
        [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'typos-args.txt')) | Should -Match '--force-exclude'
    }

    It 'takes the configuration from the index, not the working tree' {
        # The config is tracked from an earlier commit; only its working copy changes.
        Write-RepoFile $script:Repo '.typos.toml' (ConvertTo-Bytes "# COMMITTED-CONFIG`n")
        [void](Invoke-Git $script:Repo @('add', '.typos.toml'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'config')).Code | Should -Be 0
        Write-RepoFile $script:Repo '.typos.toml' (ConvertTo-Bytes "# WORKING-CONFIG`n")
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'doc')).Code | Should -Be 0
        $seen = [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'typos-config.txt'))
        $seen | Should -Match 'COMMITTED-CONFIG'
        $seen | Should -Not -Match 'WORKING-CONFIG'
    }

    It 'leaves a deleted config out of the staged state instead of using the working copy' {
        Write-RepoFile $script:Repo '.typos.toml' (ConvertTo-Bytes "# COMMITTED-CONFIG`n")
        [void](Invoke-Git $script:Repo @('add', '.typos.toml'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'config')).Code | Should -Be 0
        [void](Invoke-Git $script:Repo @('rm', '-q', '--cached', '.typos.toml'))
        Remove-Item -LiteralPath (Join-Path $script:StubDir 'typos-config.txt')
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'delete config')).Code | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Repo '.typos.toml') | Should -BeTrue
        $args = [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'typos-args.txt'))
        $args | Should -Match '--isolated'
        $args | Should -Not -Match '--config'
        Test-Path -LiteralPath (Join-Path $script:StubDir 'typos-config.txt') | Should -BeFalse
    }

    It 'runs markdownlint without a config that is deleted in the index' {
        Write-RepoFile $script:Repo '.markdownlint-cli2.jsonc' (ConvertTo-Bytes "{}`n")
        [void](Invoke-Git $script:Repo @('add', '.markdownlint-cli2.jsonc'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'config')).Code | Should -Be 0
        [void](Invoke-Git $script:Repo @('rm', '-q', '--cached', '.markdownlint-cli2.jsonc'))
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'delete config')).Code | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Repo '.markdownlint-cli2.jsonc') | Should -BeTrue
        [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'mdl-config.txt')) | Should -Be 'False'
    }

    It 'blocks a staged path that contains a newline, naming it escaped' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'a newline is not allowed in a Windows file name'; return }
        $name = "bad`nname.md"
        Write-RepoFile $script:Repo $name (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', $name))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'newline name')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'bad\\nname\.md'
        $r.Text | Should -Match 'contains a newline'
    }

    It 'blocks when PROSE_TOOLING_PYTHON is set but is not a file' {
        $env:PROSE_TOOLING_PYTHON = Join-Path $TestDrive 'no-such-python'
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'bad python')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'PROSE_TOOLING_PYTHON is set to'
    }

    It 'blocks when PROSE_TOOLING_DIR is set but has no bin/prose_check.py' {
        $env:PROSE_TOOLING_DIR = Join-Path $TestDrive 'no-such-prose-tooling'
        $env:PROSE_TOOLING_PYTHON = $null
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'bad dir')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'PROSE_TOOLING_DIR is set to .* no bin/prose_check\.py'
    }

    It 'lints Markdown files whatever the case of the extension' {
        foreach ($n in 'one.MD', 'two.Md', 'three.md') {
            Write-RepoFile $script:Repo $n (ConvertTo-Bytes "# T`n`nBROKEN-MD`n")
        }
        [void](Invoke-Git $script:Repo @('add', 'one.MD', 'two.Md', 'three.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'case')
        $r.Code | Should -Not -Be 0
        foreach ($n in 'one.MD', 'two.Md', 'three.md') { $r.Text | Should -Match ([regex]::Escape($n) + ':1') }
        [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'mdl-args.txt')) | Should -Be '**/*.[mM][dD]'
    }

    It 'passes the validated server to the grammar client, default and explicit' {
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'default server')).Code | Should -Be 0
        [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'prose-args.txt')) | Should -Match '\|--server\|http://localhost:8081\|--\|'
        $env:PROSE_LINT_SERVER = 'http://127.0.0.1:9999'
        Write-RepoFile $script:Repo 'b.md' (ConvertTo-Bytes "# B`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'b.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'explicit server')).Code | Should -Be 0
        [System.IO.File]::ReadAllText((Join-Path $script:StubDir 'prose-args.txt')) | Should -Match '\|--server\|http://127\.0\.0\.1:9999\|--\|'
    }

    It 'resolves a relative tool override against the repository root before running it' {
        $rel = Join-Path 'tools-here' 'typos.ps1'
        Write-RepoFile $script:Repo $rel ([System.IO.File]::ReadAllBytes((Join-Path $script:StubDir 'typos.ps1')))
        $env:TYPOS_BIN = $rel
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nMISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        $r = Invoke-Git $script:Repo @('commit', '-q', '-m', 'relative')
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'a\.md:1:1'
    }

    It 'still runs the hook tests when PROSE_LINT_SERVER in the caller is remote' {
        # The file-level reset must clear it; the stubbed commit below would be refused otherwise.
        $env:PROSE_LINT_SERVER = 'http://example.invalid'
        Use-StubTools
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "# A`n`nclean`n")
        [void](Invoke-Git $script:Repo @('add', 'a.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'ok')).Code | Should -Be 0
    }

    It '-Fix never runs the text checks and never stages' {
        Write-RepoFile $script:Repo 'Foo.ps1' (ConvertTo-Bytes $script:BadFormat)
        Write-RepoFile $script:Repo 'a.md' (ConvertTo-Bytes "MISSPELLED`n")
        [void](Invoke-Git $script:Repo @('add', 'Foo.ps1', 'a.md'))
        $before = (Invoke-Git $script:Repo @('diff', '--cached', '--name-status')).Text
        $beforeBlobs = (Invoke-Git $script:Repo @('ls-files', '--stage', '--', 'Foo.ps1', 'a.md')).Text
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 0
        $fix.Text | Should -Not -Match 'typos'
        (Invoke-Git $script:Repo @('diff', '--cached', '--name-status')).Text | Should -Be $before
        (Invoke-Git $script:Repo @('ls-files', '--stage', '--', 'Foo.ps1', 'a.md')).Text | Should -Be $beforeBlobs
    }
}

Describe 'Find-HookTool' {
    BeforeAll {
        Import-Module -Name (Join-Path $script:SourceRoot 'Tools/Hooks/GitHooks.psm1') -Force
    }

    It 'prefers a project-local install over PATH and ignores a missing one' {
        $local = Join-Path $TestDrive 'node_modules/.bin/markdownlint-cli2'
        [void](New-Item -ItemType Directory -Path (Split-Path -Path $local -Parent) -Force)
        [System.IO.File]::WriteAllText($local, "stub`n")
        $missing = Join-Path $TestDrive 'absent/markdownlint-cli2'
        $saved = $env:TANIUM_TEST_UNSET_TOOL_VAR
        try {
            $env:TANIUM_TEST_UNSET_TOOL_VAR = $null
            $found = Find-HookTool -Name 'markdownlint-cli2' -EnvVar 'TANIUM_TEST_UNSET_TOOL_VAR' -LocalPath @($missing, $local)
            $found.Bad | Should -BeNullOrEmpty
            $found.Path | Should -Be (Resolve-Path -LiteralPath $local).ProviderPath
        }
        finally {
            $env:TANIUM_TEST_UNSET_TOOL_VAR = $saved
        }
    }
}

Describe 'Get-HookRepoRoot' {
    BeforeAll {
        Import-Module -Name (Join-Path $script:SourceRoot 'Tools/Hooks/GitHooks.psm1') -Force
    }
    # An earlier Describe may already have removed the module; that is not a failure.
    AfterAll { Remove-Module -Name GitHooks -Force -ErrorAction SilentlyContinue }

    It 'removes exactly one line terminator, keeping the path own trailing carriage returns' {
        # Git appends one CRLF on Windows and one LF on Unix. TrimEnd([char[]]"`r`n") removed
        # every trailing CR and LF, including characters that belong to the path, so only one
        # terminator may go: CRLF on Windows, LF elsewhere.
        Mock -ModuleName GitHooks Invoke-GitRaw { , [System.Text.Encoding]::UTF8.GetBytes("/work/runner`r`r`n") }
        $expected = if ($env:OS -eq 'Windows_NT') { "/work/runner`r" } else { "/work/runner`r`r" }
        & (Get-Module GitHooks) { Get-HookRepoRoot } | Should -Be $expected
    }

    It 'keeps a trailing carriage return in a path on non-Windows' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'git appends CRLF on Windows, so a trailing CR is part of the line terminator'; return }
        Mock -ModuleName GitHooks Invoke-GitRaw { , [System.Text.Encoding]::UTF8.GetBytes("/work/runner`r`n") }
        & (Get-Module GitHooks) { Get-HookRepoRoot } | Should -Be "/work/runner`r"
    }

    It 'keeps a path that ends in a literal n or r' {
        Mock -ModuleName GitHooks Invoke-GitRaw { , [System.Text.Encoding]::UTF8.GetBytes("/work/runner`n") }
        & (Get-Module GitHooks) { Get-HookRepoRoot } | Should -Be '/work/runner'
    }
}

Describe 'Get-HookFileLinkCount' {
    BeforeAll {
        Import-Module -Name (Join-Path $script:SourceRoot 'Tools/Hooks/GitHooks.psm1') -Force
    }
    # An earlier Describe may already have removed the module; that is not a failure.
    AfterAll { Remove-Module -Name GitHooks -Force -ErrorAction SilentlyContinue }

    It 'counts every hard link to a file' {
        $source = Join-Path $TestDrive ('hardlink-source-' + [guid]::NewGuid().ToString('N'))
        $link = "$source.link"
        [System.IO.File]::WriteAllText($source, "Write-Output 1`n")
        if (-not (New-HookHardLink -Path $link -Target $source)) {
            Set-ItResult -Skipped -Because 'hard links cannot be created on this platform or filesystem'
            return
        }
        Get-HookFileLinkCount -Path $source | Should -Be 2
        Get-HookFileLinkCount -Path $link | Should -Be 2
    }

    It 'counts the links of a file whose name starts with a dash on macOS and Linux' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'Windows counts links on a handle, not by parsing the path with stat'; return }
        $dir = Join-Path $TestDrive ('dash-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $dir)
        [System.IO.File]::WriteAllText((Join-Path $dir '-dash.ps1'), "Write-Output 1`n")
        Push-Location -LiteralPath $dir
        try {
            Get-HookFileLinkCount -Path '-dash.ps1' | Should -Be 1
        }
        finally { Pop-Location }
    }
}

Describe 'Test-HookPathReparsePoint' -Skip:($PSVersionTable.PSVersion.Major -lt 7) {
    BeforeAll {
        Import-Module -Name (Join-Path $script:SourceRoot 'Tools/Hooks/GitHooks.psm1') -Force
    }
    # An earlier Describe may already have removed the module; that is not a failure.
    AfterAll { Remove-Module -Name GitHooks -Force -ErrorAction SilentlyContinue }

    It 'returns false for a plain file in the repository' {
        $root = Join-Path $TestDrive ('reparse-plain-' + [guid]::NewGuid().ToString('N'))
        $path = Join-Path $root 'Sensors/Nested/Foo.ps1'
        [void](New-Item -ItemType Directory -Path (Split-Path -Path $path -Parent) -Force)
        [System.IO.File]::WriteAllText($path, "Write-Output 1`n")
        Test-HookPathReparsePoint -Root $root -Path $path | Should -BeFalse
    }

    It 'returns true for a symbolic link to a file' {
        $root = Join-Path $TestDrive ('reparse-file-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $root)
        $target = Join-Path $TestDrive ('reparse-target-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($target, "Write-Output 1`n")
        $link = Join-Path $root 'Foo.ps1'
        try { [void](New-Item -ItemType SymbolicLink -Path $link -Target $target) }
        catch { Set-ItResult -Skipped -Because "symbolic links cannot be created on this platform: $($_.Exception.Message)"; return }
        Test-HookPathReparsePoint -Root $root -Path $link | Should -BeTrue
    }

    It 'returns true for a file under a symbolic link to a directory' {
        $root = Join-Path $TestDrive ('reparse-dir-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $root)
        $realDir = Join-Path $TestDrive ('reparse-realdir-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $realDir)
        [System.IO.File]::WriteAllText((Join-Path $realDir 'Foo.ps1'), "Write-Output 1`n")
        $linkDir = Join-Path $root 'Sensors'
        try { [void](New-Item -ItemType SymbolicLink -Path $linkDir -Target $realDir) }
        catch { Set-ItResult -Skipped -Because "symbolic links cannot be created on this platform: $($_.Exception.Message)"; return }
        Test-HookPathReparsePoint -Root $root -Path (Join-Path $linkDir 'Foo.ps1') | Should -BeTrue
    }
}

Describe 'Invoke-HookTool environment handling' {
    BeforeAll {
        Import-Module -Name (Join-Path $script:SourceRoot 'Tools/Hooks/GitHooks.psm1') -Force
        function script:New-EnvTable {
            # Case-sensitive on purpose: a plain hashtable would merge HTTP_PROXY and http_proxy.
            $t = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($k in $args) { $t.Add($k, $null) }
            , $t
        }
    }
    AfterAll { Remove-Module -Name GitHooks -Force -ErrorAction Stop }

    It 'clears both cases of a variable for the child and restores both afterwards' {
        if ($env:OS -eq 'Windows_NT') { Set-ItResult -Skipped -Because 'the two cases are one variable on Windows'; return }
        $saved = @{ U = [Environment]::GetEnvironmentVariable('HTTP_PROXY'); L = [Environment]::GetEnvironmentVariable('http_proxy') }
        [Environment]::SetEnvironmentVariable('HTTP_PROXY', 'upper-value')
        [Environment]::SetEnvironmentVariable('http_proxy', 'lower-value')
        try {
            $table = New-EnvTable 'HTTP_PROXY' 'http_proxy'
            $probe = '"U=[" + [Environment]::GetEnvironmentVariable("HTTP_PROXY") + "] L=[" + [Environment]::GetEnvironmentVariable("http_proxy") + "]"'
            $r = Invoke-HookTool -Exe 'pwsh' -Arguments @('-NoProfile', '-Command', $probe) -WorkingDirectory $TestDrive -Env $table
            $r.Text | Should -Be 'U=[] L=[]'
            [Environment]::GetEnvironmentVariable('HTTP_PROXY') | Should -Be 'upper-value'
            [Environment]::GetEnvironmentVariable('http_proxy') | Should -Be 'lower-value'
        }
        finally {
            [Environment]::SetEnvironmentVariable('HTTP_PROXY', $saved.U)
            [Environment]::SetEnvironmentVariable('http_proxy', $saved.L)
        }
    }

    It 'runs a tool successfully and returns its code and text' {
        # A direct, passing call, so the code after the child exits (encoding restore) runs on every host.
        $r = Invoke-HookTool -Exe 'pwsh' -Arguments @('-NoProfile', '-Command', 'Write-Output hello; exit 3') -WorkingDirectory $TestDrive
        $r.Code | Should -Be 3
        $r.Text | Should -Be 'hello'
    }

    It 'restores what it already changed when setting a later variable fails' {
        [Environment]::SetEnvironmentVariable('TANIUM_HOOK_ENVTEST', 'before')
        try {
            $table = New-Object System.Collections.Specialized.OrderedDictionary
            $table.Add('TANIUM_HOOK_ENVTEST', 'changed')
            $table.Add('BAD=NAME', 'x')
            { Invoke-HookTool -Exe 'pwsh' -Arguments @('-NoProfile', '-Command', '1') -WorkingDirectory $TestDrive -Env $table } | Should -Throw
            [Environment]::GetEnvironmentVariable('TANIUM_HOOK_ENVTEST') | Should -Be 'before'
        }
        finally { [Environment]::SetEnvironmentVariable('TANIUM_HOOK_ENVTEST', $null) }
    }

    It 'restores environment overrides when the working directory cannot be entered' {
        [Environment]::SetEnvironmentVariable('TANIUM_HOOK_ENVTEST', 'before')
        try {
            $table = New-Object System.Collections.Specialized.OrderedDictionary
            $table.Add('TANIUM_HOOK_ENVTEST', 'changed')
            $missing = Join-Path $TestDrive 'no-such-working-dir'
            { Invoke-HookTool -Exe 'pwsh' -Arguments @('-NoProfile', '-Command', '1') -WorkingDirectory $missing -Env $table -ErrorAction Stop } | Should -Throw
            [Environment]::GetEnvironmentVariable('TANIUM_HOOK_ENVTEST') | Should -Be 'before'
        }
        finally { [Environment]::SetEnvironmentVariable('TANIUM_HOOK_ENVTEST', $null) }
    }
}

# Skipped when no candidate interpreter (python3, python, py -3) runs `import sys` successfully.
Describe 'pre-push hook' -Skip:(-not $script:HasPython) {
    BeforeEach {
        $script:Repo = New-HookRepo
        $script:PushHook = Join-Path $script:Repo 'Tools/Hooks/pre-push.ps1'
        $script:SavedRunner = $env:TANIUM_GATE_RUNNER
    }
    AfterEach {
        # The variable may already be unset, which is the state this restores.
        if ($null -eq $script:SavedRunner) { Remove-Item Env:TANIUM_GATE_RUNNER -ErrorAction SilentlyContinue }
        else { $env:TANIUM_GATE_RUNNER = $script:SavedRunner }
    }

    It 'passes when the runner exits 0 and refuses with the bypass line when it exits 1' {
        foreach ($code in 0, 1) {
            $runner = Join-Path $TestDrive "runner$code.py"
            Set-Content -LiteralPath $runner -Value "import sys; sys.exit($code)" -Encoding ascii
            $env:TANIUM_GATE_RUNNER = $runner
            # git runs pre-push from the work tree top, and the hook resolves the repository from
            # the working directory, so run it from the throwaway repository.
            Push-Location -LiteralPath $script:Repo
            try { $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $script:PushHook) -InputText "refs/heads/main abc refs/heads/main def`n" }
            finally { Pop-Location }
            $r.Code | Should -Be $code
            if ($code -eq 1) { $r.Text | Should -Match 'git push --no-verify' }
        }
    }

    It 'accepts the remote name and URL git passes, through the installed shim, and returns the runner exit code' {
        # git runs the installed shim (not the .ps1) with two arguments, and the shim forwards them
        # with "$@". The earlier tests call the script bare, which is how this was missed (issue #196).
        # A missing sh is reported as a skip just below.
        $sh = Get-Command -Name sh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $sh) { Set-ItResult -Skipped -Because 'sh is not on PATH; git for Windows ships one'; return }
        (Install-Hooks $script:Repo).Code | Should -Be 0
        $shim = Join-Path $script:Repo '.git/hooks/pre-push'
        foreach ($code in 0, 1) {
            $runner = Join-Path $TestDrive "shimrunner$code.py"
            Set-Content -LiteralPath $runner -Value "import sys; sys.exit($code)" -Encoding ascii
            $env:TANIUM_GATE_RUNNER = $runner
            Push-Location -LiteralPath $script:Repo
            try { $r = Invoke-Native -Command $sh.Source -Arguments @($shim, 'origin', 'https://user:secret@example.invalid/some repo.git') -InputText "refs/heads/main abc refs/heads/main def`n" }
            finally { Pop-Location }
            $r.Code | Should -Be $code
            $r.Text | Should -Not -Match 'positional parameter'
            $r.Text | Should -Not -Match 'secret'
        }
    }

    It 'accepts odd or absent arguments when run directly' {
        $runner = Join-Path $TestDrive 'oddrunner.py'
        Set-Content -LiteralPath $runner -Value 'import sys; sys.exit(0)' -Encoding ascii
        $env:TANIUM_GATE_RUNNER = $runner
        foreach ($argSet in @(@(), @('--weird'), @('https://example.invalid/a b', '-x'), @('a', 'b', 'c'))) {
            Push-Location -LiteralPath $script:Repo
            try { $r = Invoke-Native -Command 'pwsh' -Arguments (@('-NoProfile', '-File', $script:PushHook) + $argSet) -InputText '' }
            finally { Pop-Location }
            $r.Code | Should -Be 0
        }
    }

    It 'does not bind a remote name as a PowerShell parameter or print the URL' {
        # With common parameters enabled, a remote named -ErrorAction makes PowerShell convert the
        # URL to an ActionPreference and print it, credentials included, before the hook runs.
        $runner = Join-Path $TestDrive 'bindrunner.py'
        Set-Content -LiteralPath $runner -Value 'import sys; sys.exit(0)' -Encoding ascii
        $env:TANIUM_GATE_RUNNER = $runner
        foreach ($remote in '-ErrorAction', '-OutVariable', '-Verbose', '-GitArguments') {
            Push-Location -LiteralPath $script:Repo
            try { $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $script:PushHook, $remote, 'https://user:secret@example.invalid/r.git') -InputText '' }
            finally { Pop-Location }
            $r.Text | Should -Not -Match 'secret'
            $r.Code | Should -Be 0
        }
    }

    It 'removes the repository variables git exports before it starts the runner' {
        # GIT_DIR overrides git -C, so a leaked value would send the suite's throwaway-repository
        # commands to the real repository. Every value here points at the throwaway repository.
        $record = Join-Path $TestDrive 'runner-env.txt'
        $runner = Join-Path $TestDrive 'envrunner.py'
        Set-Content -LiteralPath $runner -Encoding ascii -Value @"
import os, sys
with open(r'$record', 'w') as f:
    f.write(','.join(sorted(k for k in os.environ if k in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_CONFIG_COUNT'))) + '|done')
sys.exit(0)
"@
        $env:TANIUM_GATE_RUNNER = $runner
        $names = 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_CONFIG_COUNT'
        $saved = @{}
        foreach ($n in $names) { $saved[$n] = [System.Environment]::GetEnvironmentVariable($n) }
        try {
            $gitDir = Join-Path $script:Repo '.git'
            $env:GIT_DIR = $gitDir
            $env:GIT_WORK_TREE = $script:Repo
            $env:GIT_INDEX_FILE = Join-Path $gitDir 'index'
            $env:GIT_COMMON_DIR = $gitDir
            $env:GIT_CONFIG_COUNT = '0'
            Push-Location -LiteralPath $script:Repo
            try { $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $script:PushHook, 'origin', 'url') -InputText '' }
            finally { Pop-Location }
        }
        finally {
            foreach ($n in $names) {
                # The variable may already be absent; that is the state being restored.
                if ($null -eq $saved[$n]) { Remove-Item -LiteralPath "Env:$n" -ErrorAction SilentlyContinue }
                else { Set-Item -LiteralPath "Env:$n" -Value $saved[$n] }
            }
        }
        $r.Code | Should -Be 0
        [System.IO.File]::ReadAllText($record) | Should -Be '|done'
    }

    It 'announces the fallback and runs the Pester gate when no runner is found' {
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'Tools/Invoke-PesterGate.ps1'), "Write-Output 'stub pester gate ran'; exit 0`n")
        # An unset variable is the condition this test sets up.
        Remove-Item Env:TANIUM_GATE_RUNNER -ErrorAction SilentlyContinue
        $savedHome = @{ HOME = $env:HOME; USERPROFILE = $env:USERPROFILE; PSModulePath = $env:PSModulePath }
        $emptyHome = Join-Path $TestDrive 'emptyhome'
        [void](New-Item -ItemType Directory -Path $emptyHome)
        try {
            $env:HOME = $emptyHome
            $env:USERPROFILE = $emptyHome
            Push-Location -LiteralPath $script:Repo
            try { $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $script:PushHook) -InputText '' }
            finally { Pop-Location }
        }
        finally {
            $env:HOME = $savedHome.HOME
            $env:USERPROFILE = $savedHome.USERPROFILE
        }
        if ($r.Text -match 'gate-runner not found') {
            $r.Code | Should -Be 0
            $r.Text | Should -Match 'stub pester gate ran'
        }
        else {
            Set-ItResult -Skipped -Because 'a gate-runner command is on PATH of this machine, so the fallback is not reachable'
        }
    }
}

Describe 'pre-push hook with a non-working Python interpreter' {
    # Deterministic stand-in for the Windows Store app-execution alias (issue #180): fake
    # commands first on PATH that exit 9009 without running anything.
    BeforeEach {
        $script:Repo = New-HookRepo
        $script:PushHook = Join-Path $script:Repo 'Tools/Hooks/pre-push.ps1'
        $script:SavedRunner = $env:TANIUM_GATE_RUNNER
        $script:SavedPath = $env:PATH
        $script:FakeBin = Join-Path $TestDrive ('fakebin-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $script:FakeBin)
        $script:Runner = Join-Path $TestDrive 'runner0.py'
        Set-Content -LiteralPath $script:Runner -Value 'import sys; sys.exit(0)' -Encoding ascii
        $env:TANIUM_GATE_RUNNER = $script:Runner
    }
    AfterEach {
        $env:PATH = $script:SavedPath
        if ($null -eq $script:SavedRunner) { Remove-Item -Path Env:TANIUM_GATE_RUNNER }
        else { $env:TANIUM_GATE_RUNNER = $script:SavedRunner }
    }

    It 'reports the missing-interpreter error and exits 1, not the stub exit code' {
        foreach ($name in 'python3', 'python', 'py') { New-FakeInterpreter -Name $name -ExitCode 9009 }
        $env:PATH = $script:FakeBin + [System.IO.Path]::PathSeparator + $env:PATH

        Push-Location -LiteralPath $script:Repo
        try { $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $script:PushHook) -InputText "refs/heads/main abc refs/heads/main def`n" }
        finally { Pop-Location }
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'No Python interpreter \(python3, python or py\) on PATH'
        $r.Text | Should -Match 'git push --no-verify'
    }

    It 'falls through a broken python3 to a working python and exits 0' {
        New-FakeInterpreter -Name 'python3' -ExitCode 9009
        New-FakeInterpreter -Name 'python' -ExitCode 0
        $env:PATH = $script:FakeBin + [System.IO.Path]::PathSeparator + $env:PATH

        Push-Location -LiteralPath $script:Repo
        try { $r = Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', $script:PushHook) -InputText "refs/heads/main abc refs/heads/main def`n" }
        finally { Pop-Location }
        $r.Code | Should -Be 0
        $r.Text | Should -Not -Match 'No Python interpreter'
    }
}
