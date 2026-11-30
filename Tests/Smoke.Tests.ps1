#Requires -Version 5.1
# Smoke test for every tracked .ps1 and .psm1 file. Files are parsed and analyzed only; nothing
# is dot-sourced or executed. Issue #35.
#
# "Parses on Windows PowerShell 5.1 and PowerShell 7" is checked in two layers, so the claim
# holds even on a machine that has only one of the two:
#   1. Real parse on the host running the test, through Get-ScriptParseResult (the engine's own
#      parser). The two CI legs (#33) run this on 5.1 and on 7, so each edition is covered by
#      its own grammar.
#   2. PSScriptAnalyzer PSUseCompatibleSyntax with TargetVersions 5.1 and 7.0. It flags syntax
#      the other edition cannot parse (a ternary or pipeline chain from 7 on a 5.1 target), so a
#      single-host run still catches a cross-edition break.
# Layer 2 needs PSScriptAnalyzer 1.23.0, the version Tests/Install-TestDependencies.ps1 pins; the
# test fails loudly when it is missing rather than skipping.
# Each check has a planted fixture that it must flag, so a check cannot silently stop working.

BeforeDiscovery {
    $root = Split-Path -Parent $PSScriptRoot
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw 'git is not on PATH. Tests/Smoke.Tests.ps1 needs git ls-files to list tracked scripts.'
    }
    # -z stops git quoting names; :(icase) also matches upper-case extensions.
    $raw = & git -C $root ls-files -z -- ':(icase)*.ps1' ':(icase)*.psm1'
    if ($LASTEXITCODE -ne 0) {
        throw "git ls-files failed with exit code $LASTEXITCODE in '$root'."
    }
    $script:files = foreach ($relative in (($raw -join '') -split "`0" | Where-Object { $_ })) {
        @{ RelativePath = $relative }
    }
}

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    # Exact pin, the same version CI installs; an absent module is an error, not a skip.
    Import-Module PSScriptAnalyzer -RequiredVersion 1.23.0 -ErrorAction Stop

    $script:compatSettings = @{
        IncludeRules = @('PSUseCompatibleSyntax')
        Rules        = @{
            PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1', '7.0') }
        }
    }

    # Returns one string per finding; empty when the file is compatible with 5.1 and 7.0.
    function Get-SyntaxCompatibilityProblem {
        param([Parameter(Mandatory)][string]$Path)
        $findings = @(Invoke-ScriptAnalyzer -Path $Path -Settings $script:compatSettings)
        foreach ($finding in $findings) {
            "line $($finding.Line): $($finding.RuleName): $($finding.Message)"
        }
    }
}

Describe 'Smoke: tracked script list' {
    It 'finds tracked scripts to check' {
        @($script:files).Count | Should -BeGreaterThan 0 -Because 'git ls-files returned no .ps1 or .psm1 files, so the smoke test checked nothing'
    }
}

Describe 'Smoke: <RelativePath>' -ForEach $script:files {
    BeforeAll {
        $script:fullPath = Join-Path (Split-Path -Parent $PSScriptRoot) $RelativePath
    }

    It 'parses with no syntax errors on this host' {
        $parse = Get-ScriptParseResult -Path $script:fullPath
        $parse.ErrorCount | Should -Be 0 -Because ($parse.Errors -join '; ')
    }

    It 'uses only syntax that both Windows PowerShell 5.1 and PowerShell 7 accept' {
        @(Get-SyntaxCompatibilityProblem -Path $script:fullPath) | Should -BeNullOrEmpty
    }
}

Describe 'Smoke: detection on planted fixtures' {
    BeforeAll {
        $script:fixtureDir = Join-Path $TestDrive 'smoke'
        $null = New-Item -ItemType Directory -Path $script:fixtureDir
        $script:badSyntax = Join-Path $script:fixtureDir 'BadSyntax.ps1'
        $script:sevenOnly = Join-Path $script:fixtureDir 'SevenOnly.ps1'
        $script:clean = Join-Path $script:fixtureDir 'Clean.ps1'
        # Unclosed brace and an unterminated string: a syntax error on every edition.
        Set-Content -LiteralPath $script:badSyntax -Value "function Get-Thing {`n    'unterminated`n"
        # Ternary operator: valid on 7, a parse error on 5.1; the compatibility rule must flag it
        # on either host.
        Set-Content -LiteralPath $script:sevenOnly -Value '$value = $true ? 1 : 2'
        Set-Content -LiteralPath $script:clean -Value "function Get-Thing {`n    'ok'`n}"
    }

    It 'the parse check flags a script with a syntax error' {
        $parse = Get-ScriptParseResult -Path $script:badSyntax
        $parse.ErrorCount | Should -BeGreaterThan 0
    }

    It 'the parse check passes a clean script' {
        (Get-ScriptParseResult -Path $script:clean).ErrorCount | Should -Be 0
    }

    It 'the compatibility check flags syntax that Windows PowerShell 5.1 cannot parse' {
        @(Get-SyntaxCompatibilityProblem -Path $script:sevenOnly).Count | Should -BeGreaterThan 0
    }

    It 'the compatibility check passes a clean script' {
        @(Get-SyntaxCompatibilityProblem -Path $script:clean) | Should -BeNullOrEmpty
    }
}
