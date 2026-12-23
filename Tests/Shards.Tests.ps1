#Requires -Version 5.1
# Pester shard coverage check for Tests/shards.psd1 (issue #212).
# The two CI Pester legs run as shards whose explicit path lists live in Tests/shards.psd1. This
# test asserts that every Tests/**/*.Tests.ps1 is listed in exactly one shard and that every
# listed path is a test file under Tests/, so a new test file cannot silently fall out of CI.
# It also asserts that the hand-written `shard:` matrix of each Pester leg in
# .github/workflows/test.yml names exactly the shards in Tests/shards.psd1, so a new shard
# cannot be defined without running. This file is not listed in a shard: the workflow runs it
# in every shard.
# Each check has a planted fixture that it must flag, so a check cannot silently stop working.

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $script:shardData = Import-PowerShellDataFile -Path (Join-Path $script:repoRoot 'Tests/shards.psd1')
    $script:shardList = @($script:shardData.Shards)
    $script:selfPath = 'Tests/Shards.Tests.ps1'
    $script:workflowText = [System.IO.File]::ReadAllText((Join-Path $script:repoRoot '.github/workflows/test.yml'))

    # Returns every Tests/**/*.Tests.ps1 path relative to the repo root with forward slashes.
    function Get-RepositoryTestPath {
        param([Parameter(Mandatory)][string]$Root)
        $testsDir = Join-Path -Path $Root -ChildPath 'Tests'
        @(Get-ChildItem -LiteralPath $testsDir -Recurse -File -Filter '*.Tests.ps1' | ForEach-Object {
                $_.FullName.Substring($Root.Length + 1).Replace('\', '/')
            } | Sort-Object)
    }

    # Normalizes a shard path to the repository-relative form used by Get-RepositoryTestPath.
    function ConvertTo-ShardPath {
        param([Parameter(Mandatory)][string]$Path)
        $normalized = $Path.Replace('\', '/')
        if ($normalized.StartsWith('./')) { $normalized = $normalized.Substring(2) }
        $normalized
    }

    # Returns one problem per missing, duplicate or unknown test path. Pure.
    function Get-ShardCoverageProblem {
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$TestPath,
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ShardPath
        )
        $normalizedShard = @($ShardPath | ForEach-Object { ConvertTo-ShardPath -Path $_ })
        $missing = @($TestPath | Where-Object { $_ -cne $script:selfPath -and $_ -cnotin $normalizedShard })
        foreach ($path in $missing) { "missing: $path" }

        $seen = New-Object 'System.Collections.Generic.Dictionary[string, int]' ([System.StringComparer]::Ordinal)
        foreach ($path in $normalizedShard) {
            if ($seen.ContainsKey($path)) { $seen[$path]++ } else { $seen[$path] = 1 }
        }
        foreach ($path in @($seen.Keys | Sort-Object)) {
            if ($seen[$path] -gt 1) { "duplicate: $path" }
        }

        $unknown = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($path in $normalizedShard) {
            if ($path -ceq $script:selfPath) { continue }
            if ($TestPath -cnotcontains $path) { $null = $unknown.Add($path) }
        }
        foreach ($path in @($unknown | Sort-Object)) { "unknown: $path" }

        if ($normalizedShard -ccontains $script:selfPath) { "self-listed: $script:selfPath already runs in every shard" }
    }

    # Returns the names in each flow-style `shard: [a, b]` matrix line of a workflow, one array
    # per line, in file order. Pure. A block-style list is not recognized, so it shows up as a
    # missing matrix rather than passing unchecked.
    function Get-WorkflowShardMatrix {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        foreach ($line in ($Text -split "`n")) {
            $match = [regex]::Match($line.TrimEnd("`r"), '^\s*shard:\s*\[([^\]]*)\]\s*(#.*)?$')
            if ($match.Success) {
                , @($match.Groups[1].Value -split ',' | ForEach-Object { $_.Trim().Trim("'").Trim('"') } | Where-Object { $_ })
            }
        }
    }

    # Returns one problem per workflow matrix that does not name exactly the shard names. Pure.
    function Get-ShardMatrixProblem {
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Matrix,
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ShardName,
            [Parameter(Mandatory)][int]$ExpectedMatrixCount
        )
        if ($Matrix.Count -ne $ExpectedMatrixCount) {
            "matrix count: expected $ExpectedMatrixCount shard matrix lines, found $($Matrix.Count)"
        }
        for ($i = 0; $i -lt $Matrix.Count; $i++) {
            $names = @($Matrix[$i])
            foreach ($name in @($ShardName | Where-Object { $_ -cnotin $names })) { "matrix ${i}: shard '$name' never runs" }
            foreach ($name in @($names | Where-Object { $_ -cnotin $ShardName })) { "matrix ${i}: '$name' is not a shard in Tests/shards.psd1" }
        }
    }

    # Returns one problem per PowerShell7Only entry that is in no shard or that Windows PowerShell
    # could run. Takes the first lines of each file as text, so it is pure.
    function Get-PowerShell7OnlyProblem {
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ShardPath,
            [Parameter(Mandatory)][hashtable]$Text
        )
        foreach ($path in $Text.Keys) {
            if ($ShardPath -cnotcontains $path) { "not in a shard: $path" }
            if ($Text[$path] -notmatch '\A#Requires -Version 7\.\d+\r?\n') { "does not start with #Requires -Version 7.x: $path" }
        }
    }
}

Describe 'Pester shards: Tests/shards.psd1' {
    It 'defines at least one shard' {
        $script:shardList.Count | Should -BeGreaterThan 0 -Because 'an empty shard list would leave every test out of CI'
    }

    It 'gives every shard a unique name and at least one path' {
        $importedNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($shard in $script:shardList) {
            [string]::IsNullOrWhiteSpace([string]$shard.Name) | Should -BeFalse -Because 'every shard needs a name for the workflow matrix'
            $importedNames.Add([string]$shard.Name) | Should -BeTrue -Because "shard name '$($shard.Name)' must be unique"
            @($shard.Paths).Count | Should -BeGreaterThan 0 -Because "shard '$($shard.Name)' lists no test paths"
        }
    }

    It 'lists every Tests/**/*.Tests.ps1 in exactly one shard' {
        $testPaths = @(Get-RepositoryTestPath -Root $script:repoRoot)
        $testPaths.Count | Should -BeGreaterThan 0 -Because 'no test files were found under Tests/'
        $shardPaths = @($script:shardList | ForEach-Object { @($_.Paths) })
        $problem = @(Get-ShardCoverageProblem -TestPath $testPaths -ShardPath $shardPaths)
        $problem | Should -BeNullOrEmpty -Because ('Tests/shards.psd1 must list every test file once: ' + ($problem -join '; '))
    }

    It 'names exactly the Tests/shards.psd1 shards in both workflow Pester matrices' {
        $matrix = @(Get-WorkflowShardMatrix -Text $script:workflowText)
        $names = @($script:shardList | ForEach-Object { [string]$_.Name })
        $problem = @(Get-ShardMatrixProblem -Matrix $matrix -ShardName $names -ExpectedMatrixCount 2)
        $problem | Should -BeNullOrEmpty -Because ('.github/workflows/test.yml must run every shard on both legs: ' + ($problem -join '; '))
    }

    It 'leaves only tests that need PowerShell 7 out of the Windows PowerShell 5.1 leg' {
        $text = @{}
        foreach ($path in @($script:shardData.PowerShell7Only)) { $text[$path] = [System.IO.File]::ReadAllText((Join-Path $script:repoRoot $path)) }
        $problem = @(Get-PowerShell7OnlyProblem -ShardPath @($script:shardList | ForEach-Object { @($_.Paths) }) -Text $text)
        $problem | Should -BeNullOrEmpty
    }

    Context 'detection on planted fixtures' {
        It 'flags a PowerShell7Only entry that is in no shard' {
            Get-PowerShell7OnlyProblem -ShardPath @('./Tests/A.Tests.ps1') -Text @{ './Tests/B.Tests.ps1' = "#Requires -Version 7.4`n" } |
                Should -Be 'not in a shard: ./Tests/B.Tests.ps1'
        }

        It 'flags a PowerShell7Only entry that Windows PowerShell could run' {
            Get-PowerShell7OnlyProblem -ShardPath @('./Tests/A.Tests.ps1') -Text @{ './Tests/A.Tests.ps1' = "#Requires -Version 5.1`n" } |
                Should -Be 'does not start with #Requires -Version 7.x: ./Tests/A.Tests.ps1'
        }

        It 'flags a test file that is in no shard' {
            Get-ShardCoverageProblem -TestPath @('Tests/A.Tests.ps1', 'Tests/Unit/B.Tests.ps1') -ShardPath @('./Tests/A.Tests.ps1') |
                Should -Contain 'missing: Tests/Unit/B.Tests.ps1'
        }

        It 'flags a test file listed in two shards' {
            Get-ShardCoverageProblem -TestPath @('Tests/A.Tests.ps1') -ShardPath @('./Tests/A.Tests.ps1', 'Tests/A.Tests.ps1') |
                Should -Contain 'duplicate: Tests/A.Tests.ps1'
        }

        It 'flags a shard path that is not a test file under Tests' {
            Get-ShardCoverageProblem -TestPath @('Tests/A.Tests.ps1') -ShardPath @('./Tests/A.Tests.ps1', './Tests/Gone.Tests.ps1') |
                Should -Contain 'unknown: Tests/Gone.Tests.ps1'
        }

        It 'does not require the coverage test itself to be listed' {
            Get-ShardCoverageProblem -TestPath @('Tests/A.Tests.ps1', 'Tests/Shards.Tests.ps1') -ShardPath @('./Tests/A.Tests.ps1') |
                Should -BeNullOrEmpty
        }

        It 'flags the coverage test when it is listed in a shard' {
            Get-ShardCoverageProblem -TestPath @('Tests/A.Tests.ps1', 'Tests/Shards.Tests.ps1') -ShardPath @('./Tests/A.Tests.ps1', './Tests/Shards.Tests.ps1') |
                Should -Contain 'self-listed: Tests/Shards.Tests.ps1 already runs in every shard'
        }

        It 'reads flow-style matrices with CRLF endings, quotes and a trailing comment' {
            $text = "jobs:`r`n  a:`r`n    strategy:`r`n      matrix:`r`n        shard: [one, 'two', `"three`"] # legs`r`n          PESTER_SHARD: x`r`n"
            $matrix = @(Get-WorkflowShardMatrix -Text $text)
            $matrix.Count | Should -Be 1
            @($matrix[0]) | Should -Be @('one', 'two', 'three')
        }

        It 'flags a shard that a workflow matrix leaves out' {
            Get-ShardMatrixProblem -Matrix @(, @('a')) -ShardName @('a', 'extra') -ExpectedMatrixCount 1 |
                Should -Contain "matrix 0: shard 'extra' never runs"
        }

        It 'flags a matrix name that is not a shard' {
            Get-ShardMatrixProblem -Matrix @(, @('a', 'gone')) -ShardName @('a') -ExpectedMatrixCount 1 |
                Should -Contain "matrix 0: 'gone' is not a shard in Tests/shards.psd1"
        }

        It 'flags a missing matrix line, as when a matrix is written as a block list' {
            $text = "      matrix:`n        shard:`n          - a`n"
            $matrix = @(Get-WorkflowShardMatrix -Text $text)
            Get-ShardMatrixProblem -Matrix $matrix -ShardName @('a') -ExpectedMatrixCount 2 |
                Should -Contain 'matrix count: expected 2 shard matrix lines, found 0'
        }

        It 'passes when every listed test file appears once with either slash style' {
            $problem = @(Get-ShardCoverageProblem -TestPath @('Tests/A.Tests.ps1', 'Tests/Unit/B.Tests.ps1') -ShardPath @('./Tests/A.Tests.ps1', 'Tests\Unit\B.Tests.ps1'))
            $problem | Should -BeNullOrEmpty
        }
    }
}
