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
    }
    $script:GlobalConfig = Join-Path $TestDrive 'global.gitconfig'
    Set-Content -LiteralPath $script:GlobalConfig -Value '' -Encoding ascii
    $env:GIT_CONFIG_GLOBAL = $script:GlobalConfig
    $env:GIT_CONFIG_NOSYSTEM = '1'

    $script:RepoCounter = 0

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
