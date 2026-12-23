#Requires -Version 5.1
# Pester tests for Sensors/GetBinaryTypeTaniumSensor.ps1. The script body is never run: only the
# functions are extracted. Get-PEInfo reads a small synthetic file in TestDrive, and the row tests
# mock every function or command that would touch a disk.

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
        $text | Should -Match 'Get-BinaryTypeRow -Filename \$filename'
    }
}

Describe 'GetBinaryTypeTaniumSensor.ps1 local path checks' {
    BeforeEach {
        Mock Get-LocalDriveType { [System.IO.DriveType]::Fixed }
        Mock Get-LocalPathAttribute { [System.IO.FileAttributes]::Directory }
        Mock Test-Path { $true }
        Mock Get-PEInfo { '64-bit' }
    }

    It 'skips <Path> without touching it' -TestCases @(
        @{ Path = '\\example.invalid\share\app.exe' }
        @{ Path = '//example.invalid/share/app.exe' }
        @{ Path = '\\?\C:\x' }
        @{ Path = '\\.\C:\x' }
        @{ Path = 'app.exe' }
        @{ Path = '..\app.exe' }
        @{ Path = '\Tools\app.exe' }
        @{ Path = 'C:app.exe' }
        @{ Path = 'HKLM:\SOFTWARE' }
        @{ Path = 'FileSystem::C:\Tools\app.exe' }
    ) {
        Get-BinaryTypeRow -Filename $Path | Should -BeExactly "$Path|Skipped: not on a fixed local disk"
        Should -Invoke Get-LocalDriveType -Times 0 -Exactly
        Should -Invoke Get-LocalPathAttribute -Times 0 -Exactly
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'skips a drive of type <Type>' -TestCases @(
        @{ Type = 'Unknown' }
        @{ Type = 'NoRootDirectory' }
        @{ Type = 'Removable' }
        @{ Type = 'Network' }
        @{ Type = 'CDRom' }
        @{ Type = 'Ram' }
    ) {
        Mock Get-LocalDriveType { [System.IO.DriveType]$Type }
        Get-BinaryTypeRow -Filename 'C:\app.exe' | Should -BeExactly 'C:\app.exe|Skipped: not on a fixed local disk'
        Should -Invoke Get-LocalDriveType -Times 1 -Exactly -ParameterFilter { $Letter -eq 'C' }
        Should -Invoke Get-LocalPathAttribute -Times 0 -Exactly
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'skips a drive whose type check throws' {
        Mock Get-LocalDriveType { throw 'no drive' }
        Get-BinaryTypeRow -Filename 'C:\app.exe' | Should -BeExactly 'C:\app.exe|Skipped: not on a fixed local disk'
        Should -Invoke Get-LocalPathAttribute -Times 0 -Exactly
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'stops at a link <Where> of the path' -TestCases @(
        @{ Where = 'in the middle'; Link = 'C:\a\link'; Path = 'C:\a\link\c\app.exe'; Probes = 2 }
        @{ Where = 'at the end'; Link = 'C:\a\b\app.exe'; Path = 'C:\a\b\app.exe'; Probes = 3 }
    ) {
        Mock Get-LocalPathAttribute { [System.IO.FileAttributes]'Directory, ReparsePoint' } -ParameterFilter { $Path -eq $Link }
        Get-BinaryTypeRow -Filename $Path | Should -BeExactly "$Path|Skipped: the path goes through a link"
        Should -Invoke Get-LocalPathAttribute -Times $Probes -Exactly
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'reports a missing file without probing it again' {
        # A real .NET call, so the exception arrives wrapped as it does from the wrapper.
        $missing = Join-Path $TestDrive 'missing.exe'
        Mock Get-LocalPathAttribute { [System.IO.File]::GetAttributes($missing) } -ParameterFilter { $Path -eq 'C:\a\app.exe' }
        Get-BinaryTypeRow -Filename 'C:\a\app.exe' | Should -BeExactly 'C:\a\app.exe|File not found!'
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'ends the walk at a missing folder' {
        # Windows would collapse missing\.. and reach the unchecked part after it.
        $missing = Join-Path (Join-Path $TestDrive 'no-folder') 'x'
        Mock Get-LocalPathAttribute { [System.IO.File]::GetAttributes($missing) } -ParameterFilter { $Path -eq 'C:\missing' }
        Get-BinaryTypeRow -Filename 'C:\missing\..\link\app.exe' |
            Should -BeExactly 'C:\missing\..\link\app.exe|File not found!'
        Should -Invoke Get-LocalPathAttribute -Times 1 -Exactly
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'reports an unreadable prefix and probes no further' {
        Mock Get-LocalPathAttribute { throw (New-Object System.UnauthorizedAccessException 'Access denied.') } -ParameterFilter { $Path -eq 'C:\a' }
        Get-BinaryTypeRow -Filename 'C:\a\b\app.exe' | Should -BeExactly 'C:\a\b\app.exe|Unreadable: Access denied.'
        Should -Invoke Get-LocalPathAttribute -Times 1 -Exactly
        Should -Invoke Test-Path -Times 0 -Exactly
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    It 'reads a file on a fixed disk and keeps the label as given' {
        Get-BinaryTypeRow -Filename 'c:/Tools/app.exe' | Should -BeExactly 'c:/Tools/app.exe|64-bit'
        Should -Invoke Get-LocalPathAttribute -Times 1 -Exactly -ParameterFilter { $Path -ceq 'c:\Tools' }
        Should -Invoke Get-LocalPathAttribute -Times 1 -Exactly -ParameterFilter { $Path -ceq 'c:\Tools\app.exe' }
        Should -Invoke Get-LocalPathAttribute -Times 2 -Exactly
        Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -ceq 'c:\Tools\app.exe' }
        Should -Invoke Get-PEInfo -Times 1 -Exactly -ParameterFilter { $Path -ceq 'c:\Tools\app.exe' }
    }

    It 'reports File not found! when the checked path is not a file' {
        Mock Test-Path { $false }
        Get-BinaryTypeRow -Filename 'C:\Tools' | Should -BeExactly 'C:\Tools|File not found!'
        Should -Invoke Get-PEInfo -Times 0 -Exactly
    }

    # The bitness is passed in, so this tests the rewrite, not real WOW64 redirection.
    It 'reads <Expected> when 64-bit process is <Process> on a 64-bit OS' -TestCases @(
        @{ Process = $false; Expected = 'C:\Windows\Sysnative\app.exe' }
        @{ Process = $true; Expected = 'C:\Windows\System32\app.exe' }
    ) {
        $arguments = @{
            Filename               = 'C:\Windows\System32\app.exe'
            Is64BitProcess         = $Process
            Is64BitOperatingSystem = $true
            WindowsDirectory       = 'C:\Windows'
        }
        Get-BinaryTypeRow @arguments | Should -BeExactly 'C:\Windows\System32\app.exe|64-bit'
        Should -Invoke Get-PEInfo -Times 1 -Exactly -ParameterFilter { $Path -eq $Expected }
    }
}

Describe 'GetBinaryTypeTaniumSensor.ps1 Get-LocalPathAttribute' {
    It 'returns the attributes of a real folder' {
        (Get-LocalPathAttribute -Path "$TestDrive") -band [System.IO.FileAttributes]::Directory |
            Should -Not -Be 0
    }
}
