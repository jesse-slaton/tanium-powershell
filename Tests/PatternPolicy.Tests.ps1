#Requires -Version 5.1
# Tests for Tools/Test-ScriptPatterns.ps1 (issue #176), the AST pattern gate. Fixtures are parsed,
# never run. The rules are exercised through Get-PatternFinding so a host that cannot parse a
# 7-only construct still reports ps51-syntax from the parse error.

BeforeAll {
    $script:SourceRoot = Split-Path -Parent $PSScriptRoot
    $script:Checker = Join-Path -Path $script:SourceRoot -ChildPath 'Tools/Test-ScriptPatterns.ps1'
    . $script:Checker

    function Get-PatternFixtureFinding {
        param(
            [Parameter(Mandatory)]
            [string]$Text,

            [string]$Path = 'Sample.ps1',

            [bool]$IsEndpoint = $true,

            [bool]$IsTest = $false
        )

        @(Get-PatternFinding -Path $Path -Text $Text -IsEndpoint $IsEndpoint -IsTest $IsTest)
    }

    function New-PatternRepository {
        param(
            [Parameter(Mandatory)]
            [hashtable]$Files
        )

        $repository = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $repository
        foreach ($relative in $Files.Keys) {
            $target = Join-Path -Path $repository -ChildPath $relative
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent -Path $target) -Force
            [System.IO.File]::WriteAllText($target, $Files[$relative], (New-Object System.Text.UTF8Encoding($false)))
        }
        & git -C $repository init --quiet
        & git -C $repository add --all
        return $repository
    }
}

Describe 'Test-ScriptPatterns flags' {
    It 'reports <Rule> for <Name>' -ForEach @(
        @{ Name = 'Move-Item -Force in endpoint code'; Rule = 'move-force-replace'; Text = "Move-Item -Force -Path `$source -Destination `$target"; Path = 'Packages/Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a variable through -Path'; Rule = 'literal-path'; Text = "Test-Path -Path `$probe"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a variable passed positionally'; Rule = 'literal-path'; Text = "Get-Content `$probe"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'an interpolated path'; Rule = 'literal-path'; Text = "Set-Content -Path (`"`$root\file.txt`") -Value 1"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a web call without a timeout'; Rule = 'web-timeout'; Text = "Invoke-WebRequest -Uri 'https://example.invalid'"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess outside a try'; Rule = 'shouldprocess-try'; Text = "if (`$PSCmdlet.ShouldProcess('probe')) { 'yes' }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'an uncommented SilentlyContinue'; Rule = 'silentlycontinue-comment'; Text = "Get-Item -Path 'x' -ErrorAction SilentlyContinue"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'an uncommented Ignore preference'; Rule = 'silentlycontinue-comment'; Text = "`$ErrorActionPreference = 'Ignore'"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a ternary'; Rule = 'ps51-syntax'; Text = "`$value = `$flag ? 1 : 2"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a null-coalescing operator'; Rule = 'ps51-syntax'; Text = "`$value = `$first ?? `$second"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a null-coalescing assignment'; Rule = 'ps51-syntax'; Text = "`$first ??= `$second"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a pipeline chain'; Rule = 'ps51-syntax'; Text = "Get-Item 'a' && Get-Item 'b'"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a null-conditional member'; Rule = 'ps51-syntax'; Text = '${item}?.Name'; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a null-conditional index'; Rule = 'ps51-syntax'; Text = '(Get-Item x)?[0]'; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a fixed temporary name'; Rule = 'fixed-temp-name'; Text = "Set-Content -LiteralPath ('C:\probe' + '.tmp') -Value 1"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a file write outside the gate'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() Set-Content -LiteralPath 'C:\x' -Value 1 }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = '2>&1 without Continue in a test'; Rule = 'test-child-stderr'; Text = "git status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'a call operator with 2>&1'; Rule = 'test-child-stderr'; Text = "& `$Command @Arguments 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'Continue after the command'; Rule = 'test-child-stderr'; Text = "git status 2>&1`n`$ErrorActionPreference = 'Continue'"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'ShouldProcess in a catch block'; Rule = 'shouldprocess-try'; Text = "try { 'x' } catch { `$PSCmdlet.ShouldProcess('probe') }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a write in the else branch'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x')) { 'ok' } else { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'an abbreviated -Path'; Rule = 'literal-path'; Text = "Get-Content -Pa `$probe"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'an abbreviated switch before a positional path'; Rule = 'literal-path'; Text = "Get-Content -Ver `$probe"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'an Out-File -FilePath'; Rule = 'literal-path'; Text = "Out-File -FilePath `$probe -Encoding utf8"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'SilentlyContinue before 2>&1'; Rule = 'test-child-stderr'; Text = "`$ErrorActionPreference = 'SilentlyContinue'`ngit status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'Continue in a nested function'; Rule = 'test-child-stderr'; Text = "function Inner { `$ErrorActionPreference = 'Continue' }`ngit status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'Continue in an unexecuted branch'; Rule = 'test-child-stderr'; Text = "if (`$false) { `$ErrorActionPreference = 'Continue' }`ngit status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
    ) {
        Get-PatternFixtureFinding -Text $Text -Path $Path -IsEndpoint $IsEndpoint -IsTest $IsTest |
            ForEach-Object { $_.Rule } | Should -Contain $Rule
    }
}

Describe 'Test-ScriptPatterns accepts' {
    It 'reports no <Rule> for <Name>' -ForEach @(
        @{ Name = 'Move-Item without -Force'; Rule = 'move-force-replace'; Text = "Move-Item -LiteralPath 'a' -Destination 'b'"; Path = 'Packages/Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'Move-Item -Force outside endpoint code'; Rule = 'move-force-replace'; Text = "Move-Item -Force -LiteralPath 'a' -Destination 'b'"; Path = 'Probe.ps1'; IsEndpoint = $false; IsTest = $false }
        @{ Name = 'a literal path'; Rule = 'literal-path'; Text = "Test-Path -LiteralPath `$probe"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a constant path'; Rule = 'literal-path'; Text = "Test-Path -LiteralPath 'C:\probe'"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a web call with a timeout'; Rule = 'web-timeout'; Text = "Invoke-WebRequest -Uri 'https://example.invalid' -TimeoutSec 30"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a splatted web call'; Rule = 'web-timeout'; Text = "Invoke-RestMethod @request"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess inside a try'; Rule = 'shouldprocess-try'; Text = "try { if (`$PSCmdlet.ShouldProcess('probe')) { 'yes' } } catch { 'no' }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a commented SilentlyContinue'; Rule = 'silentlycontinue-comment'; Text = "# The item may not exist.`nGet-Item -Path 'x' -ErrorAction SilentlyContinue"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a gated file write'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x')) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a write with WhatIf and Confirm off'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() Set-Content -LiteralPath 'C:\x' -Value 1 -WhatIf:`$false -Confirm:`$false }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = '2>&1 after Continue in a test'; Rule = 'test-child-stderr'; Text = "`$ErrorActionPreference = 'Continue'`ngit status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = '2>&1 outside a test'; Rule = 'test-child-stderr'; Text = "git status 2>&1"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'plain Windows PowerShell 5.1 syntax'; Rule = 'ps51-syntax'; Text = "if (`$flag) { `$value = 1 } else { `$value = 2 }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a PowerShell function with 2>&1'; Rule = 'test-child-stderr'; Text = "Invoke-Probe 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'Move-Item -Force:$false'; Rule = 'move-force-replace'; Text = "Move-Item -Force:`$false -LiteralPath 'a' -Destination 'b'"; Path = 'Packages/Probe.ps1'; IsEndpoint = $true; IsTest = $false }
    ) {
        Get-PatternFixtureFinding -Text $Text -Path $Path -IsEndpoint $IsEndpoint -IsTest $IsTest |
            ForEach-Object { $_.Rule } | Should -Not -Contain $Rule
    }
}

Describe 'Test-ScriptPatterns suppression' {
    It 'suppresses a finding with a pattern-ok comment and a reason' {
        $text = "# pattern-ok: literal-path the value is a fixed name`nTest-Path -Path `$probe"
        Get-PatternFixtureFinding -Text $text | ForEach-Object { $_.Rule } | Should -Not -Contain 'literal-path'
    }

    It 'suppresses a finding when the comment is on the same line' {
        $text = "Test-Path -Path `$probe  # pattern-ok: literal-path the value is a fixed name"
        Get-PatternFixtureFinding -Text $text | ForEach-Object { $_.Rule } | Should -Not -Contain 'literal-path'
    }

    It 'reports a suppression without a reason' {
        $text = "# pattern-ok: literal-path`nTest-Path -Path `$probe"
        $finding = @(Get-PatternFixtureFinding -Text $text)
        $finding | ForEach-Object { $_.Rule } | Should -Contain 'suppression'
        $finding | ForEach-Object { $_.Rule } | Should -Contain 'literal-path'
    }

    It 'reports a suppression naming an unknown rule' {
        $text = "# pattern-ok: not-a-rule because`nTest-Path -Path `$probe"
        Get-PatternFixtureFinding -Text $text | ForEach-Object { $_.Rule } | Should -Contain 'suppression'
    }
}

Describe 'Test-ScriptPatterns settings' {
    It 'reads endpoint, test, skip and severity from the TOML subset' {
        $text = @'
endpoint = ["Packages/"]
test = ["Tests/"]
skip = ["Tests/Fixtures/"]
[severity]
fixed-temp-name = "error"
'@
        $settings = ConvertFrom-PatternToml -Text $text -Source 'probe.toml'

        ($settings.Endpoint -join ',') | Should -Be 'Packages/'
        ($settings.Test -join ',') | Should -Be 'Tests/'
        ($settings.Skip -join ',') | Should -Be 'Tests/Fixtures/'
        $settings.Severity['fixed-temp-name'] | Should -Be 'error'
    }

    It 'rejects an unknown key' {
        { ConvertFrom-PatternToml -Text 'unknown = ["x"]' -Source 'probe.toml' } | Should -Throw
    }

    It 'rejects an unknown rule in the severity table' {
        { ConvertFrom-PatternToml -Text "[severity]`nnot-a-rule = `"error`"" -Source 'probe.toml' } | Should -Throw
    }

    It 'refuses to override the internal suppression rule' {
        { ConvertFrom-PatternToml -Text "[severity]`nsuppression = `"off`"" -Source 'probe.toml' } | Should -Throw
    }

    It 'reports an added or increased baseline entry' {
        $baseline = @{ 'a.ps1' = @{ 'literal-path' = 2 }; 'b.ps1' = @{ 'web-timeout' = 1 } }
        $base = @{ 'a.ps1' = @{ 'literal-path' = 1 } }

        @(Get-BaselineIncrease -Baseline $baseline -Base $base).Count | Should -Be 2
    }

    It 'accepts a lowered or unchanged baseline' {
        $baseline = @{ 'a.ps1' = @{ 'literal-path' = 1 } }
        $base = @{ 'a.ps1' = @{ 'literal-path' = 2 } }

        @(Get-BaselineIncrease -Baseline $baseline -Base $base).Count | Should -Be 0
    }

    It 'reads a baseline committed at a ref' {
        $repository = New-PatternRepository -Files @{ '.pattern-baseline.psd1' = "@{ 'a.ps1' = @{ 'literal-path' = 1 } }`n" }
        & git -C $repository -c user.email=test@example.invalid -c user.name=test commit --quiet -m base

        $base = Get-BaselineFromRef -RepoRoot $repository -Ref 'HEAD' -RelativePath '.pattern-baseline.psd1'

        $base['a.ps1']['literal-path'] | Should -Be 1
    }

    It 'puts the baseline next to the settings file' {
        $root = Join-Path -Path $TestDrive -ChildPath 'repo'
        $tools = Join-Path -Path $root -ChildPath 'tools'
        $nested = Join-Path -Path $tools -ChildPath 'gate.toml'
        Get-BaselinePath -ConfigFile $nested -Root $root |
            Should -Be (Join-Path -Path $tools -ChildPath '.pattern-baseline.psd1')
    }

    It 'resolves a relative settings file against the PowerShell location' {
        $settingsDirectory = Join-Path -Path $TestDrive -ChildPath 'settings-elsewhere'
        $null = New-Item -ItemType Directory -Path $settingsDirectory
        Push-Location -LiteralPath $settingsDirectory
        try {
            Resolve-ConfigPath -ConfigFile 'gate.toml' -Root (Join-Path -Path $TestDrive -ChildPath 'repo') |
                Should -Be (Join-Path -Path $settingsDirectory -ChildPath 'gate.toml')
        } finally {
            Pop-Location
        }
    }

    It 'defaults the settings file to the repository root' {
        Resolve-ConfigPath -ConfigFile '' -Root '/repo' | Should -Be (Join-Path -Path '/repo' -ChildPath '.pattern-gate.toml')
    }

    It 'reads a relative settings file from the PowerShell location, not the process directory' {
        $repository = New-PatternRepository -Files @{ 'Packages/Probe.ps1' = "Test-Path -Path `$probe`n" }
        $settings = Join-Path -Path $TestDrive -ChildPath 'settings'
        $process = Join-Path -Path $TestDrive -ChildPath 'process'
        $null = New-Item -ItemType Directory -Path $settings
        $null = New-Item -ItemType Directory -Path $process
        [System.IO.File]::WriteAllText((Join-Path -Path $settings -ChildPath 'gate.toml'), "[severity]`nliteral-path = `"off`"`n")

        $wrapper = Join-Path -Path $TestDrive -ChildPath 'run-pattern-gate.ps1'
        $body = "[Environment]::CurrentDirectory = '$process'`n" +
        "Set-Location -LiteralPath '$settings'`n" +
        "& '$script:Checker' -Root '$repository' -ConfigFile 'gate.toml'`n" +
        "exit `$LASTEXITCODE`n"
        [System.IO.File]::WriteAllText($wrapper, $body)

        $shell = (Get-Process -Id $PID).Path
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & $shell -NoProfile -NonInteractive -File $wrapper 2>&1
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previous
        }

        # The settings file exists only in the PowerShell location; reading the process
        # directory would fall back to the defaults and report the finding (exit 1).
        $code | Should -Be 0
    }

    It 'resolves a filename-only settings file against the current directory' {
        $settingsDirectory = Join-Path -Path $TestDrive -ChildPath 'elsewhere'
        $null = New-Item -ItemType Directory -Path $settingsDirectory
        Push-Location -LiteralPath $settingsDirectory
        try {
            Get-BaselinePath -ConfigFile 'gate.toml' -Root (Join-Path -Path $TestDrive -ChildPath 'repo') |
                Should -Be (Join-Path -Path $settingsDirectory -ChildPath '.pattern-baseline.psd1')
        } finally {
            Pop-Location
        }
    }

    It 'matches globs with * inside a segment and ** across segments' {
        Test-PathMatch -Path 'Tests/Fixtures/a.ps1' -Glob @('Tests/**') | Should -BeTrue
        Test-PathMatch -Path 'Packages/a/b.ps1' -Glob @('Packages/*.ps1') | Should -BeFalse
        Test-PathMatch -Path 'Packages/a.ps1' -Glob @('Packages/*.ps1') | Should -BeTrue
    }

    It 'treats a folder glob ending in / as everything below it' {
        Test-PathMatch -Path 'Packages/General/a.ps1' -Glob @('Packages/') | Should -BeTrue
        Test-PathMatch -Path 'Tests/Unit/a.Tests.ps1' -Glob @('Tests/') | Should -BeTrue
        Test-PathMatch -Path 'Admin/a.ps1' -Glob @('Packages/') | Should -BeFalse
    }

    It 'does not report a stale entry for a rule turned off' {
        $repository = New-PatternRepository -Files @{ 'Packages/Probe.ps1' = "Test-Path -Path `$probe`n" }
        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{ 'literal-path' = 'off' } }
        $baseline = @{ 'Packages/Probe.ps1' = @{ 'literal-path' = 1 } }

        $result = Invoke-PatternCheck -RepoRoot $repository -Settings $settings -Baseline $baseline

        $result.Stale.Count | Should -Be 0
        $result.Findings.Count | Should -Be 0
    }

    It 'honors skip and severity when run against a repository' {
        $repository = New-PatternRepository -Files @{
            'Packages/Probe.ps1'      = "Test-Path -Path `$probe`n"
            'Tests/Fixtures/Probe.ps1' = "Test-Path -Path `$probe`n"
            '.pattern-gate.toml'       = "skip = [`"Tests/Fixtures/**`"]`n[severity]`nliteral-path = `"warning`"`n"
        }
        $config = Join-Path -Path $repository -ChildPath '.pattern-gate.toml'
        $settings = ConvertFrom-PatternToml -Text ([System.IO.File]::ReadAllText($config)) -Source $config

        $result = Invoke-PatternCheck -RepoRoot $repository -Settings $settings

        @($result.Findings | ForEach-Object { $_.Path }) | Should -Not -Contain 'Tests/Fixtures/Probe.ps1'
        @($result.Findings | Where-Object { $_.Path -eq 'Packages/Probe.ps1' }).Count | Should -Be 1
        @($result.Findings | Where-Object { $_.Path -eq 'Packages/Probe.ps1' })[0].Severity | Should -Be 'warning'
    }

    It 'treats a finding within the baseline as known and one beyond it as new' {
        $repository = New-PatternRepository -Files @{ 'Packages/Probe.ps1' = "Test-Path -Path `$probe`nTest-Path -Path `$other`n" }
        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $baseline = @{ 'Packages/Probe.ps1' = @{ 'literal-path' = 1 } }

        $result = Invoke-PatternCheck -RepoRoot $repository -Settings $settings -Baseline $baseline

        $result.Known.Count | Should -Be 1
        $result.Unknown.Count | Should -Be 1
        $result.Stale.Count | Should -Be 0
    }

    It 'reports a baseline entry that records more than the tree has' {
        $repository = New-PatternRepository -Files @{ 'Packages/Probe.ps1' = "Test-Path -Path `$probe`n" }
        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $baseline = @{ 'Packages/Probe.ps1' = @{ 'literal-path' = 2 } }

        $result = Invoke-PatternCheck -RepoRoot $repository -Settings $settings -Baseline $baseline

        $result.Stale.Count | Should -Be 1
        $result.Stale[0].Found | Should -Be 1
    }

    It 'runs every rule over every file when there is no settings file' {
        $repository = New-PatternRepository -Files @{ 'Packages/Probe.ps1' = "Move-Item -Force -LiteralPath 'a' -Destination 'b'`n" }
        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }

        $result = Invoke-PatternCheck -RepoRoot $repository -Settings $settings

        @($result.Findings | ForEach-Object { $_.Rule }) | Should -Contain 'move-force-replace'
    }
}
