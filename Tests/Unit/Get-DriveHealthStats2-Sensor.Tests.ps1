#Requires -Version 5.1
# Pester tests for Sensors/Get-DriveHealthStats2-Sensor.ps1
# The sensor only reads the artifact written by the Export-DriveHealthStats2 package. Behavior
# tests point the client directory at the per-test drive and mock the file read for the
# unreadable case; the inlined functions are extracted with Get-ScriptFunctionDefinition.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

Describe 'Get-DriveHealthStats2Row' {
    BeforeEach {
        # Point the client directory at a fresh per-test folder; $TestDrive persists across tests,
        # so each test gets its own directory and cannot see another test's artifact.
        $script:clientDir = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        $script:artifact = Join-Path $script:clientDir 'Tools\DriveHealthStats2\drive-health.txt'
    }

    It 'echoes a good artifact byte for byte' {
        $null = New-Item -Path (Split-Path $script:artifact) -ItemType Directory -Force
        $lines = @('C:|Disk0|S0|100|99|98|97|96', 'D:|Disk1|S1|90||||')
        Set-Content -LiteralPath $script:artifact -Value $lines
        @(Get-DriveHealthStats2Row) | Should -Be $lines
    }

    It 'returns one error row naming the registry value when the client directory is missing' {
        Mock Get-DriveHealthClientDirectory { }
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Be "Drive health could not be read|Sensor error|Tanium Client directory was not found; the 'Path' value under 'HKLM:\SOFTWARE\Tanium\Tanium Client' is missing|||||"
    }

    It 'returns one error row when the artifact is missing' {
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Be 'Drive health could not be read|Sensor error|drive health data has not been collected; run the Export-DriveHealthStats2 package|||||'
    }

    It 'returns one error row when the artifact is empty' {
        $null = New-Item -Path (Split-Path $script:artifact) -ItemType Directory -Force
        $null = New-Item -Path $script:artifact -ItemType File -Force
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Be 'Drive health could not be read|Sensor error|drive health data is empty; run the Export-DriveHealthStats2 package|||||'
    }

    It 'returns one error row with the exception message when the artifact is unreadable' {
        $null = New-Item -Path (Split-Path $script:artifact) -ItemType Directory -Force
        Set-Content -LiteralPath $script:artifact -Value 'C:|Disk0|S0|100|99|98|97|96'
        Mock Read-DriveHealthArtifactLines { throw 'access denied' }
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Be 'Drive health could not be read|Sensor error|drive health data could not be read: access denied|||||'
    }

    It 'returns one error row when the artifact is stale' {
        $null = New-Item -Path (Split-Path $script:artifact) -ItemType Directory -Force
        Set-Content -LiteralPath $script:artifact -Value 'C:|Disk0|S0|100|99|98|97|96'
        [System.IO.File]::SetLastWriteTimeUtc($script:artifact, (Get-Date).ToUniversalTime().AddHours(-30))
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Be 'Drive health could not be read|Sensor error|drive health data is stale; run the Export-DriveHealthStats2 package|||||'
    }

    It 'returns one error row when a line is malformed' {
        $null = New-Item -Path (Split-Path $script:artifact) -ItemType Directory -Force
        Set-Content -LiteralPath $script:artifact -Value @('C:|Disk0|S0|100|99|98|97|96', 'C:|broken|row')
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Be 'Drive health could not be read|Sensor error|drive health data is malformed; a line does not split into eight pipe-delimited fields|||||'
    }
}

Describe 'Get-DriveHealthStats2-Sensor.ps1' {
    BeforeAll {
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
    }

    It 'requires Windows PowerShell 5.1 and enables strict mode 3.0' {
        $script:Ast.Extent.Text | Should -Match '(?m)^#Requires -Version 5\.1'

        $strictMode = @(
            $script:Ast.EndBlock.Statements |
                Where-Object { $_ -is [System.Management.Automation.Language.PipelineAst] } |
                ForEach-Object { $_.PipelineElements } |
                Where-Object { $_ -is [System.Management.Automation.Language.CommandAst] -and $_.GetCommandName() -eq 'Set-StrictMode' }
        )
        $strictMode.Count | Should -Be 1
        $strictMode[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ConstantExpressionAst] -and $_.Extent.Text -eq '3.0' } | Should -Not -BeNullOrEmpty
    }

    It 'ends with a single top-level exit 0 (a handled error row exits 0)' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $exit = @($topLevel | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true) })
        $exit.Count | Should -Be 1
        $exit[0].Pipeline.Extent.Text | Should -Be '0'
    }

    It 'calls Get-DriveHealthStats2Row and then exits 0 as its last two statements' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $topLevel.Count | Should -Be 3
        $rowCall = $topLevel[1]
        $rowCall | Should -BeOfType [System.Management.Automation.Language.PipelineAst]
        @($rowCall.PipelineElements |
            Where-Object { $_ -is [System.Management.Automation.Language.CommandAst] } |
            ForEach-Object { $_.GetCommandName() }) | Should -Contain 'Get-DriveHealthStats2Row'
        $topLevel[2] | Should -BeOfType [System.Management.Automation.Language.ExitStatementAst]
        $topLevel[2].Pipeline.Extent.Text | Should -Be '0'
    }

    It 'uses no Write-Host' {
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Host' }, $true)) |
            Should -BeNullOrEmpty
    }

    It 'has no empty catch block' {
        $catchBlocks = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))
        foreach ($catch in $catchBlocks) {
            @($catch.Body.Statements).Count | Should -BeGreaterThan 0 -Because 'an empty catch is forbidden'
        }
    }

    It 'never launches powershell.exe or another PowerShell' {
        $Names = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $Strings = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) | ForEach-Object { $_.Value })
        $Names + $Strings | Where-Object { $_ -match 'powershell(\.exe)?$|pwsh|sysnative' } | Should -BeNullOrEmpty
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -ne 'Unknown' }, $true)) | Should -BeNullOrEmpty
    }

    It 'makes no CIM, process, command-lookup or write call' {
        $forbidden = 'Get-CimInstance', 'Start-Process', 'Get-Command', 'Set-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Move-Item'
        foreach ($name in $forbidden) {
            @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $name }, $true)).Count |
                Should -Be 0 -Because "$name must not appear in a read-only sensor"
        }
        $script:Ast.Extent.Text | Should -Not -Match 'System\.Diagnostics\.Process'
        $script:Ast.Extent.Text | Should -Not -Match '\[System\.IO\.File\]::Write'
    }

    It 'reads the artifact from the documented Tanium Client path' {
        $script:Ast.Extent.Text | Should -Match 'Tools\\DriveHealthStats2\\drive-health\.txt'
        $script:Ast.Extent.Text | Should -Match 'HKLM:\\SOFTWARE\\Tanium\\Tanium Client'
    }

    It 'documents the 26-hour staleness limit in one place' {
        $script:Ast.Extent.Text | Should -Match 'MaxAgeHours = 26'
    }
}
