#Requires -Version 5.1
# Pester tests for Packages/FileSystem/GetSystemDriveShadowStorageMaxSize-Package.ps1
# Behavior tests mock every CIM call and never execute the script body. The inlined functions are
# extracted as top-level functions with Get-ScriptFunctionDefinition.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    Register-CommandStub -Name Get-CimInstance -Parameter ClassName, Filter
    Register-CommandStub -Name New-CimSession
    Register-CommandStub -Name Remove-CimSession -Parameter CimSession
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    $script:ErrorRow = 'Error|Could not determine the Shadow Storage MaxSpace'
    $script:VolumeId = '\\?\Volume{0c4d8f2e-1111-2222-3333-444455556666}\'
    $script:OtherId = '\\?\Volume{9f9f9f9f-aaaa-bbbb-cccc-ddddeeeeffff}\'
}

AfterAll {
    Remove-CommandStub -Name Get-CimInstance, New-CimSession, Remove-CimSession
}

Describe 'Test-Wow64Process' {
    It 'is true only for a 32-bit process on a 64-bit operating system (real call, no mock)' {
        $expected = [Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess
        Test-Wow64Process | Should -Be $expected
        if ([Environment]::Is64BitProcess) {
            # A 64-bit process is never WOW64, so a dropped inversion would fail here.
            Test-Wow64Process | Should -BeFalse
        }
    }
}

Describe 'Get-ShadowCimInstance' {
    It 'queries with Get-CimInstance when the process matches the operating system bitness' {
        Mock Test-Wow64Process { $false }
        Mock Invoke-Wow64CimQuery { throw 'must not be used' }
        Mock Get-CimInstance { [pscustomobject]@{ ID = 1 } }
        $result = @(Get-ShadowCimInstance -ClassName Win32_ShadowCopy)
        $result.Count | Should -Be 1
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter { $ClassName -eq 'Win32_ShadowCopy' }
    }

    It 'asks for the 64-bit provider from 32-bit PowerShell on 64-bit Windows' {
        # The VSS WMI provider answers "Initialization failure" to a 32-bit caller otherwise.
        Mock Test-Wow64Process { $true }
        Mock Get-CimInstance { throw 'must not be used' }
        Mock Invoke-Wow64CimQuery { [pscustomobject]@{ ID = 1 }; [pscustomobject]@{ ID = 2 } }
        $result = @(Get-ShadowCimInstance -ClassName Win32_ShadowStorage)
        $result.Count | Should -Be 2
        Should -Invoke Invoke-Wow64CimQuery -Times 1 -Exactly -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' }
    }

    It 'only accepts the two shadow copy classes' {
        { Get-ShadowCimInstance -ClassName Win32_LogicalDisk } | Should -Throw
    }
}

Describe 'Invoke-Wow64CimQuery' {
    BeforeEach {
        # Microsoft.Management.Infrastructure exists only on Windows, so the options object and
        # the session are stand-ins that record what the function does to them.
        $script:OptionCalls = [System.Collections.ArrayList]::new()
        $script:QueryCalls = [System.Collections.ArrayList]::new()
        $options = [pscustomobject]@{}
        $options | Add-Member -MemberType ScriptMethod -Name SetCustomOption -Value {
            param($Name, $Value, $MustComply)
            $null = $script:OptionCalls.Add(@($Name, $Value, $MustComply))
        }
        $script:OptionsStub = $options
        Mock New-Object { $script:OptionsStub } -ParameterFilter { $TypeName -like '*CimOperationOptions' }
        $session = [pscustomobject]@{}
        $session | Add-Member -MemberType ScriptMethod -Name QueryInstances -Value {
            param($Namespace, $Language, $Query, $Options)
            $null = $script:QueryCalls.Add(@($Namespace, $Language, $Query, $Options))
            [pscustomobject]@{ ID = 1 }
            [pscustomobject]@{ ID = 2 }
        }
        $script:SessionStub = $session
        Mock New-CimSession { $script:SessionStub }
        # On Windows this mocks the real cmdlet, whose -CimSession is typed CimSession[]; the
        # stand-in session is a PSCustomObject, so drop the type or the binding fails.
        Mock Remove-CimSession { } -RemoveParameterType CimSession
    }

    It 'queries root/cimv2 through the 64-bit provider and returns every instance' {
        $result = @(Invoke-Wow64CimQuery -ClassName Win32_ShadowStorage)
        $result.Count | Should -Be 2
        $script:QueryCalls.Count | Should -Be 1
        $script:QueryCalls[0][0] | Should -Be 'root/cimv2'
        $script:QueryCalls[0][1] | Should -Be 'WQL'
        $script:QueryCalls[0][2] | Should -Be 'SELECT * FROM Win32_ShadowStorage'
        $script:QueryCalls[0][3] | Should -Be $script:OptionsStub
        $arch = @($script:OptionCalls | Where-Object { $_[0] -eq '__ProviderArchitecture' })
        $arch.Count | Should -Be 1
        $arch[0][1] | Should -Be 64
        $required = @($script:OptionCalls | Where-Object { $_[0] -eq '__RequiredArchitecture' })
        $required.Count | Should -Be 1
        $required[0][1] | Should -Be $true
    }

    It 'removes the CIM session after a successful query' {
        $null = @(Invoke-Wow64CimQuery -ClassName Win32_ShadowStorage)
        Should -Invoke Remove-CimSession -Times 1 -Exactly -ParameterFilter { $CimSession -eq $script:SessionStub }
    }

    It 'removes the CIM session when the query throws, and the query error still surfaces' {
        $script:SessionStub | Add-Member -MemberType ScriptMethod -Name QueryInstances -Force -Value {
            param($Namespace, $Language, $Query, $Options)
            throw 'Initialization failure'
        }
        { Invoke-Wow64CimQuery -ClassName Win32_ShadowStorage } | Should -Throw '*Initialization failure*'
        Should -Invoke Remove-CimSession -Times 1 -Exactly
    }
}

Describe 'Get-ShadowStorageMaxSize' {
    BeforeAll {
        $script:SavedSystemDrive = $env:SystemDrive
    }

    BeforeEach {
        $env:SystemDrive = 'C:'
        Mock Test-Wow64Process { $false }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } {
            [pscustomobject]@{ DeviceID = $script:VolumeId; Capacity = 500GB }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId }; MaxSpace = 1GB }
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId }; MaxSpace = 50GB }
        }
    }

    AfterAll {
        $env:SystemDrive = $script:SavedSystemDrive
    }

    It 'returns the system drive association as a percentage of capacity and in GB' {
        $result = Get-ShadowStorageMaxSize
        $result.Drive | Should -Be 'C:'
        $result.MaxSpacePercent | Should -Be 10
        $result.MaxSpaceGB | Should -Be 50
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter {
            $ClassName -eq 'Win32_Volume' -and $Filter -eq "DriveLetter='C:'"
        }
    }

    It 'rounds both values to two decimals' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } {
            [pscustomobject]@{ DeviceID = $script:VolumeId; Capacity = 300GB }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId }; MaxSpace = 20GB + 123456789 }
        }
        $result = Get-ShadowStorageMaxSize
        $result.MaxSpacePercent | Should -Be 6.7
        $result.MaxSpaceGB | Should -Be 20.11
    }

    It 'matches the association by volume GUID among several records, whatever their order' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId }; MaxSpace = 1GB }
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId.ToUpper() }; MaxSpace = 2GB }
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId.ToUpper() }; MaxSpace = 25GB }
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId }; MaxSpace = 3GB }
        }
        $result = Get-ShadowStorageMaxSize
        $result.MaxSpaceGB | Should -Be 25
        $result.MaxSpacePercent | Should -Be 5
    }

    It 'uses the first volume when the volume query returns more than one' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } {
            [pscustomobject]@{ DeviceID = $script:VolumeId; Capacity = 500GB }
            [pscustomobject]@{ DeviceID = $script:OtherId; Capacity = 100GB }
        }
        $result = Get-ShadowStorageMaxSize
        $result.MaxSpacePercent | Should -Be 10
        $result.MaxSpaceGB | Should -Be 50
    }

    It 'throws when the system drive has no shadow storage association' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId }; MaxSpace = 1GB }
        }
        { Get-ShadowStorageMaxSize } | Should -Throw '*no shadow storage association for C:*'
    }

    It 'throws when no volume matches the system drive' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } { }
        { Get-ShadowStorageMaxSize } | Should -Throw '*no volume found for C:*'
    }

    It 'throws when SystemDrive is empty' {
        $env:SystemDrive = ''
        { Get-ShadowStorageMaxSize } | Should -Throw '*SystemDrive environment variable is not set*'
    }

    It 'reads the shadow storage through the 64-bit provider from 32-bit PowerShell on 64-bit Windows' {
        # A plain Win32_ShadowStorage query fails there with "Initialization failure".
        Mock Test-Wow64Process { $true }
        Mock Invoke-Wow64CimQuery -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId }; MaxSpace = 50GB }
        }
        (Get-ShadowStorageMaxSize).MaxSpaceGB | Should -Be 50
        Should -Invoke Invoke-Wow64CimQuery -Times 1 -Exactly
        Should -Invoke Get-CimInstance -Times 0 -Exactly -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' }
    }

    It 'reads the shadow storage with Get-CimInstance in a native-bitness process' {
        Mock Invoke-Wow64CimQuery { throw 'must not be used' }
        $null = Get-ShadowStorageMaxSize
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' }
        Should -Invoke Invoke-Wow64CimQuery -Times 0 -Exactly
    }
}

Describe 'Test-ShadowCimCommandAvailable' {
    It 'is true when Get-CimInstance exists in a native-bitness process' {
        Mock Test-Wow64Process { $false }
        Mock Get-Command { [pscustomobject]@{ Name = $Name } }
        Test-ShadowCimCommandAvailable | Should -BeTrue
        Should -Invoke Get-Command -Times 1 -Exactly -ParameterFilter { $Name -eq 'Get-CimInstance' }
    }

    It 'is false when Get-CimInstance is missing' {
        Mock Test-Wow64Process { $false }
        Mock Get-Command { }
        Test-ShadowCimCommandAvailable | Should -BeFalse
    }

    It 'also needs the session commands under WOW64, and is false without them' {
        Mock Test-Wow64Process { $true }
        Mock Get-Command { [pscustomobject]@{ Name = $Name } } -ParameterFilter { $Name -eq 'Get-CimInstance' }
        Mock Get-Command { } -ParameterFilter { $Name -eq 'New-CimSession' }
        Test-ShadowCimCommandAvailable | Should -BeFalse
    }

    It 'is false under WOW64 when only Remove-CimSession is missing' {
        Mock Test-Wow64Process { $true }
        Mock Get-Command { [pscustomobject]@{ Name = $Name } } -ParameterFilter { $Name -ne 'Remove-CimSession' }
        Mock Get-Command { } -ParameterFilter { $Name -eq 'Remove-CimSession' }
        Test-ShadowCimCommandAvailable | Should -BeFalse
    }

    It 'does not need the session commands in a native-bitness process' {
        Mock Test-Wow64Process { $false }
        Mock Get-Command { [pscustomobject]@{ Name = $Name } } -ParameterFilter { $Name -eq 'Get-CimInstance' }
        Mock Get-Command { } -ParameterFilter { $Name -ne 'Get-CimInstance' }
        Test-ShadowCimCommandAvailable | Should -BeTrue
    }
}

Describe 'Get-ShadowStorageMaxSizeResult' {
    BeforeAll {
        $script:SavedSystemDrive = $env:SystemDrive
        $script:SavedCulture = [System.Globalization.CultureInfo]::CurrentCulture
    }

    BeforeEach {
        # Start from a known culture; the de-DE test below switches it to prove the row does not
        # depend on it.
        [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
        $env:SystemDrive = 'C:'
        Mock Test-Wow64Process { $false }
        Mock Test-ShadowCimCommandAvailable { $true }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } {
            [pscustomobject]@{ DeviceID = $script:VolumeId; Capacity = 500GB }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId }; MaxSpace = 1GB }
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId }; MaxSpace = 50GB }
        }
    }

    AfterEach {
        [System.Globalization.CultureInfo]::CurrentCulture = $script:SavedCulture
    }

    AfterAll {
        $env:SystemDrive = $script:SavedSystemDrive
    }

    It 'returns the percent|GB row and exit code 0 on success' {
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly '10|50'
        $result.ExitCode | Should -Be 0
    }

    It 'keeps the source interpolation: two-decimal values with no fixed padding' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } {
            [pscustomobject]@{ DeviceID = $script:VolumeId; Capacity = 300GB }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId }; MaxSpace = 20GB + 123456789 }
        }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly '6.7|20.11'
        $result.ExitCode | Should -Be 0
    }

    It 'returns the error row and exit code 0 when the query fails' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } { throw 'Initialization failure' }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 0
    }

    It 'returns the error row and exit code 0 when the volume query fails' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } { throw 'Access denied' }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 0
    }

    It 'returns the error row and exit code 0 when no association matches the system volume' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:OtherId }; MaxSpace = 1GB }
        }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 0
    }

    It 'returns the error row and exit code 0 when no volume matches the system drive' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } { }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 0
    }

    It 'returns the error row and exit code 1 when SystemDrive is empty' {
        $env:SystemDrive = ''
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 1
        Should -Invoke Get-CimInstance -Times 0 -Exactly
    }

    It 'returns the error row and exit code 1 when the CIM commands are not available' {
        Mock Test-ShadowCimCommandAvailable { $false }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 1
        Should -Invoke Get-CimInstance -Times 0 -Exactly
    }

    It 'emits exactly one two-column row object and nothing else on the success stream, for <Case>' -ForEach @(
        @{ Case = 'success'; Setup = { }; Row = '10|50'; ExitCode = 0 }
        @{ Case = 'a failed query'; Setup = { Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } { throw 'Initialization failure' } }; Row = 'Error|Could not determine the Shadow Storage MaxSpace'; ExitCode = 0 }
        @{ Case = 'an empty SystemDrive'; Setup = { $env:SystemDrive = '' }; Row = 'Error|Could not determine the Shadow Storage MaxSpace'; ExitCode = 1 }
    ) {
        & $Setup
        # 4>$null drops the verbose stream, so only the success stream is counted.
        $out = @(Get-ShadowStorageMaxSizeResult -Verbose 4>$null)
        $out.Count | Should -Be 1
        $out[0].Row | Should -Not -Match "[\r\n]"
        @($out[0].Row -split '\|').Count | Should -Be 2
        # The expected row and exit code prove the case's Setup took effect.
        $out[0].Row | Should -BeExactly $Row
        $out[0].ExitCode | Should -Be $ExitCode
    }

    It 'writes a decimal point under a comma-decimal culture, as the pinned source did (string interpolation is culture-invariant)' {
        [System.Globalization.CultureInfo]::CurrentCulture = New-Object -TypeName System.Globalization.CultureInfo -ArgumentList 'de-DE'
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Volume' } {
            [pscustomobject]@{ DeviceID = $script:VolumeId; Capacity = 300GB }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } {
            [pscustomobject]@{ Volume = [pscustomobject]@{ DeviceID = $script:VolumeId }; MaxSpace = 20GB + 123456789 }
        }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly '6.7|20.11'
        $result.ExitCode | Should -Be 0
    }

    It 'returns the error row and exit code 1 when SystemDrive is only a backslash' {
        $env:SystemDrive = '\'
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 1
        Should -Invoke Get-CimInstance -Times 0 -Exactly
    }

    It 'puts the exception detail on the verbose stream only, never in the row' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_ShadowStorage' } { throw 'Initialization failure' }
        $all = @(Get-ShadowStorageMaxSizeResult -Verbose 4>&1)
        $verbose = @($all | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] })
        $verbose.Message -join ' ' | Should -Match 'Initialization failure'
        $rows = @($all | Where-Object { $_ -isnot [System.Management.Automation.VerboseRecord] })
        $rows.Count | Should -Be 1
        $rows[0].Row | Should -BeExactly $script:ErrorRow
    }
}

Describe 'Get-ShadowStorageMaxSizeResult with the real command check' {
    BeforeAll {
        $script:SavedSystemDrive = $env:SystemDrive
    }

    AfterAll {
        $env:SystemDrive = $script:SavedSystemDrive
    }

    It 'returns the error row and exit code 1 under WOW64 when Remove-CimSession is unavailable' {
        $env:SystemDrive = 'C:'
        Mock Test-Wow64Process { $true }
        Mock Get-Command { [pscustomobject]@{ Name = $Name } } -ParameterFilter { $Name -ne 'Remove-CimSession' }
        Mock Get-Command { } -ParameterFilter { $Name -eq 'Remove-CimSession' }
        Mock Get-CimInstance { throw 'must not be used' }
        $result = Get-ShadowStorageMaxSizeResult
        $result.Row | Should -BeExactly $script:ErrorRow
        $result.ExitCode | Should -Be 1
        Should -Invoke Get-CimInstance -Times 0 -Exactly
    }
}

Describe 'GetSystemDriveShadowStorageMaxSize-Package.ps1' {
    BeforeAll {
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
        $script:Lines = @(Get-Content -LiteralPath $script:Target.Path)
    }

    It 'requires Windows PowerShell 5.1 and enables strict mode 3.0 at the top level' {
        $script:Ast.Extent.Text | Should -Match '(?m)^#Requires -Version 5\.1'
        $strictMode = @(
            $script:Ast.EndBlock.Statements |
                Where-Object { $_ -is [System.Management.Automation.Language.PipelineAst] } |
                ForEach-Object { $_.PipelineElements } |
                Where-Object { $_ -is [System.Management.Automation.Language.CommandAst] -and $_.GetCommandName() -eq 'Set-StrictMode' }
        )
        $strictMode.Count | Should -Be 1
        $strictMode[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ConstantExpressionAst] -and $_.Extent.Text -eq '3.0' } | Should -Not -BeNullOrEmpty
    }

    It 'the body is one call, the row write, and exit with the code' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $topLevel.Count | Should -Be 4
        $topLevel[0].Extent.Text | Should -Match '^Set-StrictMode'
        $topLevel[1] | Should -BeOfType [System.Management.Automation.Language.AssignmentStatementAst]
        $calls = @($topLevel[1].Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $calls.Count | Should -Be 1
        $calls[0].GetCommandName() | Should -Be 'Get-ShadowStorageMaxSizeResult'
        $topLevel[2].Extent.Text | Should -Be 'Write-Output $result.Row'
        $topLevel[3] | Should -BeOfType [System.Management.Automation.Language.ExitStatementAst]
        $topLevel[3].Pipeline.Extent.Text | Should -Be '$result.ExitCode'
    }

    It 'imports no module and requires none' {
        $names = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $names | Where-Object { $_ -in @('Import-Module', 'ipmo', 'Install-Module', 'Add-Type') } | Should -BeNullOrEmpty
        @($script:Ast.ScriptRequirements.RequiredModules).Count | Should -Be 0
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.UsingStatementAst] }, $true)) | Should -BeNullOrEmpty
        $script:Ast.Extent.Text | Should -Not -Match 'StorageHealth\.psd1|Import-Module'
    }

    It 'comments every SilentlyContinue or Ignore on the same line or the line above (R-06)' {
        $uses = @($script:Ast.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandParameterAst] -and $n.ParameterName -eq 'ErrorAction' -and
                    $n.Parent.CommandElements[[array]::IndexOf($n.Parent.CommandElements, $n) + 1].Extent.Text -in @('SilentlyContinue', 'Ignore')
                }, $true))
        $uses.Count | Should -BeGreaterThan 0
        foreach ($use in $uses) {
            $line = $use.Extent.StartLineNumber
            $text = $script:Lines[$line - 1] + ' ' + $script:Lines[$line - 2]
            $text | Should -Match '#' -Because "the -ErrorAction at line $line needs an explanatory comment"
        }
    }

    It 'uses -ErrorAction Stop on the CIM reads whose failure the wrapper handles' {
        $text = $script:Ast.Extent.Text
        $text | Should -Match 'Get-CimInstance -ClassName \$ClassName -ErrorAction Stop'
        $text | Should -Match 'Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter=''\$drive''" -ErrorAction Stop'
        $text | Should -Match 'New-CimSession -ErrorAction Stop'
        $text | Should -Match 'Get-ShadowStorageMaxSize -ErrorAction Stop'
    }

    It 'removes the CIM session in a finally block' {
        $func = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Wow64CimQuery' }, $true))
        $func.Count | Should -Be 1
        $try = @($func[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] }, $true))
        $try.Count | Should -Be 1
        $try[0].Finally.Extent.Text | Should -Match 'Remove-CimSession'
    }

    It 'names the pinned provenance line exactly' {
        $expected = 'Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/FileSystem/GetSystemDriveShadowStorageMaxSize-Package.ps1, Modules/StorageHealth/Public/Get-ShadowStorageMaxSize.ps1, Modules/StorageHealth/Private/ShadowCim.ps1.'
        @($script:Lines | Where-Object { $_.Trim() -eq $expected }).Count | Should -Be 1
    }

    It 'mentions the old wrapper path only on the provenance line' {
        @($script:Lines | Where-Object { $_ -match 'Scripts/FileSystem|Scripts\\FileSystem' }).Count | Should -Be 1
    }

    It 'uses no Write-Host and never launches another PowerShell' {
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Host' }, $true)) |
            Should -BeNullOrEmpty
        $names = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $strings = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        $names + $strings | Where-Object { $_ -match 'powershell(\.exe)?$|pwsh|sysnative' } | Should -BeNullOrEmpty
    }

    It 'declares no SupportsShouldProcess because it changes nothing' {
        $binding = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.NamedAttributeArgumentAst] -and $n.ArgumentName -eq 'SupportsShouldProcess' }, $true))
        $binding | Should -BeNullOrEmpty
        $script:Ast.Extent.Text | Should -Not -Match '\$PSCmdlet\.ShouldProcess'
        $script:Ast.Extent.Text | Should -Not -Match '(?m)^\s*(New-Item|Remove-Item|Set-Content|Out-File|Set-ItemProperty|Start-Process)\b'
    }

    It 'has no empty catch block' {
        $catchBlocks = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))
        $catchBlocks.Count | Should -BeGreaterThan 0
        foreach ($catch in $catchBlocks) {
            @($catch.Body.Statements).Count | Should -BeGreaterThan 0
        }
    }
}
