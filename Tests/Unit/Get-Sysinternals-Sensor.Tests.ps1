#Requires -Version 5.1
# Pester tests for Packages/System/Get-Sysinternals-Sensor.ps1 (install and staging paths, R-24)

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    # The script exits 1 on failure, which would end the test run, so failure paths run the
    # functions in a child PowerShell of the same edition, with stubs in place of the network,
    # the archive, the processes and the ACL.
    $script:PowerShellExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    function ConvertTo-QuotedLiteral([string]$Text) { "'" + $Text.Replace("'", "''") + "'" }
    function Invoke-UpdateInChild {
        param([Parameter(Mandatory)][string]$Call, [string]$Stubs = '', [string]$Location)
        # TestDrive is shared within a block, so each call gets its own log and script.
        $id = [guid]::NewGuid().ToString('N')
        $log = Join-Path $TestDrive "child-$id.log"
        $quotedLog = ConvertTo-QuotedLiteral $log
        $lines = @(
            (Get-ScriptFunctionDefinition -Path $script:Target.Path).ToString()
            'function Test-RunningAsSystem { $false }'
            'function Set-StagingDirectoryAcl { param($Path) }'
            'function Get-Process { }'
            "function Invoke-WebRequest { [CmdletBinding()] param([switch]`$UseBasicParsing, `$Uri, `$OutFile, `$Method) Add-Content -LiteralPath $quotedLog -Value `"download `$OutFile`"; Set-Content -LiteralPath `$OutFile -Value 'zip' }"
            "function Expand-Archive { [CmdletBinding()] param(`$LiteralPath, `$DestinationPath, [switch]`$Force) Add-Content -LiteralPath $quotedLog -Value `"extract `$LiteralPath`" }"
            $Stubs.Replace('__LOG__', $quotedLog)
        )
        if ($Location) { $lines += "Set-Location -LiteralPath $(ConvertTo-QuotedLiteral $Location)" }
        $lines += $Call
        $file = Join-Path $TestDrive "child-$id.ps1"
        Set-Content -LiteralPath $file -Value ($lines -join [Environment]::NewLine) -Encoding UTF8
        # Continue: Windows PowerShell 5.1 turns the child's stderr into error records, which
        # must be captured, not thrown.
        $ErrorActionPreference = 'Continue'
        $output = & $script:PowerShellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output = ($output | ForEach-Object { "$_" }) -join [Environment]::NewLine
            Calls = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log) } else { @() }
        }
    }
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
        $script:Downloads = @()
        $script:AclPaths = @()
        # Record the download and whether its folder was already new, restricted and empty.
        Mock Invoke-WebRequest {
            $folder = [System.IO.Path]::GetDirectoryName($OutFile)
            $script:Downloads += [pscustomobject]@{
                OutFile = $OutFile
                Folder = $folder
                Restricted = $script:AclPaths -contains $folder
                EmptyBefore = @(Get-ChildItem -LiteralPath $folder -Force).Count -eq 0
            }
            Set-Content -LiteralPath $OutFile -Value 'zip'
        }
        Mock Set-StagingDirectoryAcl { $script:AclPaths += $Path }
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
            Test-Path -LiteralPath $stage -PathType Container | Should -BeTrue
            $script:Downloads.Count | Should -Be 1
            [System.IO.Path]::GetDirectoryName($script:Downloads[0].Folder) | Should -Be $stage
            $zip = $script:Downloads[0].OutFile
            Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq $zip }
        }

        It 'uses the machine SUPPORT_PATH when no parameter is given' {
            $dir = Join-Path $TestDrive 'machine'
            $script:Machine['SUPPORT_PATH'] = $dir
            Update-Sysinternals
            [System.IO.Path]::GetDirectoryName($script:Downloads[0].Folder) | Should -Be $dir
            Should -Invoke Get-EnvironmentValue -ParameterFilter { $Name -eq 'SUPPORT_PATH' -and $Target -eq 'Machine' }
        }

        It 'uses the user TEMP when the variable is unset, and the machine TEMP as SYSTEM' {
            $machineTemp = Join-Path $TestDrive 'machine-temp'
            $script:Machine['TEMP'] = $machineTemp
            Update-Sysinternals
            [System.IO.Path]::GetDirectoryName($script:Downloads[0].Folder) | Should -Be (Join-Path $TestDrive 'user-temp')
            Mock Test-RunningAsSystem { $true }
            Update-Sysinternals
            [System.IO.Path]::GetDirectoryName($script:Downloads[1].Folder) | Should -Be $machineTemp
        }

        It 'downloads into a new, uniquely named, restricted folder per run, and removes it afterwards' {
            $stage = Join-Path $TestDrive 'shared'
            Update-Sysinternals -StagingPath $stage
            Update-Sysinternals -StagingPath $stage
            $script:Downloads.Count | Should -Be 2
            $script:Downloads[0].Folder | Should -Not -Be $script:Downloads[1].Folder
            foreach ($download in $script:Downloads) {
                [System.IO.Path]::GetDirectoryName($download.Folder) | Should -Be $stage
                [System.IO.Path]::GetFileName($download.Folder) | Should -Match '^Sysinternals-[0-9a-f]{32}$'
                [System.IO.Path]::GetFileName($download.OutFile) | Should -Be 'SysinternalsSuite.zip'
                $download.Restricted | Should -BeTrue
                $download.EmptyBefore | Should -BeTrue
                $zip = $download.OutFile
                Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq $zip }
            }
            @(Get-ChildItem -LiteralPath $stage -Force).Count | Should -Be 0
        }

        It 'refuses a per-run folder that already exists: no download, nothing removed, exit 1' {
            $stage = Join-Path $TestDrive 'preexisting'
            $planted = Join-Path (Join-Path $stage 'Sysinternals-fixed') 'planted.txt'
            $null = New-Item -ItemType Directory -Path ([System.IO.Path]::GetDirectoryName($planted))
            Set-Content -LiteralPath $planted -Value 'attacker'
            $result = Invoke-UpdateInChild -Stubs 'function New-StagingDirectoryName { ''fixed'' }' -Call "Update-Sysinternals -StagingPath $(ConvertTo-QuotedLiteral $stage)"
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'Failed to update Sysinternals'
            @($result.Calls -like 'download *').Count | Should -Be 0
            Test-Path -LiteralPath $planted | Should -BeTrue
            @(Get-ChildItem -LiteralPath $stage -Force).Count | Should -Be 1
        }

        It 'removes the per-run folder and still exits 1 when extraction fails' {
            $stage = Join-Path $TestDrive 'failing'
            $stub = "function Expand-Archive { [CmdletBinding()] param(`$LiteralPath, `$DestinationPath, [switch]`$Force) Add-Content -LiteralPath __LOG__ -Value `"extract `$LiteralPath`"; throw 'simulated extraction failure' }"
            $result = Invoke-UpdateInChild -Stubs $stub -Call "Update-Sysinternals -StagingPath $(ConvertTo-QuotedLiteral $stage)"
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'simulated extraction failure'
            @($result.Calls -like 'extract *').Count | Should -Be 1
            @(Get-ChildItem -LiteralPath $stage -Force).Count | Should -Be 0
        }

        It 'writes to a caller-named zip file without choosing a staging folder' {
            $zip = Join-Path $TestDrive 'named.zip'
            Update-Sysinternals -OldPath $zip
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -eq $zip }
            Should -Invoke Get-EnvironmentValue -Times 0 -Exactly
            Should -Invoke Set-StagingDirectoryAcl -Times 0 -Exactly
            Test-Path -LiteralPath $zip | Should -BeTrue
        }

        It 'resolves a relative caller-named zip file against the PowerShell location' {
            $location = Join-Path $TestDrive 'ps-location'
            $null = New-Item -ItemType Directory -Path $location
            # The child's process directory is the parent's location, TestDrive, not $location.
            Push-Location -LiteralPath $TestDrive
            try {
                $result = Invoke-UpdateInChild -Location $location -Call "Update-Sysinternals -OldPath 'named.zip'"
            }
            finally {
                Pop-Location
            }
            $result.ExitCode | Should -Be 0
            $expected = Join-Path $location 'named.zip'
            $result.Calls | Should -Be @("download $expected", "extract $expected")
            Test-Path -LiteralPath $expected | Should -BeTrue
        }

        It 'downloads and extracts nothing, and creates no folder, under -WhatIf' {
            $stage = Join-Path $TestDrive 'whatif-stage'
            Update-Sysinternals -StagingPath $stage -WhatIf
            Test-Path -LiteralPath $stage | Should -BeFalse
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            Should -Invoke Set-StagingDirectoryAcl -Times 0 -Exactly
            Should -Invoke Expand-Archive -Times 0 -Exactly
        }

        It 'passes -WhatIf from the script to the function: nothing downloaded, extracted or created' {
            $stage = Join-Path $TestDrive 'entry-whatif-stage'
            $install = Join-Path $TestDrive 'entry-whatif-install'
            $call = '& ' + (ConvertTo-QuotedLiteral $script:Target.Path) + ' -InstallPath ' + (ConvertTo-QuotedLiteral $install) + ' -StagingPath ' + (ConvertTo-QuotedLiteral $stage) + ' -WhatIf'
            $result = Invoke-UpdateInChild -Call $call
            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Calls | Should -BeNullOrEmpty
            Test-Path -LiteralPath $stage | Should -BeFalse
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

        It 'resolves a relative install path before matching running programs' {
            $root = Join-Path $TestDrive 'rel-install'
            $script:Running = @([pscustomobject]@{ Name = 'ZoomIt'; Id = 1; Path = $root + '\ZoomIt.exe' })
            Push-Location -LiteralPath $TestDrive
            try {
                Update-Sysinternals -InstallPath 'rel-install' -StagingPath $TestDrive
            }
            finally {
                Pop-Location
            }
            Should -Invoke Expand-Archive -Times 1 -Exactly -ParameterFilter { $DestinationPath -eq $root }
            Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -eq ($root + '\ZoomIt.exe') }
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

Describe 'Set-StagingDirectoryAcl' {
    It 'limits the folder to SYSTEM, Administrators and the current user, without inheritance' -Skip:([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
        $dir = Join-Path $TestDrive 'acl'
        $null = New-Item -ItemType Directory -Path $dir
        Set-StagingDirectoryAcl -Path $dir
        $acl = Get-Acl -LiteralPath $dir
        $acl.AreAccessRulesProtected | Should -BeTrue
        $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        $expected = @('S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) | Sort-Object -Unique
        @($rules | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) | Should -Be $expected
        foreach ($rule in $rules) {
            $rule.AccessControlType | Should -Be 'Allow'
            $rule.FileSystemRights | Should -Be 'FullControl'
            $rule.IsInherited | Should -BeFalse
        }
    }
}
