#Requires -Version 5.1
# Pester tests for Packages/System/Get-Sysinternals-Sensor.ps1 (install and staging paths, R-24)

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

Describe 'Get-Sysinternals-Sensor.ps1 parameters' {
    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
    }

    It 'exposes InstallPath, defaulting to C:\Bin, and a StagingPath' {
        $params = @($script:Ast.ParamBlock.Parameters)
        @($params.Name.VariablePath.UserPath) | Should -Be @('InstallPath', 'StagingPath')
        $params[0].DefaultValue.Value | Should -Be 'C:\Bin'
    }

    It 'keeps BaseDir as an alias on the function' {
        (Get-Command Update-Sysinternals).Parameters['InstallPath'].Aliases | Should -Contain 'BaseDir'
    }
}

Describe 'Update-Sysinternals' {
    BeforeEach {
        $script:Machine = @{}
        $script:Running = @()
        Mock Get-EnvironmentValue { if ($Target -eq 'Machine') { $script:Machine[$Name] } elseif ($Name -eq 'TEMP') { Join-Path $TestDrive 'user-temp' } }
        Mock Test-RunningAsSystem { $false }
        Mock Invoke-WebRequest { }
        Mock Expand-Archive { }
        Mock Stop-Process { }
        Mock Wait-Process { } -RemoveParameterType InputObject
        Mock Start-Process { }
        Mock Get-Process { if ($Name) { $script:Running } }
        Mock Test-TrustedRestartPath { [pscustomobject]@{ Trusted = $true; Reason = '' } }
    }

    Context 'install path' {
        It 'extracts into C:\Bin by default' {
            Update-Sysinternals -StagingPath $TestDrive
            Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $DestinationPath -eq 'C:\Bin' }
        }

        It 'extracts into InstallPath, and BaseDir still binds' {
            Update-Sysinternals -InstallPath 'C:\Custom\Tools' -StagingPath $TestDrive
            Update-Sysinternals -BaseDir 'C:\Old\Bin' -StagingPath $TestDrive
            Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $DestinationPath -eq 'C:\Custom\Tools' }
            Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $DestinationPath -eq 'C:\Old\Bin' }
        }
    }

    Context 'staging folder' {
        It 'uses the StagingPath parameter over SUPPORT_PATH' {
            $script:Machine['SUPPORT_PATH'] = Join-Path $TestDrive 'machine'
            $stage = Join-Path $TestDrive 'stage[1]'
            Update-Sysinternals -StagingPath $stage
            $zip = Join-Path $stage 'SysinternalsSuite.zip'
            Test-Path -LiteralPath $stage -PathType Container | Should -BeTrue
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -eq $zip }
            Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq $zip }
        }

        It 'uses the machine SUPPORT_PATH when no parameter is given' {
            $dir = Join-Path $TestDrive 'machine'
            $script:Machine['SUPPORT_PATH'] = $dir
            Update-Sysinternals
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -eq (Join-Path $dir 'SysinternalsSuite.zip') }
            Should -Invoke Get-EnvironmentValue -ParameterFilter { $Name -eq 'SUPPORT_PATH' -and $Target -eq 'Machine' }
        }

        It 'uses the user TEMP when the variable is unset, and the machine TEMP as SYSTEM' {
            $machineTemp = Join-Path $TestDrive 'machine-temp'
            $script:Machine['TEMP'] = $machineTemp
            Update-Sysinternals
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -eq (Join-Path (Join-Path $TestDrive 'user-temp') 'SysinternalsSuite.zip') }
            Mock Test-RunningAsSystem { $true }
            Update-Sysinternals
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -eq (Join-Path $machineTemp 'SysinternalsSuite.zip') }
        }

        It 'writes to a caller-named zip file without choosing a staging folder' {
            $zip = Join-Path $TestDrive 'named.zip'
            Update-Sysinternals -OldPath $zip
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -eq $zip }
            Should -Invoke Get-EnvironmentValue -Times 0 -Exactly
        }

        It 'downloads and extracts nothing, and creates no folder, under -WhatIf' {
            $stage = Join-Path $TestDrive 'whatif-stage'
            Update-Sysinternals -StagingPath $stage -WhatIf
            Test-Path -LiteralPath $stage | Should -BeFalse
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            Should -Invoke Expand-Archive -Times 0 -Exactly
        }
    }

    Context 'restarting stopped tools' {
        It 'restarts a tool inside the install root only' {
            $script:Running = @(
                [pscustomobject]@{ Name = 'ZoomIt'; Id = 1; Path = 'C:\Tools\ZoomIt.exe' }
                [pscustomobject]@{ Name = 'Desktops'; Id = 2; Path = 'C:\Tools2\Desktops.exe' }
                [pscustomobject]@{ Name = 'procexp'; Id = 3; Path = 'c:\tools\sub\procexp.exe' }
                [pscustomobject]@{ Name = 'procexp64'; Id = 4; Path = 'C:\Tools\procexp64.exe' }
            )
            Update-Sysinternals -InstallPath 'C:\Tools' -StagingPath $TestDrive
            Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'C:\Tools\ZoomIt.exe' }
            Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'c:\tools\sub\procexp.exe' }
            Should -Invoke Start-Process -Times 2 -Exactly
        }

        It 'treats brackets in the install path literally' {
            $script:Running = @(
                [pscustomobject]@{ Name = 'ZoomIt'; Id = 1; Path = 'C:\T[1]\ZoomIt.exe' }
                [pscustomobject]@{ Name = 'Desktops'; Id = 2; Path = 'C:\T1\Desktops.exe' }
            )
            Update-Sysinternals -InstallPath 'C:\T[1]' -StagingPath $TestDrive
            Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'C:\T[1]\ZoomIt.exe' }
            Should -Invoke Start-Process -Times 1 -Exactly
        }

        It 'does not restart anything under -WhatIf' {
            $script:Running = @([pscustomobject]@{ Name = 'ZoomIt'; Id = 1; Path = 'C:\Bin\ZoomIt.exe' })
            Update-Sysinternals -StagingPath $TestDrive -WhatIf
            Should -Invoke Stop-Process -Times 0 -Exactly
            Should -Invoke Start-Process -Times 0 -Exactly
        }
    }
}
