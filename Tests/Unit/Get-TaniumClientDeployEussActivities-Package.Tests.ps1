#Requires -Version 5.1
# Pester tests for Get-TaniumClientDeployEussActivities-Package.ps1
# Behavior tests: see jesse-slaton/tanium-powershell#62 (M7).

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-StubTarget -Name 'Get-TaniumClientDeployEussActivities-Package.ps1'
    # Test-Command and Get-TaniumClientDbTable come from other Tanium helper files and
    # Invoke-SqliteQuery from PSSQLite; none is loaded here, so stub them for Mock.
    Register-CommandStub -Name Test-Command -Parameter Name
    Register-CommandStub -Name Invoke-SqliteQuery -Parameter DataSource, Query
    Register-CommandStub -Name Get-TaniumClientDbTable -Parameter Path, Table
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

AfterAll {
    Remove-CommandStub -Name Test-Command, Invoke-SqliteQuery, Get-TaniumClientDbTable
}

Describe 'Get-TaniumClientDeployEussActivities-Package.ps1 Tests' {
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

    Context 'PSSQLite dependency guard' {
        BeforeAll {
            $script:DbFile = Join-Path $TestDrive 'euss.db'
            Set-Content -LiteralPath $script:DbFile -Value 'x' -Encoding Ascii
        }

        It 'warns and skips without throwing for <Type> when PSSQLite is missing' -ForEach @(
            @{ Type = 'Active' }
            @{ Type = 'Stale' }
            @{ Type = 'Pending' }
        ) {
            Mock Test-Command { $false }
            Mock Invoke-SqliteQuery { throw 'must not be reached' }
            $thrown = $null
            $result = $null
            try { $result = Get-TaniumClientDeployEussActivities -Path $script:DbFile -Type $Type -WarningVariable warned -WarningAction SilentlyContinue }
            catch { $thrown = $_ }
            $thrown | Should -BeNullOrEmpty -Because 'a missing PSSQLite must warn, not raise command-not-found'
            $result | Should -BeNullOrEmpty
            ($warned -join ' ') | Should -Match 'Invoke-SqliteQuery'
            Should -Invoke Invoke-SqliteQuery -Times 0 -Exactly
        }

        It 'still queries for <Type> when PSSQLite is present' -ForEach @(
            @{ Type = 'Active' }
            @{ Type = 'Stale' }
            @{ Type = 'Pending' }
        ) {
            Mock Test-Command { $true }
            Mock Invoke-SqliteQuery { 'row' }
            Get-TaniumClientDeployEussActivities -Path $script:DbFile -Type $Type | Should -Be 'row'
            Should -Invoke Invoke-SqliteQuery -Times 1 -Exactly
        }
    }
}
