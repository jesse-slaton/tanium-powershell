#Requires -Version 5.1
# Pester tests for Sensors/Get-NETFrameworkCryptoSettings-Sensor.ps1
# Behavior tests mock Get-LocalMachineRegistryValue and call the extracted
# Get-NetFrameworkCryptoSetting; the script body itself is never executed.

BeforeDiscovery {
    # $env:OS is present on Windows PowerShell 5.1; $IsWindows is not, so gate on
    # $env:OS -eq 'Windows_NT' rather than $IsWindows.
    $script:OnWindows = $env:OS -eq 'Windows_NT'
}

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

Describe 'Get-NetFrameworkCryptoSetting' {
    It 'reports True for every field when every value is 1' {
        Mock Get-LocalMachineRegistryValue { 1 }

        Get-NetFrameworkCryptoSetting | Should -Be 'True|True|True|True|True|True|True|True'
        Should -Invoke Get-LocalMachineRegistryValue -Times 8 -Exactly
    }

    It 'reports False for every field when the keys and values are missing' {
        Mock Get-LocalMachineRegistryValue { $null }

        Get-NetFrameworkCryptoSetting | Should -Be 'False|False|False|False|False|False|False|False'
    }

    It 'reports False for a value of 0' {
        Mock Get-LocalMachineRegistryValue { 0 }

        Get-NetFrameworkCryptoSetting | Should -Be 'False|False|False|False|False|False|False|False'
    }

    It 'reports False for an array-valued registry value' {
        Mock Get-LocalMachineRegistryValue { @(1, 2) }

        Get-NetFrameworkCryptoSetting | Should -Be 'False|False|False|False|False|False|False|False'
    }

    It 'judges <Name> as <Expected> in all eight fields, matching the source' -ForEach @(
        @{ Name = 'DWORD [int]1';                  Value = [int]1;  Expected = $true }
        @{ Name = 'QWORD [long]1';                 Value = [long]1; Expected = $true }
        @{ Name = "REG_SZ '1'";                    Value = '1';     Expected = $true }
        @{ Name = "a single-element array unrolls"; Value = @('1'); Expected = $true }
        @{ Name = "REG_SZ ' 1'";                   Value = ' 1';    Expected = $false }
        @{ Name = "REG_SZ 'true'";                 Value = 'true';  Expected = $false }
        @{ Name = '[int]2';                        Value = [int]2;  Expected = $false }
        @{ Name = '[int]-1';                       Value = [int]-1; Expected = $false }
    ) {
        # A single-element array written to the pipeline unrolls to its scalar on
        # assignment, so a mock returning @('1') reaches $Value as the string '1', the
        # same way the real Get-LocalMachineRegistryValue emits a one-element REG_MULTI_SZ
        # or REG_BINARY value.
        Mock Get-LocalMachineRegistryValue { $Value }

        $expectedRow = ((1..8 | ForEach-Object { if ($Expected) { 'True' } else { 'False' } }) -join '|')
        Get-NetFrameworkCryptoSetting | Should -Be $expectedRow
    }

    It 'returns the eight-field error row when a registry read throws' {
        Mock Get-LocalMachineRegistryValue { throw 'registry unavailable' }

        Get-NetFrameworkCryptoSetting | Should -Be 'Error|Error|Error|Error|Error|Error|Error|Error'
    }

    It 'writes the exception cause to the verbose stream, leaving stdout the Error row' {
        Mock Get-LocalMachineRegistryValue { throw 'registry unavailable' }

        $VerbosePreference = 'Continue'
        $records = @(Get-NetFrameworkCryptoSetting 4>&1)

        $stdout = @($records | Where-Object { $_ -isnot [System.Management.Automation.VerboseRecord] })
        $verbose = @($records | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] })

        $stdout.Count | Should -Be 1
        $stdout[0] | Should -Be 'Error|Error|Error|Error|Error|Error|Error|Error'
        $verbose.Count | Should -Be 1
        $verbose[0].Message | Should -BeLike '*registry unavailable*'
    }

    It 'always returns exactly eight pipe-delimited fields' {
        Mock Get-LocalMachineRegistryValue { 1 }
        @((Get-NetFrameworkCryptoSetting) -split '\|').Count | Should -Be 8

        Mock Get-LocalMachineRegistryValue { $null }
        @((Get-NetFrameworkCryptoSetting) -split '\|').Count | Should -Be 8

        Mock Get-LocalMachineRegistryValue { throw 'boom' }
        @((Get-NetFrameworkCryptoSetting) -split '\|').Count | Should -Be 8
    }

    It 'writes SystemDefaultTlsVersions|SchUseStrongCrypto for each key in the documented order' {
        Mock Get-LocalMachineRegistryValue {
            $Values = @{
                'SOFTWARE\Microsoft\.NETFramework\v2.0.50727|SystemDefaultTlsVersions'             = 1
                'SOFTWARE\Microsoft\.NETFramework\v2.0.50727|SchUseStrongCrypto'                   = 0
                'SOFTWARE\Wow6432node\Microsoft\.NETFramework\v2.0.50727|SchUseStrongCrypto'       = 1
                'SOFTWARE\Microsoft\.NETFramework\v4.0.30319|SystemDefaultTlsVersions'             = 1
                'SOFTWARE\Microsoft\.NETFramework\v4.0.30319|SchUseStrongCrypto'                   = 1
                'SOFTWARE\Wow6432node\Microsoft\.NETFramework\v4.0.30319|SystemDefaultTlsVersions' = 2
            }
            $Values["$SubKey|$Name"]
        }

        Get-NetFrameworkCryptoSetting | Should -Be 'True|False|False|True|True|True|False|False'
    }
}

Describe 'Get-LocalMachineRegistryValue' {
    # A real read of the 64-bit HKLM view only runs on Windows.
    It 'returns $null for a key that cannot exist' -Skip:(-not $script:OnWindows) {
        Get-LocalMachineRegistryValue -SubKey 'SOFTWARE\PesterMissingKey-0f3c0738' -Name 'Anything' |
            Should -BeNullOrEmpty
    }
}

Describe 'Get-NETFrameworkCryptoSettings-Sensor.ps1' {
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

        $elements = $strictMode[0].CommandElements
        $versionValue = $null
        for ($i = 0; $i -lt $elements.Count; $i++) {
            if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'Version') {
                if ($null -ne $elements[$i].Argument) {
                    $versionValue = $elements[$i].Argument.Extent.Text
                }
                else {
                    $versionValue = $elements[$i + 1].Extent.Text
                }
                break
            }
        }
        $versionValue | Should -Be '3.0'
    }

    It 'opens HKLM through the 64-bit registry view inside the try, so a 32-bit host is not redirected' {
        $withOpenBaseKey = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] }, $true) | Where-Object {
                $_.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'OpenBaseKey' }, $true).Count -gt 0
            })
        $withOpenBaseKey.Count | Should -Be 1

        $Calls = @($withOpenBaseKey[0].Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'OpenBaseKey' }, $true))
        $Calls.Count | Should -Be 1
        $Calls[0].Arguments.Count | Should -Be 2
        $Calls[0].Arguments[0].Extent.Text | Should -Be '[Microsoft.Win32.RegistryHive]::LocalMachine'
        $Calls[0].Arguments[1].Extent.Text | Should -Be '[Microsoft.Win32.RegistryView]::Registry64'
    }

    It 'null-guards both Dispose calls in the finally block' {
        $withOpenBaseKey = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] }, $true) | Where-Object {
                $_.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'OpenBaseKey' }, $true).Count -gt 0
            })
        $withOpenBaseKey.Count | Should -Be 1

        $finally = $withOpenBaseKey[0].Finally
        @($finally.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'Dispose' }, $true)).Count | Should -Be 2

        $finallyText = $finally.Extent.Text
        $finallyText | Should -Match '\$null -ne \$Key'
        $finallyText | Should -Match '\$Key\.Dispose\(\)'
        $finallyText | Should -Match '\$null -ne \$BaseKey'
        $finallyText | Should -Match '\$BaseKey\.Dispose\(\)'
    }

    It 'calls Write-Output (Get-NetFrameworkCryptoSetting) followed by exit 0 at the top level' {
        $TopLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })

        $WriteOutput = @($TopLevel | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Output' }, $true) })
        $WriteOutput.Count | Should -Be 1
        $WriteOutput[0].Extent.Text | Should -Match 'Get-NetFrameworkCryptoSetting'

        $Exit = @($TopLevel | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true) })
        $Exit.Count | Should -Be 1
        $Exit[0].Pipeline.Extent.Text | Should -Be '0'

        $WriteOutput[0].Extent.StartOffset | Should -BeLessThan $Exit[0].Extent.StartOffset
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
}
