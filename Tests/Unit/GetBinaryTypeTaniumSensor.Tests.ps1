#Requires -Version 5.1
# Pester tests for Sensors/GetBinaryTypeTaniumSensor.ps1. The script body is never run: only the
# Get-PEInfo function is extracted, and it reads a small synthetic file in TestDrive.

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

Describe 'GetBinaryTypeTaniumSensor.ps1 Get-PEInfo parameter' {
    It 'declares Path with filename as its alias' {
        $parameter = (Get-Command Get-PEInfo).Parameters['Path']
        $parameter | Should -Not -BeNullOrEmpty
        $parameter.Aliases | Should -Contain 'filename'
        (Get-Command Get-PEInfo).Parameters.ContainsKey('filename') | Should -BeFalse
    }

    It 'binds -<Name> and reads the file' -TestCases @(
        @{ Name = 'Path' }
        @{ Name = 'filename' }
    ) {
        $file = Join-Path $TestDrive 'tiny.bin'
        [System.IO.File]::WriteAllBytes($file, [byte[]](1..10))
        $arguments = @{ $Name = $file }
        Get-PEInfo @arguments | Should -Be 'Not a valid PE file!'
    }

    It 'binds the first positional argument to Path' {
        $file = Join-Path $TestDrive 'positional.bin'
        [System.IO.File]::WriteAllBytes($file, [byte[]](1..10))
        Get-PEInfo $file | Should -Be 'Not a valid PE file!'
    }

    It 'keeps the ||strFiles|| token and calls the helper with -Path' {
        $text = Get-Content -LiteralPath $script:Target.Path -Raw
        $text | Should -Match ([regex]::Escape("UnescapeDataString('||strFiles||')"))
        $text | Should -Match 'Get-PEInfo -Path \$path'
        $text | Should -Match ([regex]::Escape('Write-Output "$filename|$Arch"'))
    }
}
