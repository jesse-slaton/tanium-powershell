#Requires -Version 5.1
# Pester tests for BulkSNTix-Package.ps1
# Behavior tests: see jesse-slaton/tanium-powershell#62 (M7).

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-StubTarget -Name 'BulkSNTix-Package.ps1'
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

Describe 'BulkSNTix-Package.ps1 Tests' {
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

    Context 'Tenant label validation' {
        It 'builds the request URL from a plain tenant label' {
            Get-ServiceNowTableUri -Instance 'tenant-dev1' -ParameterName '-X' |
                Should -Be ('https' + '://tenant-dev1.' + 'service-now' + '.com/api/now/table/incident')
        }

        It 'refuses <Name> in the tenant label' -ForEach @(
            @{ Name = 'a host injection'; Value = 'good.example.invalid#' }
            @{ Name = 'an authority injection'; Value = 'x@y' }
            @{ Name = 'a path injection'; Value = 'x/..' }
            @{ Name = 'a port'; Value = 'host:8080' }
            @{ Name = 'a leading hyphen'; Value = '-tenant' }
            @{ Name = 'an empty value'; Value = '' }
        ) {
            { Get-ServiceNowTableUri -Instance $Value -ParameterName '-ServiceNowInstance' } |
                Should -Throw -ExpectedMessage '*-ServiceNowInstance is not a valid tenant name*'
        }
    }

    Context 'No-mail warning' {
        It 'reports a count and never ticket identifiers' {
            $list = @('INC0000001; ', 'INC0000002; ')
            $text = Get-NoMailWarning -TicketCount @($list).Count
            $text | Should -Match '2 ticket'
            $text | Should -Not -Match 'INC0000001'
        }
    }
}
