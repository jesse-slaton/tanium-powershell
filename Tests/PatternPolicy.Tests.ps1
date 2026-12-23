#Requires -Version 5.1
Set-StrictMode -Version 3.0
# Tests for Tools/Test-ScriptPatterns.ps1 (issue #176), the AST pattern gate. Fixtures are parsed,
# never run. The rules are exercised through Get-PatternFinding; a file that does not parse at all
# is reported under parse-error.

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
            [System.IO.File]::WriteAllText($target, $Files[$relative], (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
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
        @{ Name = 'a fixed temporary name'; Rule = 'fixed-temp-name'; Text = "Set-Content -LiteralPath ('C:\probe' + '.tmp') -Value 1"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a file write outside the gate'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() Set-Content -LiteralPath 'C:\x' -Value 1 }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = '2>&1 without Continue in a test'; Rule = 'test-child-stderr'; Text = "git status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'a call operator with 2>&1'; Rule = 'test-child-stderr'; Text = "& `$Command @Arguments 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'Continue after the command'; Rule = 'test-child-stderr'; Text = "git status 2>&1`n`$ErrorActionPreference = 'Continue'"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'ShouldProcess in a catch block'; Rule = 'shouldprocess-try'; Text = "try { 'x' } catch { `$PSCmdlet.ShouldProcess('probe') }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a write in the else branch'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x')) { 'ok' } else { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a negated ShouldProcess gate'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (-not `$PSCmdlet.ShouldProcess('x')) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a mixed inverted and positive ShouldProcess'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (-not `$PSCmdlet.ShouldProcess('a') -or `$PSCmdlet.ShouldProcess('b')) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a parenthesized ShouldProcess compared to false'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if ((`$PSCmdlet.ShouldProcess('x')) -eq `$false) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a ShouldProcess compared to false'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x') -eq `$false) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess in a script block passed as an argument'; Rule = 'shouldprocess-try'; Text = "try { & Save-Work { `$PSCmdlet.ShouldProcess('x') } } catch { 'x' }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess compared to a parenthesized false'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x') -eq (`$false)) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a disjunction that does not require the call'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x') -or `$enabled) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a disjunction where one branch is inverted'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (-not `$PSCmdlet.ShouldProcess('x') -or `$enabled) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess in a deferred script block'; Rule = 'shouldprocess-try'; Text = "try { `$work = { `$PSCmdlet.ShouldProcess('x') } } catch { 'x' }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a later Stop preference'; Rule = 'test-child-stderr'; Text = "`$ErrorActionPreference = 'Continue'`n`$ErrorActionPreference = 'Stop'`ngit status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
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

    It 'reports shouldprocess-try across a background pipeline' -Skip:($PSVersionTable.PSVersion.Major -lt 6) {
        $text = "try { & { `$PSCmdlet.ShouldProcess('x') } & } catch { 'x' }"

        Get-PatternFixtureFinding -Text $text | ForEach-Object { $_.Rule } | Should -Contain 'shouldprocess-try'
    }

    It 'still accepts a call enclosed by its own try inside the background block' -Skip:($PSVersionTable.PSVersion.Major -lt 6) {
        $text = "& { try { `$PSCmdlet.ShouldProcess('x') } catch { 'x' } } &"

        Get-PatternFixtureFinding -Text $text | ForEach-Object { $_.Rule } | Should -Not -Contain 'shouldprocess-try'
    }
}

Describe 'Test-ScriptPatterns parse errors' {
    It 'reports a file that does not parse as parse-error' {
        Get-PatternFixtureFinding -Text 'function {' | ForEach-Object { $_.Rule } | Should -Contain 'parse-error'
    }
}

Describe 'Test-ScriptPatterns 5.1 syntax' {
    # On 5.1 these do not parse at all, so the gate reports them as parse-error; the construct
    # detection below only runs on a host that can parse the file.
    It 'reports ps51-syntax for <Name>' -Skip:($PSVersionTable.PSVersion.Major -lt 6) -ForEach @(
        @{ Name = 'a ternary'; Text = "`$value = `$flag ? 1 : 2" }
        @{ Name = 'a null-coalescing operator'; Text = "`$value = `$first ?? `$second" }
        @{ Name = 'a null-coalescing assignment'; Text = "`$first ??= `$second" }
        @{ Name = 'a pipeline chain'; Text = "Get-Item 'a' && Get-Item 'b'" }
        @{ Name = 'a null-conditional member'; Text = '${item}?.Name' }
        @{ Name = 'a null-conditional index'; Text = '(Get-Item x)?[0]' }
    ) {
        Get-PatternFixtureFinding -Text $Text | ForEach-Object { $_.Rule } | Should -Contain 'ps51-syntax'
    }

    It 'reports parse-error for <Name> on Windows PowerShell 5.1' -Skip:($PSVersionTable.PSVersion.Major -ge 6) -ForEach @(
        @{ Name = 'a ternary'; Text = "`$value = `$flag ? 1 : 2" }
        @{ Name = 'a pipeline chain'; Text = "Get-Item 'a' && Get-Item 'b'" }
    ) {
        Get-PatternFixtureFinding -Text $Text | ForEach-Object { $_.Rule } | Should -Contain 'parse-error'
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
        @{ Name = 'an immediately invoked script block inside a try'; Rule = 'shouldprocess-try'; Text = "try { & { `$PSCmdlet.ShouldProcess('x') } } catch { 'x' }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a conjunction that requires the call'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x') -and `$enabled) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a conjunction after another operand'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$enabled -and `$PSCmdlet.ShouldProcess('x')) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a disjunction of two calls'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('a') -or `$PSCmdlet.ShouldProcess('b')) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess under double negation'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (-not (-not `$PSCmdlet.ShouldProcess('x'))) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'ShouldProcess inside a try'; Rule = 'shouldprocess-try'; Text = "try { if (`$PSCmdlet.ShouldProcess('probe')) { 'yes' } } catch { 'no' }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a commented SilentlyContinue'; Rule = 'silentlycontinue-comment'; Text = "# The item may not exist.`nGet-Item -Path 'x' -ErrorAction SilentlyContinue"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a gated file write'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() if (`$PSCmdlet.ShouldProcess('x')) { Set-Content -LiteralPath 'C:\x' -Value 1 } }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a write with WhatIf and Confirm off'; Rule = 'nested-confirm'; Text = "function Set-Probe { [CmdletBinding(SupportsShouldProcess)] param() Set-Content -LiteralPath 'C:\x' -Value 1 -WhatIf:`$false -Confirm:`$false }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = '2>&1 after Continue in a test'; Rule = 'test-child-stderr'; Text = "`$ErrorActionPreference = 'Continue'`ngit status 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = '2>&1 outside a test'; Rule = 'test-child-stderr'; Text = "git status 2>&1"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'plain Windows PowerShell 5.1 syntax'; Rule = 'ps51-syntax'; Text = "if (`$flag) { `$value = 1 } else { `$value = 2 }"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'a PowerShell function with 2>&1'; Rule = 'test-child-stderr'; Text = "Invoke-Probe 2>&1"; Path = 'Tests/Probe.Tests.ps1'; IsEndpoint = $true; IsTest = $true }
        @{ Name = 'Move-Item -Force:$false'; Rule = 'move-force-replace'; Text = "Move-Item -Force:`$false -LiteralPath 'a' -Destination 'b'"; Path = 'Packages/Probe.ps1'; IsEndpoint = $true; IsTest = $false }
        @{ Name = 'Set-Content -PSPath'; Rule = 'literal-path'; Text = "Set-Content -PSPath `$probe -Value 1"; Path = 'Probe.ps1'; IsEndpoint = $true; IsTest = $false }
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

    It 'reports a suppression whose reason is not separated by a space' {
        $text = "# pattern-ok: literal-path:because`nTest-Path -Path `$probe"
        Get-PatternFixtureFinding -Text $text | ForEach-Object { $_.Rule } | Should -Contain 'suppression'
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

    It 'rejects an unterminated severity value' {
        { ConvertFrom-PatternToml -Text "[severity]`nliteral-path = `"off" -Source 'probe.toml' } | Should -Throw
    }

    It 'rejects a glob with too many wildcards' {
        { ConvertFrom-PatternToml -Text 'skip = ["*a*a*a*a*a*a*a*a*a*a*a*a*z.ps1"]' -Source 'probe.toml' } | Should -Throw
    }

    It 'refuses to override the internal suppression rule' {
        { ConvertFrom-PatternToml -Text "[severity]`nsuppression = `"off`"" -Source 'probe.toml' } | Should -Throw
    }

    It 'reads base content with the same BOM handling as the working tree' {
        $repository = New-PatternRepository -Files @{ 'Probe.ps1' = 'placeholder' }
        $content = "Invoke-WebRequest -Uri 'https://example.invalid'`n"
        $bom = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList @($true)
        [System.IO.File]::WriteAllText((Join-Path -Path $repository -ChildPath 'Probe.ps1'), $content, $bom)
        & git -C $repository add --all
        & git -C $repository -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit --quiet -m base
        $LASTEXITCODE | Should -Be 0

        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $current = @(Get-PatternFinding -Path 'Probe.ps1' -Text $content -IsEndpoint $true -IsTest $false)
        $base = Get-BaseFindingCount -RepoRoot $repository -Ref 'HEAD' -Settings $settings -Path @('Probe.ps1')

        @(Get-FindingIncrease -Current $current -Base $base).Count | Should -Be 0
    }

    It 'finds tracked files under a repository path that contains a quote' -Skip:($env:OS -eq 'Windows_NT') {
        $root = Join-Path -Path $TestDrive -ChildPath 'repo"quoted'
        $null = New-Item -ItemType Directory -Path $root
        [System.IO.File]::WriteAllText((Join-Path -Path $root -ChildPath 'Probe.ps1'), "Test-Path -LiteralPath 'x'`n", (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
        & git -C $root init --quiet
        & git -C $root add --all

        Get-TrackedPowerShellFile -RepoRoot $root | Should -Contain 'Probe.ps1'
    }

    It 'reads a base file whose name contains a quote' -Skip:($env:OS -eq 'Windows_NT') {
        $repository = New-PatternRepository -Files @{ 'Probe.ps1' = 'placeholder' }
        $content = "Invoke-WebRequest -Uri 'https://example.invalid'`n"
        $quoted = Join-Path -Path $repository -ChildPath 'Probe"Name.ps1'
        [System.IO.File]::WriteAllText($quoted, $content, (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
        & git -C $repository add --all
        & git -C $repository -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit --quiet -m base
        $LASTEXITCODE | Should -Be 0

        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $base = Get-BaseFindingCount -RepoRoot $repository -Ref 'HEAD' -Settings $settings -Path @('Probe"Name.ps1')

        @($base.Keys | Where-Object { $_ -like 'Probe"Name.ps1|web-timeout|*' }).Count | Should -BeGreaterThan 0
    }

    It 'reads a UTF-32 <Endian> base file the same way as the working tree' -ForEach @(
        @{ Endian = 'little-endian'; Encoding = New-Object -TypeName System.Text.UTF32Encoding -ArgumentList @($false, $true) }
        @{ Endian = 'big-endian'; Encoding = New-Object -TypeName System.Text.UTF32Encoding -ArgumentList @($true, $true) }
    ) {
        $repository = New-PatternRepository -Files @{ 'Probe.ps1' = 'placeholder' }
        $content = "Invoke-WebRequest -Uri 'https://example.invalid'`n"
        [System.IO.File]::WriteAllText((Join-Path -Path $repository -ChildPath 'Probe.ps1'), $content, $Encoding)
        & git -C $repository add --all
        & git -C $repository -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit --quiet -m base
        $LASTEXITCODE | Should -Be 0

        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $current = @(Get-PatternFinding -Path 'Probe.ps1' -Text $content -IsEndpoint $true -IsTest $false)
        $base = Get-BaseFindingCount -RepoRoot $repository -Ref 'HEAD' -Settings $settings -Path @('Probe.ps1')

        @(Get-FindingIncrease -Current $current -Base $base).Count | Should -Be 0
    }

    It 'keeps case-distinct paths apart in the base counts' {
        $repository = New-PatternRepository -Files @{ 'A.ps1' = "Test-Path -Path `$probe`n" }
        & git -C $repository -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit --quiet -m base
        $LASTEXITCODE | Should -Be 0

        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $base = Get-BaseFindingCount -RepoRoot $repository -Ref 'HEAD' -Settings $settings -Path @('A.ps1')

        @($base.Keys | Where-Object { $_ -clike 'a.ps1|*' }).Count | Should -Be 0
        @($base.Keys | Where-Object { $_ -clike 'A.ps1|*' }).Count | Should -BeGreaterThan 0
    }

    It 'keeps case-distinct paths apart in the finding increase' {
        $base = New-Object -TypeName System.Collections.Hashtable -ArgumentList ([System.StringComparer]::Ordinal)
        $base['A.ps1|literal-path|abc'] = 2
        $current = @(
            [pscustomobject]@{ Path = 'a.ps1'; Rule = 'literal-path'; Line = 1; Code = 'abc' },
            [pscustomobject]@{ Path = 'A.ps1'; Rule = 'literal-path'; Line = 1; Code = 'abc' }
        )

        $increase = @(Get-FindingIncrease -Current $current -Base $base)

        $increase.Count | Should -Be 1
        $increase[0].Path | Should -Be 'a.ps1'
    }

    It 'keeps case-distinct paths apart in the baseline table' {
        $path = Join-Path -Path $TestDrive -ChildPath 'baseline.psd1'
        [System.IO.File]::WriteAllText($path, "@{ 'A.ps1' = @{ 'literal-path' = 1 } }`n", (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))

        $baseline = Get-PatternBaseline -Path $path

        $baseline.ContainsKey('a.ps1') | Should -BeFalse
        $baseline['A.ps1']['literal-path'] | Should -Be 1
    }

    It 'gives a suppression finding a fingerprint of its comment' {
        $first = @(Get-PatternFixtureFinding -Text "# pattern-ok: literal-path:because`nTest-Path -Path `$probe" | Where-Object { $_.Rule -eq 'suppression' })
        $second = @(Get-PatternFixtureFinding -Text "# pattern-ok: literal-path:since`nTest-Path -Path `$probe" | Where-Object { $_.Rule -eq 'suppression' })

        $first[0].Code | Should -Not -BeNullOrEmpty
        $first[0].Code | Should -Not -Be $second[0].Code
    }

    It 'reports a raised baseline entry' {
        $baseline = @{ 'a.ps1' = @{ 'literal-path' = 2 } }
        $base = @{ 'a.ps1' = @{ 'literal-path' = 1 } }

        $increase = @(Get-BaselineIncrease -Baseline $baseline -Base $base)

        $increase.Count | Should -Be 1
        $increase[0].Severity | Should -Be 'error'
    }

    It 'accepts a lowered or unchanged baseline entry' {
        $baseline = @{ 'a.ps1' = @{ 'literal-path' = 1 } }
        $base = @{ 'a.ps1' = @{ 'literal-path' = 2 } }

        @(Get-BaselineIncrease -Baseline $baseline -Base $base).Count | Should -Be 0
    }

    It 'carries the base and current counts on a finding increase' {
        $current = @([pscustomobject]@{ Path = 'a.ps1'; Rule = 'literal-path'; Code = 'abc'; Line = 1; Severity = 'error' })
        $increase = @(Get-FindingIncrease -Current $current -Base @{})

        $increase[0].Base | Should -Be 0
        $increase[0].Current | Should -Be 1
        $increase[0].Severity | Should -Be 'error'
    }

    It 'reports a new warning without failing the gate' {
        $repository = New-PatternRepository -Files @{ 'Probe.ps1' = "Test-Path -LiteralPath 'x'`n" }
        & git -C $repository -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit --quiet -m base
        $LASTEXITCODE | Should -Be 0
        [System.IO.File]::WriteAllText((Join-Path -Path $repository -ChildPath 'Probe.ps1'), "`$path = 'x' + '.tmp'`n")

        $shell = (Get-Process -Id $PID).Path
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $output = & $shell -NoProfile -NonInteractive -File $script:Checker -Root $repository -BaselineBase 'HEAD' 2>&1
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previous
        }

        $code | Should -Be 0
        ($output | Out-String) | Should -Match 'fixed-temp-name'
    }

    It 'accepts the same finding at the base' {
        $current = @([pscustomobject]@{ Path = 'a.ps1'; Rule = 'literal-path'; Code = 'abc'; Line = 1 })
        $base = @{ 'a.ps1|literal-path|abc' = 1 }

        @(Get-FindingIncrease -Current $current -Base $base).Count | Should -Be 0
    }

    It 'detects a finding that replaces the baselined one at the same count' {
        $repository = New-PatternRepository -Files @{ 'Packages/Probe.ps1' = "Test-Path -Path `$first`n" }
        & git -C $repository -c user.email=test@example.invalid -c user.name=test -c commit.gpgsign=false commit --quiet -m base
        $LASTEXITCODE | Should -Be 0

        $text = "Test-Path -Path `$second`n"
        [System.IO.File]::WriteAllText((Join-Path -Path $repository -ChildPath 'Packages/Probe.ps1'), $text)
        $settings = [pscustomobject]@{ Endpoint = @(); Test = @(); Skip = @(); Severity = @{} }
        $current = @(Get-PatternFinding -Path 'Packages/Probe.ps1' -Text $text -IsEndpoint $true -IsTest $false)
        $base = Get-BaseFindingCount -RepoRoot $repository -Ref 'HEAD' -Settings $settings -Path @('Packages/Probe.ps1')

        @(Get-FindingIncrease -Current $current -Base $base).Count | Should -Be 1
    }

    It 'fails when an explicit baseline base is not a git ref' {
        $repository = New-PatternRepository -Files @{ 'Probe.ps1' = "Test-Path -LiteralPath 'x'`n" }
        $shell = (Get-Process -Id $PID).Path
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $output = & $shell -NoProfile -NonInteractive -File $script:Checker -Root $repository -BaselineBase 'no-such-ref' 2>&1
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previous
        }

        $code | Should -Be 2
        ($output | Out-String) | Should -Match 'no-such-ref'
    }

    It 'normalizes separators when making a path repository-relative' {
        Get-RepoRelativePath -Path 'C:\repo\.pattern-baseline.psd1' -Root 'C:/repo' |
            Should -Be '.pattern-baseline.psd1'
        Get-RepoRelativePath -Path '/repo/tools/.pattern-baseline.psd1' -Root '/repo' |
            Should -Be 'tools/.pattern-baseline.psd1'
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
        $body = @'
param($Checker, $Repository, $Settings, $Process)
[Environment]::CurrentDirectory = $Process
Set-Location -LiteralPath $Settings
& $Checker -Root $Repository -ConfigFile 'gate.toml'
exit $LASTEXITCODE
'@
        [System.IO.File]::WriteAllText($wrapper, $body)

        $shell = (Get-Process -Id $PID).Path
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & $shell -NoProfile -NonInteractive -File $wrapper -Checker $script:Checker -Repository $repository -Settings $settings -Process $process 2>&1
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

Describe 'Test-ScriptPatterns agent-callable rules' {
    BeforeDiscovery {
        $import = 'Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath ''../../Modules/AgentContract/AgentContract.psd1'') -Verbose:$false 3>$null'
    }

    BeforeAll {
        # The example in the guide is the passing script. Each case breaks it in one place.
        $guide = [System.IO.File]::ReadAllText((Join-Path -Path $script:SourceRoot -ChildPath 'docs/guides/agent-scripts.md')) -replace "`r`n", "`n"
        $script:AgentScript = [regex]::Match($guide, '(?s)```powershell\n(#Requires.*?)```').Groups[1].Value

        function Get-AgentRule {
            param([string]$Find, [string]$Replace, [bool]$IsTest = $false)

            $text = $script:AgentScript
            if ($Find) {
                $text.Contains($Find) | Should -BeTrue -Because 'the case must change the script'
                $text = $text.Replace($Find, $Replace)
            }
            Get-PatternFixtureFinding -Text $text -Path 'Admin/Demo/New-ProjectFolder.ps1' -IsTest $IsTest | ForEach-Object { $_.Rule }
        }
    }

    It 'accepts the example script of the guide' {
        $script:AgentScript | Should -Match '(?m)^# agent-callable$'
        Get-AgentRule | Should -BeNullOrEmpty
    }

    It 'reports only <Rule> for <Name>' -ForEach @(
        @{ Name = 'a contract call without the marker'; Rule = 'agent-marker'; Find = "# agent-callable`n"; Replace = '' }
        @{ Name = 'a marker after code on the line'; Rule = 'agent-marker'; Find = "# agent-callable`n`n[CmdletBinding(SupportsShouldProcess)]"; Replace = '[CmdletBinding(SupportsShouldProcess)] # agent-callable' }
        @{ Name = 'an older version'; Rule = 'agent-requires'; Find = '-Version 7.4'; Replace = '-Version 7.0' }
        @{ Name = 'no version'; Rule = 'agent-requires'; Find = '#Requires -Version 7.4'; Replace = '' }
        @{ Name = 'another module'; Rule = 'agent-contract'; Find = 'AgentContract/AgentContract.psd1'; Replace = 'RemoteTarget/RemoteTarget.psd1' }
        @{ Name = 'an import relative to the current folder'; Rule = 'agent-contract'; Find = '(Join-Path -Path $PSScriptRoot -ChildPath ''../../Modules/AgentContract/AgentContract.psd1'')'; Replace = '''../../Modules/AgentContract/AgentContract.psd1''' }
        @{ Name = 'an import in a branch'; Rule = 'agent-contract'; Find = $import; Replace = "if (`$Path) { $import }" }
        @{ Name = 'no contract call'; Rule = 'agent-contract'; Find = 'Invoke-AgentContract @contract'; Replace = '$null = $contract' }
        @{ Name = 'a statement after the contract call'; Rule = 'agent-contract'; Find = 'Invoke-AgentContract @contract'; Replace = "Invoke-AgentContract @contract`n`$null = 1" }
        @{ Name = 'a contract call with captured output'; Rule = 'agent-contract'; Find = 'Invoke-AgentContract @contract'; Replace = 'Invoke-AgentContract @contract | Out-Null' }
        @{ Name = 'a return with a message'; Rule = 'agent-contract'; Find = '$contract = '; Replace = "if (-not `$Path) { return 'Path is required' }`n`$contract = " }
        @{ Name = 'an exit in a script block'; Rule = 'agent-contract'; Find = 'param($Value)'; Replace = 'param($Value) exit 3' }
        @{ Name = 'a -PlanToken that is a list'; Rule = 'agent-parameter'; Find = '[string]$PlanToken'; Replace = '[string[]]$PlanToken' }
        @{ Name = '[Console]::Error'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) [Console]::Error.WriteLine(''x'')' }
        @{ Name = '[Console]::OpenStandardOutput'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) $null = [Console]::OpenStandardOutput()' }
        @{ Name = '$PSCmdlet.Host.UI'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) $PSCmdlet.Host.UI.WriteLine(''x'')' }
        @{ Name = '(Get-Host).UI'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) (Get-Host).UI.WriteLine(''x'')' }
        @{ Name = '$PSCmdlet.WriteObject'; Rule = 'agent-output'; Find = '$contract = '; Replace = "`$PSCmdlet.WriteObject('x')`n`$contract = " }
        @{ Name = 'output of ForEach-Object at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "1..2 | ForEach-Object { `"x`$_`" }`n`$contract = " }
        @{ Name = 'output of the % alias at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "1..2 | % { 'x' }`n`$contract = " }
        @{ Name = 'the echo alias at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "echo 'x'`n`$contract = " }
        @{ Name = 'SupportsShouldProcess set to false in parentheses'; Rule = 'agent-parameter'; Find = 'SupportsShouldProcess'; Replace = 'SupportsShouldProcess = ($false)' }
        @{ Name = 'a merged warning with only the error stream discarded'; Rule = 'agent-output'; Find = '$contract = '; Replace = "Write-Warning 'x' 3>&1 2>`$null`n`$contract = " }
        @{ Name = 'output of a called block at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "& { Write-Output 'x' }`n`$contract = " }
        @{ Name = 'Write-Output with only the error stream redirected'; Rule = 'agent-output'; Find = '$contract = '; Replace = "Write-Output 'x' 2>`$null`n`$contract = " }
        @{ Name = 'a bare value with only the error stream redirected'; Rule = 'agent-output'; Find = '$contract = '; Replace = "'x' 2>`$null`n`$contract = " }
        @{ Name = 'Write-Warning with only the error stream redirected'; Rule = 'agent-output'; Find = '$contract = '; Replace = "Write-Warning 'x' 2>`$null`n`$contract = " }
        @{ Name = 'Write-Warning merged into printed output'; Rule = 'agent-output'; Find = '$contract = '; Replace = "Write-Warning 'x' 3>&1`n`$contract = " }
        @{ Name = 'Write-Warning in an assignment'; Rule = 'agent-output'; Find = '$contract = '; Replace = "`$w = Write-Warning 'x'`n`$contract = " }
        @{ Name = 'a -join value at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "-join (1, 2)`n`$contract = " }
        @{ Name = 'a -not value at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "-not `$Apply`n`$contract = " }
        @{ Name = 'an import path in single quotes'; Rule = 'agent-contract'; Find = '(Join-Path -Path $PSScriptRoot -ChildPath ''../../Modules/AgentContract/AgentContract.psd1'')'; Replace = '''$PSScriptRoot/../../Modules/AgentContract/AgentContract.psd1''' }
        @{ Name = 'no SupportsShouldProcess'; Rule = 'agent-parameter'; Find = '(SupportsShouldProcess)'; Replace = '()' }
        @{ Name = 'SupportsShouldProcess set to false'; Rule = 'agent-parameter'; Find = 'SupportsShouldProcess'; Replace = 'SupportsShouldProcess = $false' }
        @{ Name = 'no -Describe'; Rule = 'agent-parameter'; Find = '[switch]$Describe'; Replace = '[switch]$Other' }
        @{ Name = 'a -Describe that is not a switch'; Rule = 'agent-parameter'; Find = '[switch]$Describe'; Replace = '[string]$Describe' }
        @{ Name = 'no -Apply'; Rule = 'agent-parameter'; Find = '[switch]$Apply'; Replace = '[switch]$Other' }
        @{ Name = 'no -PlanToken'; Rule = 'agent-parameter'; Find = '[string]$PlanToken'; Replace = '[string]$Other' }
        @{ Name = 'Write-Host in a script block'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) Write-Host ''x''' }
        @{ Name = 'a module-qualified Write-Host'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) Microsoft.PowerShell.Utility\Write-Host ''x''' }
        @{ Name = 'Out-Host'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) $Value | Out-Host' }
        @{ Name = 'Out-Default'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) $Value | Out-Default' }
        @{ Name = '[Console]::WriteLine'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) [Console]::WriteLine(''x'')' }
        @{ Name = '[Console]::Out'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) $null = [System.Console]::Out' }
        @{ Name = '$Host.UI'; Rule = 'agent-output'; Find = 'param($Value)'; Replace = 'param($Value) $Host.UI.WriteLine(''x'')' }
        @{ Name = 'Write-Output at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "Write-Output 'x'`n`$contract = " }
        @{ Name = 'Write-Warning in a branch at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "if (`$Path) { Write-Warning 'x' }`n`$contract = " }
        @{ Name = 'a bare value at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "'x'`n`$contract = " }
        @{ Name = 'a bare value in a branch at script level'; Rule = 'agent-output'; Find = '$contract = '; Replace = "if (`$Path) { `$Path }`n`$contract = " }
        @{ Name = 'ConvertTo-Json without -Depth'; Rule = 'agent-json-depth'; Find = 'param($Value)'; Replace = 'param($Value) $null = $Value | ConvertTo-Json -Compress' }
    ) {
        @(Get-AgentRule -Find $Find -Replace $Replace | Sort-Object -Unique) | Should -Be @($Rule)
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'a warning in a script block'; Find = 'param($Value)'; Replace = 'param($Value) Write-Warning ''x''' }
        @{ Name = 'Write-Output in a script block'; Find = 'param($Value)'; Replace = 'param($Value) Write-Output $Value' }
        @{ Name = 'Write-Output in a function'; Find = '$contract = '; Replace = "function Get-Probe { Write-Output 'x' }`n`$contract = " }
        @{ Name = 'captured values at script level'; Find = '$contract = '; Replace = "`$a = if (`$Path) { 'x' }; `$b = Write-Output 'x'; Set-Variable -Name c -Value `"`$(`$Path)`"`n`$contract = " }
        @{ Name = 'a return in a script block and in a function'; Find = '$contract = '; Replace = "function Get-Probe { return 1 }; 1 | ForEach-Object { return }`n`$contract = " }
        @{ Name = '[void] and a method call at script level'; Find = '$contract = '; Replace = "`$list = [System.Collections.ArrayList]::new(); [void]`$list.Add(1); `$list.Clear()`n`$contract = " }
        @{ Name = 'values that go somewhere else'; Find = '$contract = '; Replace = "'x' > `$null; 'x' | Out-Null; Write-Output 'x' | Out-Null; Write-Output 'x' > `$null; Set-Variable -Name d -Value (Write-Output 'x'); Set-Variable -Name e -Value @('x')`n`$contract = " }
        @{ Name = 'ForEach-Object that feeds a command'; Find = '$contract = '; Replace = "1..2 | ForEach-Object { `"x`$_`" } | Out-Null`n`$contract = " }
        @{ Name = 'a discarded warning at script level'; Find = '$contract = '; Replace = "Write-Warning 'x' 3>`$null`n`$contract = " }
        @{ Name = 'a splatted ConvertTo-Json'; Find = 'param($Value)'; Replace = 'param($Value) $o = @{ Depth = 5 }; $null = $Value | ConvertTo-Json @o' }
        @{ Name = 'an import path in separate parts'; Find = '-Path $PSScriptRoot -ChildPath ''../../Modules/AgentContract/AgentContract.psd1'''; Replace = '$PSScriptRoot ''..'' ''..'' ''Modules'' ''AgentContract'' ''AgentContract.psd1''' }
        @{ Name = 'an import path with -Resolve'; Find = 'AgentContract.psd1'')'; Replace = 'AgentContract.psd1'' -Resolve)' }
        @{ Name = 'an import path with braces'; Find = '(Join-Path -Path $PSScriptRoot -ChildPath ''../../Modules/AgentContract/AgentContract.psd1'')'; Replace = '"${PSScriptRoot}/../../Modules/AgentContract/AgentContract.psd1"' }
        @{ Name = 'warnings that go somewhere else'; Find = '$contract = '; Replace = "Write-Warning 'x' *>`$null; `$w = Write-Warning 'x' 3>&1; & { Write-Warning 'x' } 3>`$null`n`$contract = " }
        @{ Name = 'a warning merged into discarded output'; Find = '$contract = '; Replace = "Write-Warning 'x' 3>&1 > `$null`n`$contract = " }
        @{ Name = 'SupportsShouldProcess set to true in parentheses'; Find = 'SupportsShouldProcess'; Replace = 'SupportsShouldProcess = ($true)' }
        @{ Name = 'an import through the ipmo alias'; Find = 'Import-Module -Name'; Replace = 'ipmo -Name' }
        @{ Name = 'a decrement at script level'; Find = '$contract = '; Replace = "`$i = 0; `$i--; ++`$i`n`$contract = " }
        @{ Name = 'an increment at script level'; Find = '$contract = '; Replace = "`$i = 0; `$i++`n`$contract = " }
        @{ Name = 'ConvertTo-Json with -Depth'; Find = 'param($Value)'; Replace = 'param($Value) $null = $Value | ConvertTo-Json -Depth 5' }
        @{ Name = 'SupportsShouldProcess set to true'; Find = 'SupportsShouldProcess'; Replace = 'SupportsShouldProcess = $true' }
        @{ Name = 'an import path in one string'; Find = '(Join-Path -Path $PSScriptRoot -ChildPath ''../../Modules/AgentContract/AgentContract.psd1'')'; Replace = '"$PSScriptRoot\..\..\Modules\AgentContract\AgentContract.psd1"' }
        @{ Name = 'a banned command in a comment and a string'; Find = 'param($Value)'; Replace = "param(`$Value) `$null = 'Write-Host x' # Write-Host x`n" }
        @{ Name = 'a suppressed finding'; Find = 'param($Value)'; Replace = "param(`$Value)`n# pattern-ok: agent-json-depth the value is flat`n`$null = `$Value | ConvertTo-Json`n" }
    ) {
        Get-AgentRule -Find $Find -Replace $Replace | Should -BeNullOrEmpty
    }

    It 'accepts an import in the begin block' {
        $text = $script:AgentScript.Replace('Set-StrictMode', "begin {`nSet-StrictMode").Replace('3>$null', "3>`$null`n}`nend {") + '}'
        Get-PatternFixtureFinding -Text $text | Should -BeNullOrEmpty
    }

    It 'accepts the contract call in the process block' {
        $text = $script:AgentScript.Replace('Set-StrictMode', "begin {`nSet-StrictMode").Replace('Invoke-AgentContract @contract', "}`nprocess {`nInvoke-AgentContract @contract`n}")
        Get-PatternFixtureFinding -Text $text | Should -BeNullOrEmpty
    }

    It 'reads a marker on a last line with no line end' {
        Get-PatternFixtureFinding -Text '# agent-callable' | ForEach-Object { $_.Rule } | Should -Contain 'agent-requires'
    }

    It 'does not apply the rules to an unmarked script' {
        Get-PatternFixtureFinding -Text "Write-Warning 'x'; 'x' | ConvertTo-Json" | Should -BeNullOrEmpty
    }

    It 'does not apply the rules to test code' {
        Get-AgentRule -Find "# agent-callable`n" -Replace '' -IsTest $true | Should -BeNullOrEmpty
    }

    It 'fails the gate until the script is fixed' {
        $path = 'Admin/Demo/New-ProjectFolder.ps1'
        $repository = New-PatternRepository -Files @{ $path = $script:AgentScript.Replace('[switch]$Describe', '[switch]$Other') }
        $host7 = (Get-Process -Id $PID).Path

        $output = (& $host7 -NoProfile -File $script:Checker -Root $repository) -join "`n"
        $LASTEXITCODE | Should -Be 1
        $output | Should -Match ([regex]::Escape($path) + ':2 agent-parameter ')

        [System.IO.File]::WriteAllText((Join-Path -Path $repository -ChildPath $path), $script:AgentScript)
        $null = & $host7 -NoProfile -File $script:Checker -Root $repository
        $LASTEXITCODE | Should -Be 0
    }
}
