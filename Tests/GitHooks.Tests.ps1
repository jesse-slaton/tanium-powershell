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
$list = $args[[array]::IndexOf($args, '--file-list') + 1]
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-args.txt'), ($args -join '|'))
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-list.txt'), [System.IO.File]::ReadAllText($list))
$cfg = Join-Path (Get-Location).Path '.typos.toml'
if (Test-Path -LiteralPath $cfg) { [System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'typos-config.txt'), [System.IO.File]::ReadAllText($cfg)) }
$bad = $false
foreach ($f in [System.IO.File]::ReadAllLines($list)) {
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
        foreach ($f in 'prose-args.txt', 'prose-env.txt', 'typos-args.txt', 'typos-list.txt', 'typos-config.txt', 'mdl-args.txt', 'mdl-config.txt') {
            if (Test-Path -LiteralPath (Join-Path $script:StubDir $f)) { Remove-Item -LiteralPath (Join-Path $script:StubDir $f) }
        }
    }
    # Default for every test: nothing real is ever reached. All three checks are absent.
    $env:TANIUM_HOOK_NO_PATH_LOOKUP = '1'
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
        $script:RepoCounter++
        $repo = Join-Path $TestDrive "repo$($script:RepoCounter)"
        [void](New-Item -ItemType Directory -Path $repo)
        [void](Invoke-Git $repo @('init', '-q'))
        [void](Invoke-Git $repo @('config', 'user.email', 'test@example.invalid'))
        [void](Invoke-Git $repo @('config', 'user.name', 'Hook Test'))
        [void](New-Item -ItemType Directory -Path (Join-Path $repo 'Tests'))
        Copy-Item -LiteralPath (Join-Path $script:SourceRoot 'Tools') -Destination $repo -Recurse
        foreach ($f in 'TestHelpers.psm1', 'Install-TestDependencies.ps1') {
            Copy-Item -LiteralPath (Join-Path $script:SourceRoot "Tests/$f") -Destination (Join-Path $repo 'Tests')
        }
        $repo
    }

    function script:Install-Hooks {
        param ([string]$Repo, [string[]]$Extra = @())
        Invoke-Native -Command 'pwsh' -Arguments (@('-NoProfile', '-File', (Join-Path $Repo 'Tools/Install-GitHooks.ps1')) + $Extra)
    }

    function script:Invoke-FixCommand {
        # Runs the printed fix command from the repository top, as a user would.
        param ([string]$Repo)
        Push-Location -LiteralPath $Repo
        try { Invoke-Native -Command 'pwsh' -Arguments @('-NoProfile', '-File', 'Tools/Hooks/pre-commit.ps1', '-Fix') }
        finally { Pop-Location }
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
                ([System.IO.File]::GetUnixFileMode($hook) -band [System.IO.UnixFileMode]::UserExecute) | Should -Not -Be 0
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
        @(Get-ChildItem -LiteralPath (Join-Path $repo '.git/hooks') -Filter 'pre-commit.bak-*').Count | Should -Be 1
        [System.IO.File]::ReadAllText($hook) | Should -Match 'tanium-powershell hook shim'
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
                $r.Text | Should -Match 'core.hooksPath is set'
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
        ($fix -join "`n") | Should -Match 'reformatted Sensors/Foo\.ps1'
        [System.IO.File]::ReadAllText((Join-Path $script:Repo 'Sensors/Foo.ps1')) | Should -Be $script:GoodFormat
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

    It 'passes without checking when only non-PowerShell files are staged' {
        Write-RepoFile $script:Repo 'notes.md' (ConvertTo-Bytes "# notes`n")
        [void](Invoke-Git $script:Repo @('add', 'notes.md'))
        (Invoke-Git $script:Repo @('commit', '-q', '-m', 'notes')).Code | Should -Be 0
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
        [void](Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "120000,$sha,sym.md"))
        [void](Invoke-Git $script:Repo @('update-index', '--add', '--cacheinfo', "160000,$sha,sub"))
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
        $fix = Invoke-FixCommand $script:Repo
        $fix.Code | Should -Be 0
        $fix.Text | Should -Not -Match 'typos'
        (Invoke-Git $script:Repo @('diff', '--cached', '--name-status')).Text | Should -Be $before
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
}

# Skipped when no candidate interpreter (python3, python, py -3) runs `import sys` successfully.
Describe 'pre-push hook' -Skip:(-not $script:HasPython) {
    BeforeEach {
        $script:Repo = New-HookRepo
        $script:PushHook = Join-Path $script:Repo 'Tools/Hooks/pre-push.ps1'
        $script:SavedRunner = $env:TANIUM_GATE_RUNNER
    }
    AfterEach {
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
