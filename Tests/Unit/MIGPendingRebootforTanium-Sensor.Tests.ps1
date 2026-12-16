#Requires -Version 5.1
# Pester tests for MIGPendingRebootforTanium-Sensor.ps1
# Behavior tests: see jesse-slaton/tanium-powershell#62 (M7).

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-StubTarget -Name 'MIGPendingRebootforTanium-Sensor.ps1'
}

Describe 'MIGPendingRebootforTanium-Sensor.ps1 Tests' {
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

    Context 'Log path parameter' {
        BeforeAll {
            Register-CommandStub -Name Get-WmiObject -Parameter Class, Property, ComputerName
            . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
        }

        BeforeEach {
            Mock Get-WmiObject { throw 'WMI unavailable' }
            Mock Write-Warning { }
            Mock Out-File { }
            $script:Computer = 'PC01'
        }

        It 'declares LogPath with ErrorLog as its alias' {
            $parameter = (Get-Command Get-PendingReboot).Parameters['LogPath']
            $parameter | Should -Not -BeNullOrEmpty
            $parameter.Aliases | Should -Contain 'ErrorLog'
            (Get-Command Get-PendingReboot).Parameters.ContainsKey('ErrorLog') | Should -BeFalse
        }

        It 'appends the error to the file named by -<Name>' -TestCases @(
            @{ Name = 'LogPath' }
            @{ Name = 'ErrorLog' }
        ) {
            $log = Join-Path $TestDrive 'pending.log'
            $arguments = @{ ComputerName = $script:Computer; $Name = $log }
            $null = Get-PendingReboot @arguments
            Should -Invoke Out-File -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq $log -and $Append }
        }

        It 'writes no log when no path is given' {
            $null = Get-PendingReboot -ComputerName $script:Computer
            Should -Invoke Out-File -Times 0 -Exactly
        }
    }
}
