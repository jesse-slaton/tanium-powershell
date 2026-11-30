#Requires -Version 5.1
# Pester tests for CreateChromeBackupScheduledTask-Package.ps1
# Behavior tests: see jesse-slaton/tanium-powershell#62 (M7).

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-StubTarget -Name 'CreateChromeBackupScheduledTask-Package.ps1'
}

Describe 'CreateChromeBackupScheduledTask-Package.ps1 Tests' {
    Context 'Script Parsing' {
        It 'Should be found exactly once in the repository' {
            $script:Target.Status | Should -Be 'Found' -Because $script:Target.Message
        }

        It 'Should parse without errors and without being run' {
            $script:Target.Status | Should -Be 'Found' -Because $script:Target.Message
            $parse = Get-ScriptParseResult -Path $script:Target.Path
            $parse.ErrorCount | Should -Be 0 -Because ($parse.Errors -join '; ')
        }
    }

    Context 'Folder creation' {
        It 'creates the folder, tolerating an existing one, before Copy-Item runs' {
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
            $commands = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
            $make = @($commands | Where-Object {
                    $_.GetCommandName() -eq 'New-Item' -and $_.Extent.Text -match '-ItemType\s+Directory' -and $_.Extent.Text -match '\$scriptPath'
                })
            $make.Count | Should -BeGreaterOrEqual 1 -Because 'the folder must be created explicitly'
            $make[0].Extent.Text | Should -Match '-Force' -Because 'an existing folder must not fail'
            $first = @($commands | Where-Object { $_.GetCommandName() -eq 'Copy-Item' })[0]
            $first | Should -Not -BeNullOrEmpty
            $make[0].Extent.StartOffset | Should -BeLessThan $first.Extent.StartOffset
        }
    }
}
