#Requires -Version 5.1
# Pester tests for parseCBSLOG-Package.ps1. The environment lookups are mocked; the script body is
# never run in this process, only its functions.

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
    $script:ScriptAst = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
}

Describe 'parseCBSLOG-Package.ps1 Tests' {
    It 'Should parse without errors and without being run' {
        $parse = Get-ScriptParseResult -Path $script:Target.Path
        $parse.ErrorCount | Should -Be 0 -Because ($parse.Errors -join '; ')
    }

    It 'declares an optional OutputPath and SupportsShouldProcess, so an old call binds' {
        $script:ScriptAst.ParamBlock.Parameters.Name.VariablePath.UserPath | Should -Be @('OutputPath')
        $script:ScriptAst.ParamBlock.Parameters[0].Attributes.Where({ $_.TypeName.Name -eq 'Parameter' }) | Should -BeNullOrEmpty
        $script:ScriptAst.ParamBlock.Attributes.TypeName.Name | Should -Contain 'CmdletBinding'
    }
}

Describe 'Resolve-SupportFolder' {
    BeforeEach {
        Mock Get-EnvironmentValue { switch ("$Target/$Name") { 'Machine/SUPPORT_LOGS_PATH' { 'C:\Support\Logs' } 'Machine/TEMP' { 'C:\Windows\Temp' } 'Process/TEMP' { 'C:\Profile\Temp' } } }
        Mock Test-RunningAsSystem { $false }
    }

    It 'uses the parameter over a conflicting machine variable' {
        Resolve-SupportFolder -Path 'C:\Mine\out' -VariableName SUPPORT_LOGS_PATH | Should -Be 'C:\Mine\out'
    }

    It 'uses the machine variable over a conflicting process value, requesting Machine scope' {
        Resolve-SupportFolder -VariableName SUPPORT_LOGS_PATH | Should -Be 'C:\Support\Logs'
        Should -Invoke Get-EnvironmentValue -Times 1 -Exactly -ParameterFilter { $Name -eq 'SUPPORT_LOGS_PATH' -and $Target -eq 'Machine' }
    }

    It 'uses the user TEMP when the machine variable is unset or blank' -ForEach @(@{ Value = $null }, @{ Value = '' }, @{ Value = '  ' }) {
        $script:MachineValue = $Value
        Mock Get-EnvironmentValue { if ($Name -eq 'TEMP') { 'C:\Profile\Temp' } else { $script:MachineValue } }
        Resolve-SupportFolder -VariableName SUPPORT_LOGS_PATH | Should -Be 'C:\Profile\Temp'
    }

    It 'uses the machine TEMP, not the process TEMP, when running as SYSTEM' {
        Mock Get-EnvironmentValue { if ($Name -eq 'TEMP' -and $Target -eq 'Machine') { 'C:\Windows\Temp' } elseif ($Name -eq 'TEMP') { 'C:\Windows\system32\config\systemprofile\Temp' } }
        Mock Test-RunningAsSystem { $true }
        Resolve-SupportFolder -VariableName SUPPORT_LOGS_PATH | Should -Be 'C:\Windows\Temp'
    }

    It 'throws when no folder can be chosen' {
        Mock Get-EnvironmentValue { $null }
        { Resolve-SupportFolder -VariableName SUPPORT_LOGS_PATH } | Should -Throw '*No output folder*'
    }
}

Describe 'Invoke-CbsLogParse' {
    BeforeEach {
        $script:Log = Join-Path $TestDrive 'CBS.log'
        Set-Content -LiteralPath $script:Log -Value @(
            '2024-05-01 10:00:00, Info                  CSI    00000001 [SR] Verifying 100 components'
            '2024-05-01 10:00:01, Info                  CSI    00000002 nothing to see here'
        )
        $script:Out = Join-Path $TestDrive "out[1]-$([guid]::NewGuid().ToString('N'))"
        Mock Test-RunningAsSystem { $false }
    }

    It 'fails with a nonzero exit and writes no CSV when -Confirm cannot prompt' {
        $child = @'
param($ScriptPath, $Out, $Log)
$ErrorActionPreference = 'Stop'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Test-RunningAsSystem { $false }
Invoke-CbsLogParse -OutputPath $Out -CbsLogPath $Log -Confirm
'@
        $childPath = Join-Path $TestDrive 'confirm-child.ps1'
        Set-Content -LiteralPath $childPath -Value $child
        $exe = (Get-Process -Id $PID).Path
        $ErrorActionPreference = 'Continue'
        $null = & $exe -NoProfile -NonInteractive -File $childPath $script:Target.Path $script:Out $script:Log 2>&1
        $LASTEXITCODE | Should -Not -Be 0
        Test-Path -LiteralPath (Join-Path $script:Out 'parsedcbs.csv') | Should -BeFalse
    }

    It 'writes parsedcbs.csv with its columns to the OutputPath parameter, creating a bracketed folder literally' {
        Invoke-CbsLogParse -OutputPath $script:Out -CbsLogPath $script:Log
        $rows = @(Import-Csv -LiteralPath (Join-Path $script:Out 'parsedcbs.csv'))
        $rows.Count | Should -Be 1
        $rows[0].PSObject.Properties.Name | Should -Be @('DateTime', 'LogLevel', 'Source', 'ResultString')
        $rows[0].ResultString | Should -Be 'No SFC Repairs or Corruption Found'
    }

    It 'writes one row per repair line, in log order, with the parsed columns' {
        Set-Content -LiteralPath $script:Log -Value @(
            '2024-05-01 10:00:00, Info                  CSI    00000001 [SR] Verifying 100 components'
            '2024-05-01 10:00:01, Info                  CSI    00000002 [SR] Repairing 1 components'
            '2024-05-01 10:00:02, Info                  CSI    00000003 [SR] Repairing 10 components'
            '2024-05-01 10:00:03, Info                  CSI    00000004 [SR] Cannot repair member file [l:10]"x.dll"'
            '2024-05-01 10:00:04, Error                 CBS    00000005 [SR] Repairing corrupted file x'
            '2024-05-01 10:00:05, Info                  CSI    00000006 [SR] Repaired file x'
            '2024-05-01 10:00:06, Info                  CSI    00000007 [SR] Repairing 0 components'
            '2024-05-01 10:00:07, Info                  CSI    00000008 [SR] Verify complete'
            '2024-05-01 10:00:08, Info                  CSI    00000009 manifest is corrupted'
        )
        Invoke-CbsLogParse -OutputPath $script:Out -CbsLogPath $script:Log
        $rows = @(Import-Csv -LiteralPath (Join-Path $script:Out 'parsedcbs.csv'))
        # The expected text is built the way the script builds it: local offset, current culture.
        $expectedDates = 1..5 | ForEach-Object { ([datetime]::new(2024, 5, 1, 10, 0, $_)).ToString('ddd, dd MMM yyyy HH:mm:ss zzz') }
        $rows.DateTime | Should -Be $expectedDates
        $rows.LogLevel | Should -Be @('Info', 'Info', 'Info', 'Error', 'Info')
        $rows.Source | Should -Be @('CSI', 'CSI', 'CSI', 'CBS', 'CSI')
        $rows.ResultString | Should -Be @(
            '00000002 [SR] Repairing 1 components'
            '00000003 [SR] Repairing 10 components'
            '00000004 [SR] Cannot repair member file [l:10]"x.dll"'
            '00000005 [SR] Repairing corrupted file x'
            '00000006 [SR] Repaired file x'
        )
    }

    It 'writes only the no-results row when the only repair line counts zero components' {
        Set-Content -LiteralPath $script:Log -Value '2024-05-01 10:00:00, Info                  CSI    00000001 [SR] Repairing 0 components'
        Invoke-CbsLogParse -OutputPath $script:Out -CbsLogPath $script:Log
        $rows = @(Import-Csv -LiteralPath (Join-Path $script:Out 'parsedcbs.csv'))
        $rows.ResultString | Should -Be @('No SFC Repairs or Corruption Found')
    }

    It 'writes to the machine SUPPORT_LOGS_PATH when no parameter is given' {
        Mock Get-EnvironmentValue { if ($Name -eq 'SUPPORT_LOGS_PATH' -and $Target -eq 'Machine') { $script:Out } }
        Invoke-CbsLogParse -CbsLogPath $script:Log
        Test-Path -LiteralPath (Join-Path $script:Out 'parsedcbs.csv') | Should -BeTrue
    }

    It 'writes to the user TEMP when the variable is unset, and the machine TEMP as SYSTEM' {
        $user = Join-Path $TestDrive 'user-temp'
        $machine = Join-Path $TestDrive 'machine-temp'
        Mock Get-EnvironmentValue { if ($Name -eq 'TEMP') { if ($Target -eq 'Machine') { $machine } else { $user } } }
        Invoke-CbsLogParse -CbsLogPath $script:Log
        Mock Test-RunningAsSystem { $true }
        Invoke-CbsLogParse -CbsLogPath $script:Log
        Test-Path -LiteralPath (Join-Path $user 'parsedcbs.csv') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $machine 'parsedcbs.csv') | Should -BeTrue
    }

    It 'writes nothing, and creates no folder, under -WhatIf' {
        Invoke-CbsLogParse -OutputPath $script:Out -CbsLogPath $script:Log -WhatIf
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }
}
