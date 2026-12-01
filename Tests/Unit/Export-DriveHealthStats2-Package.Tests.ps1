#Requires -Version 5.1
# Pester tests for Packages/FileSystem/Export-DriveHealthStats2-Package.ps1
# Behavior tests mock every machine call and never execute the script body. The inlined
# functions are extracted as top-level functions with Get-ScriptFunctionDefinition.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    Register-CommandStub -Name Get-CimInstance -Parameter ClassName, Namespace, Filter, OperationTimeoutSec
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    function New-SmartBuffer {
        # A 512-byte MSStorageDriver_FailurePredictData VendorSpecific buffer: 2 header bytes, then
        # one 12-byte record per attribute ID in $Values (ID, 2 flags, value, worst, 6 raw, reserved).
        param([System.Collections.IDictionary]$Values)
        $buffer = New-Object byte[] 512
        $offset = 2
        foreach ($entry in $Values.GetEnumerator()) {
            $buffer[$offset] = [byte]$entry.Key
            $buffer[$offset + 1] = 0x33
            $buffer[$offset + 3] = [byte]$entry.Value
            $buffer[$offset + 4] = [byte]$entry.Value
            $buffer[$offset + 5] = 7
            $offset += 12
        }
        , $buffer
    }
}

AfterAll {
    Remove-CommandStub -Name Get-CimInstance
}

Describe 'ConvertFrom-SmartVendorSpecific' {
    It 'returns one record per used slot, each with its own fields' {
        $buffer = New-SmartBuffer -Values ([ordered]@{ 5 = 100; 197 = 98 })
        $buffer[2 + 12 + 10] = 9
        $result = @(ConvertFrom-SmartVendorSpecific -VendorSpecific $buffer)
        $result.Count | Should -Be 2
        @($result.AttrID) | Should -Be @(5, 197)
        @($result.AttrValue) | Should -Be @(100, 98)
        $result[0].StatusFlag1 | Should -Be 0x33
        $result[1].Raws | Should -Be @(7, 0, 0, 0, 0, 9)
    }

    It 'ignores bytes past the 30-entry attribute table' {
        $buffer = New-SmartBuffer -Values ([ordered]@{ 9 = 99 })
        $buffer[2 + 30 * 12] = 200
        $result = @(ConvertFrom-SmartVendorSpecific -VendorSpecific $buffer)
        @($result.AttrID) | Should -Be @(9)
    }

    It 'returns nothing for an empty buffer' {
        ConvertFrom-SmartVendorSpecific -VendorSpecific @() | Should -BeNullOrEmpty
    }
}

Describe 'Get-DriveHealth -Source Wmi' {
    BeforeEach {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Disk' } {
            [pscustomobject]@{ FriendlyName = 'Disk A'; SerialNumber = 'SN-A'; BusType = 11; FirmwareVersion = '1.0'; Path = '\\?\scsi#disk&ven_a#4&aaa&0&000000#{53f56307}' }
            [pscustomobject]@{ FriendlyName = 'Disk B'; SerialNumber = 'SN-B'; BusType = 17; FirmwareVersion = '2.0'; Path = '\\?\scsi#disk&ven_b#4&bbb&0&000100#{53f56307}' }
            [pscustomobject]@{ FriendlyName = 'Disk C'; SerialNumber = 'SN-C'; BusType = 11; FirmwareVersion = '3.0'; Path = '\\?\scsi#disk&ven_c#4&ccc&0&000200#{53f56307}' }
            [pscustomobject]@{ FriendlyName = 'Virtual'; SerialNumber = 'SN-V'; BusType = 15; FirmwareVersion = '0'; Path = '\\?\scsi#disk&ven_v#4&vvv&0&000300#{53f56307}' }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSStorageDriver_FailurePredictData' } {
            [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_A\4&aaa&0&000000_0'; VendorSpecific = (New-SmartBuffer -Values ([ordered]@{ 5 = 100; 9 = 50; 187 = 99; 188 = 98; 197 = 97; 198 = 96 })) }
            [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_B\4&bbb&0&000100_0'; VendorSpecific = (New-SmartBuffer -Values ([ordered]@{ 5 = 80; 187 = 70 })) }
            [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_V\4&vvv&0&000300_0'; VendorSpecific = (New-SmartBuffer -Values ([ordered]@{ 5 = 1 })) }
        }
    }

    It 'puts each attribute''s own value in its column' {
        $a = @(Get-DriveHealth) | Where-Object SerialNumber -eq 'SN-A'
        @($a.ReallocatedSectorsCount, $a.ReportedUncorrectableErrors, $a.CommandTimeout, $a.CurrentPendingSectorCount, $a.UncorrectableSectorCount) |
            Should -Be @(100, 99, 98, 97, 96)
        @($a.FriendlyName, $a.BusType, $a.FirmwareVersion) | Should -Be @('Disk A', 11, '1.0')
        $a.DriveLetter | Should -BeNullOrEmpty
    }

    It 'leaves an attribute the disk does not report empty instead of carrying it over' {
        $b = @(Get-DriveHealth) | Where-Object SerialNumber -eq 'SN-B'
        @($b.ReallocatedSectorsCount, $b.ReportedUncorrectableErrors) | Should -Be @(80, 70)
        $b.CommandTimeout | Should -BeNullOrEmpty
        $b.UncorrectableSectorCount | Should -BeNullOrEmpty
    }

    It 'returns objects only for listed bus types with SMART data' {
        @(Get-DriveHealth | ForEach-Object SerialNumber) | Should -Be @('SN-A', 'SN-B')
    }

    It 'skips a disk whose Path has fewer than three # segments instead of throwing under StrictMode 3' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Disk' } {
            [pscustomobject]@{ FriendlyName = 'Short'; SerialNumber = 'SN-S'; BusType = 11; FirmwareVersion = '1'; Path = '\\?\short#x' }
            [pscustomobject]@{ FriendlyName = 'Ok'; SerialNumber = 'SN-O'; BusType = 11; FirmwareVersion = '1'; Path = '\\?\scsi#disk#inst#{g}' }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSStorageDriver_FailurePredictData' } {
            [pscustomobject]@{ InstanceName = 'SCSI\Disk\inst_0'; VendorSpecific = (New-SmartBuffer -Values ([ordered]@{ 5 = 100 })) }
        }
        @(Get-DriveHealth -Source Wmi | ForEach-Object FriendlyName) | Should -Be @('Ok')
    }

    It 'bounds the Wmi-branch MSFT_Disk query with a 10-second operation timeout' {
        $null = @(Get-DriveHealth -Source Wmi)
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter {
            $ClassName -eq 'MSFT_Disk' -and $Namespace -eq 'root/Microsoft/Windows/Storage' -and $OperationTimeoutSec -eq 10
        }
    }

    It 'bounds the Wmi-branch FailurePredictData query with a 10-second operation timeout' {
        $null = @(Get-DriveHealth -Source Wmi)
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter {
            $ClassName -eq 'MSStorageDriver_FailurePredictData' -and $Namespace -eq 'root\WMI' -and $OperationTimeoutSec -eq 10
        }
    }
}

Describe 'Get-DriveHealth -Source Smartctl' {
    BeforeAll {
        $smartctlC = @(
            'smartctl 7.4 2023-08-01 r5530 [x86_64-w64-mingw32-w10-22H2] (sf-7.4-1)'
            'ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE'
            '  5 Reallocated_Sector_Ct   0x0033   100   100   010    Pre-fail  Always       -       0'
            '187 Reported_Uncorrect      0x0032   099   099   000    Old_age   Always       -       1'
            '188 Command_Timeout         0x0032   098   098   000    Old_age   Always       -       2'
            '197 Current_Pending_Sector  0x0012   097   097   000    Old_age   Always       -       3'
            '198 Offline_Uncorrectable   0x0010   096   096   000    Old_age   Offline      -       4'
        )
        $smartctlD = @(
            '  5 Reallocated_Sector_Ct   0x0033   090   090   010    Pre-fail  Always       -       12'
        )
    }

    BeforeEach {
        Mock Find-Smartctl { 'C:\smartmontools\bin\smartctl.exe' }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
            [pscustomobject]@{ DeviceID = 'C:' }
            [pscustomobject]@{ DeviceID = 'D:' }
            [pscustomobject]@{ DeviceID = 'E:' }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Partition' } {
            # Filter is "DriveLetter='C'" (one letter in single quotes).
            $letter = $Filter -replace "^DriveLetter='(.)'$", '$1'
            [pscustomobject]@{ DiskNumber = [int][char]$letter - [int][char]'C' }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Disk' } {
            # Filter is "Number=<n>".
            $number = [int]($Filter -replace '^Number=', '')
            [pscustomobject]@{ FriendlyName = "Disk $number"; SerialNumber = "SN-$number"; BusType = 11; FirmwareVersion = '1.0' }
        }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'C:' } { $smartctlC }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'D:' } { $smartctlD }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'E:' } { 'Read SMART Data failed' }
    }

    It 'reports every fixed drive with attributes, not only the last one' {
        $result = @(Get-DriveHealth -Source Smartctl)
        @($result.DriveLetter) | Should -Be @('C:', 'D:')
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter { $Filter -eq 'DriveType=3' }
    }

    It 'reads the VALUE column of each attribute and the disk details once per drive' {
        $result = @(Get-DriveHealth -Source Smartctl)
        $c = $result[0]
        @($c.ReallocatedSectorsCount, $c.ReportedUncorrectableErrors, $c.CommandTimeout, $c.CurrentPendingSectorCount, $c.UncorrectableSectorCount) |
            Should -Be @(100, 99, 98, 97, 96)
        @($c.FriendlyName, $c.SerialNumber) | Should -Be @('Disk 0', 'SN-0')
        $d = $result[1]
        @($d.ReallocatedSectorsCount, $d.SerialNumber) | Should -Be @(90, 'SN-1')
        $d.ReportedUncorrectableErrors | Should -BeNullOrEmpty
        Should -Invoke Get-CimInstance -Times 2 -Exactly -ParameterFilter { $ClassName -eq 'MSFT_Partition' }
    }

    It 'throws one clear error up front when smartctl is not on PATH' {
        Mock Find-Smartctl { }
        { Get-DriveHealth -Source Smartctl -ErrorAction SilentlyContinue } | Should -Throw '*smartctl.exe was not found on PATH*'
        Should -Invoke Get-CimInstance -Times 0 -Exactly
        Should -Invoke Invoke-Smartctl -Times 0 -Exactly
    }

    It 'reports empty disk columns when no partition matches a fixed drive' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Partition' } { }
        $result = @(Get-DriveHealth -Source Smartctl)
        $c = $result | Where-Object DriveLetter -eq 'C:' | Select-Object -First 1
        @($c.FriendlyName, $c.SerialNumber, $c.BusType, $c.FirmwareVersion) | Should -BeNullOrEmpty
        @($c.ReallocatedSectorsCount, $c.ReportedUncorrectableErrors, $c.CommandTimeout, $c.CurrentPendingSectorCount, $c.UncorrectableSectorCount) |
            Should -Be @(100, 99, 98, 97, 96)
    }

    It 'bounds every CIM lookup with a 10-second operation timeout and the Storage namespace' {
        $null = @(Get-DriveHealth -Source Smartctl)
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter {
            $ClassName -eq 'Win32_LogicalDisk' -and $Filter -eq 'DriveType=3' -and $OperationTimeoutSec -eq 10
        }
        Should -Invoke Get-CimInstance -Times 2 -Exactly -ParameterFilter {
            $ClassName -eq 'MSFT_Partition' -and $Namespace -eq 'root/Microsoft/Windows/Storage' -and $OperationTimeoutSec -eq 10 -and $Filter -like "DriveLetter='*'"
        }
        Should -Invoke Get-CimInstance -Times 2 -Exactly -ParameterFilter {
            $ClassName -eq 'MSFT_Disk' -and $Namespace -eq 'root/Microsoft/Windows/Storage' -and $OperationTimeoutSec -eq 10 -and $Filter -like 'Number=*'
        }
    }

    It 'does not charge CIM time against the smartctl budget' {
        # Four drives with a slow partition lookup (4 x 700 ms = 2.8 s of CIM time). With a 2000 ms
        # smartctl budget, charging the CIM time against it (the round-2 N1 defect) would spend the
        # budget before the fourth drive and drop it. Only smartctl time is charged, so every drive
        # still gets a row.
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
            [pscustomobject]@{ DeviceID = 'C:' }
            [pscustomobject]@{ DeviceID = 'D:' }
            [pscustomobject]@{ DeviceID = 'E:' }
            [pscustomobject]@{ DeviceID = 'F:' }
        }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'E:' } { $smartctlC }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'F:' } { $smartctlC }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Partition' } {
            Start-Sleep -Milliseconds 700
            [pscustomobject]@{ DiskNumber = 0 }
        }
        $result = @(Get-DriveHealth -Source Smartctl -SmartctlBudgetMs 2000)
        @($result.DriveLetter) | Should -Be @('C:', 'D:', 'E:', 'F:')
        Should -Invoke Invoke-Smartctl -Times 4 -Exactly
    }

    It 'skips a drive reached after the smartctl budget is spent without calling smartctl' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
            [pscustomobject]@{ DeviceID = 'C:' }
            [pscustomobject]@{ DeviceID = 'D:' }
        }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'C:' } {
            Start-Sleep -Milliseconds 2100
            $smartctlC
        }
        $result = @(Get-DriveHealth -Source Smartctl -SmartctlBudgetMs 2000 -ErrorVariable budgetErr -ErrorAction SilentlyContinue)
        @($result.DriveLetter) | Should -Be @('C:')
        "$budgetErr" | Should -Match 'smartctl runtime budget of 2000 ms was spent before reading D:'
        Should -Invoke Invoke-Smartctl -Times 1 -Exactly
    }

    It 'passes the resolved smartctl path to every Invoke-Smartctl call' {
        $null = @(Get-DriveHealth -Source Smartctl)
        Should -Invoke Invoke-Smartctl -Times 3 -Exactly -ParameterFilter { $Path -eq 'C:\smartmontools\bin\smartctl.exe' }
    }

    It 'passes the remaining budget, not a constant, to the next drive' {
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
            [pscustomobject]@{ DeviceID = 'C:' }
            [pscustomobject]@{ DeviceID = 'D:' }
        }
        # The first drive spends part of the budget, so the second drive must receive the
        # remainder, not a fresh budget (round-3 M09).
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'C:' } {
            Start-Sleep -Milliseconds 800
            $smartctlC
        }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'D:' } { $smartctlD }
        $result = @(Get-DriveHealth -Source Smartctl -SmartctlBudgetMs 2000)
        @($result.DriveLetter) | Should -Be @('C:', 'D:')
        Should -Invoke Invoke-Smartctl -Times 1 -Exactly -ParameterFilter { $Device -eq 'D:' -and $TimeoutMilliseconds -lt 2000 }
    }
}

Describe 'Find-Smartctl' {
    BeforeEach {
        $script:savedPath = $env:Path
        $script:pathChecks = @()
        $script:driveTypeCalls = @()
        $script:driveTypes = @{}
        Mock Test-SmartctlFile {
            # [System.IO.File]::Exists on a drive-letter path never throws on any host, so the
            # file check is mocked to keep the test hermetic; Find-Smartctl is Windows-only.
            $script:pathChecks += $Directory
            $Directory -like '*tools*'
        }
        Mock Get-LocalDriveType {
            $script:driveTypeCalls += $Letter
            if ($script:driveTypes.ContainsKey($Letter)) { $script:driveTypes[$Letter] } else { 'Fixed' }
        }
    }

    AfterEach {
        $env:Path = $script:savedPath
    }

    It 'returns the full path of the first smartctl.exe on the PATH' {
        $env:Path = 'C:\first;C:\tools'
        Find-Smartctl | Should -Be ([System.IO.Path]::Combine('C:\tools', 'smartctl.exe'))
        @($script:pathChecks).Count | Should -Be 2
    }

    It 'accepts a drive-rooted entry written with a forward slash and probes it normalized' {
        $env:Path = 'C:/tools'
        Find-Smartctl | Should -Be ([System.IO.Path]::Combine('C:\tools', 'smartctl.exe'))
        @($script:pathChecks) | Should -Be @('C:\tools')
    }

    It 'skips a drive-relative entry such as C:tools without touching it' {
        $env:Path = 'C:tools'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 0
    }

    It 'returns nothing when no smartctl.exe is on the PATH' {
        $env:Path = 'C:\first;C:\second'
        Find-Smartctl | Should -BeNullOrEmpty
    }

    It 'skips empty and malformed PATH entries and finds the first real match' {
        $env:Path = ';;C:\odd"dir;C:\tools'
        Find-Smartctl | Should -Be ([System.IO.Path]::Combine('C:\tools', 'smartctl.exe'))
        @($script:pathChecks -like '*tools*').Count | Should -Be 1
    }

    # Windows only: '|' is an invalid path character on .NET Framework and .NET on Windows,
    # but not on macOS or Linux, where only NUL is (and NUL cannot survive in $env:Path). '"' is
    # invalid only on .NET Framework, so it would not exercise the guard on PowerShell 7.
    It 'never probes a PATH entry holding a character Windows rejects' -Skip:([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
        $env:Path = 'C:\odd|dir;C:\tools'
        Find-Smartctl | Should -Be ([System.IO.Path]::Combine('C:\tools', 'smartctl.exe'))
        @($script:pathChecks) | Should -Be @('C:\tools')
    }

    It 'never touches a UNC entry' {
        $env:Path = '\\server\share'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 0
    }

    It 'never touches a forward-slash UNC entry' {
        $env:Path = '//server/share'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 0
    }

    It 'never touches a relative entry' {
        $env:Path = 'relative'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 0
    }

    It 'never touches an unexpanded %VAR% entry' {
        $env:Path = '%SystemRoot%\System32'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 0
    }

    It 'never touches an entry on a Network drive' {
        $script:driveTypes['Z'] = 'Network'
        $env:Path = '{0}:\tools' -f 'Z'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 1
    }

    It 'never touches an entry on a CDRom or Removable drive' {
        $script:driveTypes['E'] = 'CDRom'
        $script:driveTypes['F'] = 'Removable'
        $env:Path = '{0}:\tools;{1}:\tools' -f 'E', 'F'
        Find-Smartctl | Should -BeNullOrEmpty
        @($script:pathChecks).Count | Should -Be 0
        @($script:driveTypeCalls).Count | Should -Be 2
    }

    It 'skips a remote entry and still finds smartctl.exe on a later fixed drive' {
        $script:driveTypes['Z'] = 'Network'
        $env:Path = '{0}:\tools;C:\tools' -f 'Z'
        Find-Smartctl | Should -Be ([System.IO.Path]::Combine('C:\tools', 'smartctl.exe'))
        @($script:pathChecks).Count | Should -Be 1
        @($script:pathChecks -like '*tools*').Count | Should -Be 1
    }

    It 'looks up the drive type once per letter, not once per entry' {
        $env:Path = 'C:\first;C:\tools'
        Find-Smartctl | Should -Be ([System.IO.Path]::Combine('C:\tools', 'smartctl.exe'))
        @($script:driveTypeCalls).Count | Should -Be 1
        @($script:driveTypeCalls) | Should -Be @('C')
    }
}

Describe 'Invoke-Smartctl' {
    BeforeAll {
        # A CodeMethod backed by a real static .NET method reproduces the .NET Framework Start
        # failure faithfully: Start throws a Win32Exception, which PowerShell wraps as a
        # MethodInvocationException. A ScriptMethod cannot reproduce this (its throw is wrapped a
        # level deeper).
        if (-not ('SmartctlProcessFake' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Management.Automation;

public static class SmartctlProcessFake {
    public static bool StartThrows = false;
    public static int StartCalls = 0;
    public static object Start(PSObject self) {
        StartCalls++;
        if (StartThrows) {
            throw new System.ComponentModel.Win32Exception("The system cannot find the file specified");
        }
        return true;
    }
}
'@
        }
    }

    BeforeEach {
        $script:smartctlLines = @()
        $script:smartctlExitCode = 0
        $script:smartctlExited = $true
        $script:smartctlHasExited = $true
        $script:smartctlStopConfirmed = $true
        $script:smartctlStdoutPending = $false
        $script:smartctlDisposed = $false
        $script:smartctlCalls = @()
        $script:smartctlWaits = @()
        $script:lastSmartctlProcess = $null
        [SmartctlProcessFake]::StartThrows = $false
        [SmartctlProcessFake]::StartCalls = 0
        Mock Stop-Process { }
        Mock New-Object {
            $process = [pscustomobject]@{}
            $process | Add-Member -MemberType NoteProperty -Name Id -Value 12345
            # StartInfo is one NoteProperty object so the FileName and Arguments the package sets
            # stay on it and can be asserted (a ScriptProperty would rebuild it on every read).
            $process | Add-Member -MemberType NoteProperty -Name StartInfo -Value ([pscustomobject]@{
                    FileName = ''; Arguments = ''; UseShellExecute = $false
                    RedirectStandardOutput = $true; RedirectStandardError = $true
                })
            $process | Add-Member -MemberType CodeMethod -Name Start -Value ([SmartctlProcessFake].GetMethod('Start'))
            $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
                param([int]$Milliseconds = -1)
                $script:smartctlCalls += 'WaitForExit'
                $script:smartctlWaits += $Milliseconds
                if ($script:smartctlWaits.Count -gt 1) { $script:smartctlStopConfirmed } else { $script:smartctlExited }
            }
            $process | Add-Member -MemberType ScriptProperty -Name HasExited -Value { $script:smartctlHasExited }
            $process | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
                $script:smartctlCalls += 'Dispose'
                $script:smartctlDisposed = $true
            }
            $process | Add-Member -MemberType ScriptProperty -Name ExitCode -Value { $script:smartctlExitCode }
            $process | Add-Member -MemberType ScriptProperty -Name StandardOutput -Value {
                $so = [pscustomobject]@{}
                $so | Add-Member -MemberType ScriptMethod -Name ReadToEndAsync -Value {
                    $script:smartctlCalls += 'StdOut.ReadToEndAsync'
                    if ($script:smartctlStdoutPending) {
                        # A read that never reaches end of stream, as when a child holds the pipe.
                        (New-Object 'System.Threading.Tasks.TaskCompletionSource[string]').Task
                    }
                    else {
                        [System.Threading.Tasks.Task]::FromResult(($script:smartctlLines -join "`r`n") + "`r`n")
                    }
                }
                $so
            }
            $process | Add-Member -MemberType ScriptProperty -Name StandardError -Value {
                $se = [pscustomobject]@{}
                $se | Add-Member -MemberType ScriptMethod -Name ReadToEndAsync -Value {
                    $script:smartctlCalls += 'StdErr.ReadToEndAsync'
                    [System.Threading.Tasks.Task]::FromResult('')
                }
                $se
            }
            $script:lastSmartctlProcess = $process
            $process
        } -ParameterFilter { $TypeName -eq 'System.Diagnostics.Process' }
    }

    It 'returns the output for a disk-state exit bit' {
        $script:smartctlLines = @('attribute table')
        $script:smartctlExitCode = 32
        @(Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe') | Should -Be @('attribute table')
    }

    It 'writes an error for exit bit 2 when no attribute table was printed' {
        $script:smartctlLines = @('Read SMART Data failed: Input/output error')
        $script:smartctlExitCode = 4
        $result = Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match 'smartctl -A C: failed with exit code 4: Read SMART Data failed'
    }

    It 'returns the table for exit bit 2 when the attribute table was still printed' {
        $script:smartctlLines = @(
            'Warning! SMART Attribute Data Structure error: invalid SMART checksum.'
            'ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE'
            '  9 Power_On_Hours          0x0032   099   099   000    Old_age   Always       -       1234'
        )
        $script:smartctlExitCode = 4 + 32
        $result = @(Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue)
        $result.Count | Should -Be 3
        $err | Should -BeNullOrEmpty
    }

    It 'writes an error when smartctl cannot open the device' {
        $script:smartctlLines = @('Smartctl open device: C: failed')
        $script:smartctlExitCode = 2
        $result = Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match 'smartctl -A C: failed with exit code 2'
    }

    It 'stops smartctl and writes an error when it outlives the wait' {
        $script:smartctlExited = $false
        $script:smartctlHasExited = $false
        $result = Invoke-Smartctl -Device 'D:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        Should -Invoke Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -eq 12345 -and $Force }
        "$err" | Should -Match 'smartctl -A D: timed out after 2000 ms and was stopped'
        $script:smartctlWaits | Should -Be @(2000, 1000)
    }

    It 'does not say smartctl was stopped when the stop is not confirmed' {
        $script:smartctlExited = $false
        $script:smartctlHasExited = $false
        $script:smartctlStopConfirmed = $false
        $result = Invoke-Smartctl -Device 'D:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        @($err).Count | Should -Be 1
        "$err" | Should -Match 'smartctl -A D: timed out after 2000 ms and had not exited 1000 ms after it was told to stop'
        "$err" | Should -Not -Match 'was stopped'
        $script:smartctlWaits | Should -Be @(2000, 1000)
    }

    It 'bounds the output read after smartctl exits' {
        $script:smartctlStdoutPending = $true
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -TimeoutMilliseconds 300 -ErrorVariable err -ErrorAction SilentlyContinue
        $watch.Stop()
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match 'smartctl -A C: exited but its output was not read within \d+ ms'
        $watch.ElapsedMilliseconds | Should -BeLessThan 2000
    }

    It 'starts reading both streams before it waits for the process' {
        $script:smartctlLines = @('attribute table')
        $null = Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue
        $stdoutIndex = [array]::IndexOf($script:smartctlCalls, 'StdOut.ReadToEndAsync')
        $stderrIndex = [array]::IndexOf($script:smartctlCalls, 'StdErr.ReadToEndAsync')
        $waitIndex = [array]::IndexOf($script:smartctlCalls, 'WaitForExit')
        $stdoutIndex | Should -BeGreaterOrEqual 0
        $stderrIndex | Should -BeGreaterOrEqual 0
        $stdoutIndex | Should -BeLessThan $waitIndex
        $stderrIndex | Should -BeLessThan $waitIndex
    }

    It 'disposes the process and still lets a Start failure reach the caller' {
        [SmartctlProcessFake]::StartThrows = $true
        { Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' } | Should -Throw
        $script:smartctlDisposed | Should -BeTrue
    }

    It 'stops after a failed Start under SilentlyContinue, as the body calls it' {
        # The same call shape as the body (Get-DriveHealth -ErrorAction SilentlyContinue). A .NET
        # method exception does not stop a function under that preference, so Invoke-Smartctl must
        # throw explicitly: exactly one row, and no process method runs after the failed Start.
        Mock Find-Smartctl { 'C:\smartmontools\bin\smartctl.exe' }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
            [pscustomobject]@{ DeviceID = 'C:' }
            [pscustomobject]@{ DeviceID = 'D:' }
        }
        [SmartctlProcessFake]::StartThrows = $true
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Match '^Drive health could not be read\|Sensor error\|smartctl could not be started: '
        [SmartctlProcessFake]::StartCalls | Should -Be 1
        $script:smartctlCalls | Should -Be @('Dispose')
    }

    It 'keeps an interior blank line from the output' {
        $script:smartctlLines = @('ID# ATTRIBUTE_NAME', '', '  5 Reallocated_Sector_Ct')
        $script:smartctlExitCode = 0
        $result = @(Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe')
        $result.Count | Should -Be 3
        $result[0] | Should -Be 'ID# ATTRIBUTE_NAME'
        $result[1] | Should -Be ''
        $result[2] | Should -Be '  5 Reallocated_Sector_Ct'
    }

    It 'launches smartctl -A from the resolved path for the device' {
        $script:smartctlLines = @('attribute table')
        $script:smartctlExitCode = 0
        $null = Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -ErrorVariable err -ErrorAction SilentlyContinue
        $script:lastSmartctlProcess.StartInfo.FileName | Should -Be 'C:\smartmontools\bin\smartctl.exe'
        $script:lastSmartctlProcess.StartInfo.Arguments | Should -Be '-A C:'
    }

    It 'reads the output when the process exits between the timeout and the stop' {
        $script:smartctlLines = @('attribute table')
        $script:smartctlExitCode = 0
        $script:smartctlExited = $false      # WaitForExit reports a timeout
        $script:smartctlHasExited = $true    # but the process has since exited on its own
        $result = @(Invoke-Smartctl -Device 'C:' -Path 'C:\smartmontools\bin\smartctl.exe' -TimeoutMilliseconds 2000 -ErrorVariable err -ErrorAction SilentlyContinue)
        $result | Should -Be @('attribute table')
        $err | Should -BeNullOrEmpty
        Should -Invoke Stop-Process -Times 0 -Exactly
    }
}

Describe 'Format-DriveHealthRow' {
    It 'formats a fully-reported drive as its eight-column line' {
        $health = [pscustomobject]@{
            DriveLetter                 = 'C:'
            FriendlyName                = 'Disk0'
            SerialNumber                = 'S0'
            ReallocatedSectorsCount     = 100
            ReportedUncorrectableErrors = 99
            CommandTimeout              = 98
            CurrentPendingSectorCount   = 97
            UncorrectableSectorCount    = 96
        }
        Format-DriveHealthRow -Health $health | Should -Be 'C:|Disk0|S0|100|99|98|97|96'
    }

    It 'leaves an unreported attribute empty' {
        $health = [pscustomobject]@{
            DriveLetter                 = 'D:'
            FriendlyName                = 'Disk1'
            SerialNumber                = 'S1'
            ReallocatedSectorsCount     = 90
            ReportedUncorrectableErrors = $null
            CommandTimeout              = $null
            CurrentPendingSectorCount   = $null
            UncorrectableSectorCount    = $null
        }
        Format-DriveHealthRow -Health $health | Should -Be 'D:|Disk1|S1|90||||'
    }

    It 'replaces pipes and newlines in every field with a space' {
        $health = [pscustomobject]@{
            DriveLetter                 = 'C:'
            FriendlyName                = "Disk|0`nbad"
            SerialNumber                = "S`r0"
            ReallocatedSectorsCount     = 100
            ReportedUncorrectableErrors = 99
            CommandTimeout              = 98
            CurrentPendingSectorCount   = 97
            UncorrectableSectorCount    = 96
        }
        Format-DriveHealthRow -Health $health | Should -Be 'C:|Disk 0 bad|S 0|100|99|98|97|96'
    }
}

Describe 'Format-DriveHealthError' {
    It 'formats the eight-column per-drive error row' {
        Format-DriveHealthError -Message 'smartctl -A D: failed with exit code 2: open failed' |
            Should -Be 'Drive health could not be read|Sensor error|smartctl -A D: failed with exit code 2: open failed|||||'
    }

    It 'replaces newlines and pipes in the message so the row stays one line' {
        Format-DriveHealthError -Message "boom`n|pipe" |
            Should -Be 'Drive health could not be read|Sensor error|boom pipe|||||'
    }

    It 'emits a row with a fallback message when the message is empty' {
        Format-DriveHealthError -Message '' |
            Should -Be 'Drive health could not be read|Sensor error|unknown error|||||'
    }
}

Describe 'Get-DriveHealthStats2Row' {
    It 'writes exactly one row when smartctl is not installed' {
        Mock Find-Smartctl { }
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Match '^Drive health could not be read\|Sensor error\|smartctl.exe was not found on PATH'
    }

    It 'writes exactly one row when the whole read fails' {
        Mock Get-DriveHealth { throw 'whole read failed' }
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Match '^Drive health could not be read\|Sensor error\|whole read failed\|'
    }

    It 'writes the drive rows then one error row per per-drive failure' {
        Mock Get-DriveHealth {
            Write-Error 'drive D: could not be read'
            [pscustomobject]@{
                DriveLetter                 = 'C:'
                FriendlyName                = 'Disk0'
                SerialNumber                = 'S0'
                ReallocatedSectorsCount     = 100
                ReportedUncorrectableErrors = 99
                CommandTimeout              = 98
                CurrentPendingSectorCount   = 97
                UncorrectableSectorCount    = 96
            }
        }
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 2
        $result[0] | Should -Be 'C:|Disk0|S0|100|99|98|97|96'
        $result[1] | Should -Match '^Drive health could not be read\|Sensor error\|drive D: could not be read\|'
    }

    It 'writes exactly one row when a per-drive failure precedes a whole-read failure' {
        Mock Get-DriveHealth {
            Write-Error 'drive D: could not be read'
            throw 'whole read failed'
        }
        $result = @(Get-DriveHealthStats2Row)
        $result.Count | Should -Be 1
        $result[0] | Should -Match '^Drive health could not be read\|Sensor error\|whole read failed\|'
    }

    It 'returns only drive rows when PATH has a malformed fixed-drive entry before the good one' {
        # The real Find-Smartctl runs here (not mocked): a malformed entry with an illegal path
        # character before the good one must not leak an error into the caller's -ErrorVariable,
        # so only the drive row is written (round-3 N1).
        $savedPath = $env:Path
        try {
            $env:Path = 'C:\odd"dir;C:\tools'
            Mock Get-LocalDriveType { 'Fixed' }
            Mock Test-SmartctlFile { $Directory -eq 'C:\tools' }
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
                [pscustomobject]@{ DeviceID = 'C:' }
            }
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Partition' } {
                [pscustomobject]@{ DiskNumber = 0 }
            }
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSFT_Disk' } {
                [pscustomobject]@{ FriendlyName = 'Disk 0'; SerialNumber = 'SN-0'; BusType = 11; FirmwareVersion = '1.0' }
            }
            Mock Invoke-Smartctl { '  5 Reallocated_Sector_Ct   0x0033   100   100   010    Pre-fail  Always       -       0' }
            $result = @(Get-DriveHealthStats2Row)
            $result.Count | Should -Be 1
            $result[0] | Should -Be 'C:|Disk 0|SN-0|100||||'
        }
        finally {
            $env:Path = $savedPath
        }
    }
}

Describe 'Export-DriveHealthStats2' {
    BeforeEach {
        # Point the client directory at a fresh per-test folder; $TestDrive persists across tests,
        # so each test gets its own directory and cannot see another test's artifact.
        $script:clientDir = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
    }

    It 'writes exactly the rows the row function returns, via a temp file that is replaced' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96'; 'Drive health could not be read|Sensor error|x|||||' }
        $exitCode = Export-DriveHealthStats2
        $exitCode | Should -Be 0
        $artifact = Join-Path $script:clientDir 'Tools\DriveHealthStats2\drive-health.txt'
        @(Get-Content -LiteralPath $artifact) | Should -Be @('C:|Disk0|S0|100|99|98|97|96', 'Drive health could not be read|Sensor error|x|||||')
        # The temp file was consumed by the replace/move: only the artifact remains in the folder.
        @(Get-ChildItem -LiteralPath (Split-Path $artifact) -File).Name | Should -Be @('drive-health.txt')
    }

    It 'replaces an existing artifact' {
        # Runs on every platform: this is the second-run path (R-22). A $null backup argument
        # becomes '' and File.Replace throws on 5.1 and 7 alike, so this test must not be skipped.
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'D:|Disk1|S1|90||||' }
        $artifact = Join-Path $script:clientDir 'Tools\DriveHealthStats2\drive-health.txt'
        $null = New-Item -Path (Split-Path $artifact) -ItemType Directory -Force
        Set-Content -LiteralPath $artifact -Value 'C:|Disk0|S0|100|99|98|97|96'
        $exitCode = Export-DriveHealthStats2
        $exitCode | Should -Be 0
        @(Get-Content -LiteralPath $artifact) | Should -Be @('D:|Disk1|S1|90||||')
    }

    It 'writes nothing under -WhatIf' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96' }
        $exitCode = Export-DriveHealthStats2 -WhatIf
        $exitCode | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:clientDir 'Tools\DriveHealthStats2') | Should -Be $false
    }

    It 'returns a non-zero exit code when the client directory is missing' {
        Mock Get-DriveHealthClientDirectory { }
        $exitCode = Export-DriveHealthStats2 -ErrorVariable err -ErrorAction SilentlyContinue
        $exitCode | Should -Be 1
        "$err" | Should -Match 'Tanium Client directory was not found'
        "$err" | Should -Match "the 'Path' value"
    }

    It 'removes the temp file when the write fails' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96' }
        $artifact = Join-Path $script:clientDir 'Tools\DriveHealthStats2\drive-health.txt'
        # The artifact path is a directory, so the temp file is written but the final Move fails.
        $null = New-Item -Path $artifact -ItemType Directory -Force
        $exitCode = Export-DriveHealthStats2 -ErrorVariable err -ErrorAction SilentlyContinue
        $exitCode | Should -Be 1
        "$err" | Should -Match 'could not write the drive-health artifact'
        # Only the pre-existing directory remains; the temp file was removed.
        @(Get-ChildItem -LiteralPath (Split-Path $artifact) -Force).Count | Should -Be 1
    }

    It 'checks ShouldProcess before the read, so -WhatIf never runs the read or smartctl' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { throw '-WhatIf must not reach the read' }
        Mock Invoke-Smartctl { throw '-WhatIf must not run smartctl' }
        $exitCode = Export-DriveHealthStats2 -WhatIf
        $exitCode | Should -Be 0
        Should -Invoke Get-DriveHealthStats2Row -Times 0 -Exactly
        Should -Invoke Invoke-Smartctl -Times 0 -Exactly
    }

    It 'sweeps old temp files and keeps fresh ones' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96' }
        $folder = Join-Path $script:clientDir 'Tools\DriveHealthStats2'
        $null = New-Item -Path $folder -ItemType Directory -Force
        $old = Join-Path $folder '.drive-health.deadbeef.tmp'
        $fresh = Join-Path $folder '.drive-health.cafebabe.tmp'
        Set-Content -LiteralPath $old -Value 'stale'
        Set-Content -LiteralPath $fresh -Value 'fresh'
        [System.IO.File]::SetLastWriteTimeUtc($old, [DateTime]::UtcNow.AddHours(-2))
        [System.IO.File]::SetLastWriteTimeUtc($fresh, [DateTime]::UtcNow)
        $exitCode = Export-DriveHealthStats2
        $exitCode | Should -Be 0
        [System.IO.File]::Exists($old) | Should -Be $false
        [System.IO.File]::Exists($fresh) | Should -Be $true
    }

    It 'retries the replace/move when a reader holds the artifact, then succeeds' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96' }
        $script:attempts = 0
        Mock Move-DriveHealthArtifact {
            $script:attempts++
            if ($script:attempts -le 2) { throw (New-Object System.IO.IOException 'file in use') }
        }
        $exitCode = Export-DriveHealthStats2
        $exitCode | Should -Be 0
        $script:attempts | Should -Be 3
    }

    It 'rethrows the last IOException so the package reports the write failure' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96' }
        $script:attempts = 0
        Mock Move-DriveHealthArtifact {
            $script:attempts++
            throw (New-Object System.IO.IOException 'file in use')
        }
        $exitCode = Export-DriveHealthStats2 -ErrorVariable err -ErrorAction SilentlyContinue
        $exitCode | Should -Be 1
        $script:attempts | Should -Be 5
        "$err" | Should -Match 'could not write the drive-health artifact'
    }

    It 'writes UTF-8 with a BOM so a non-ASCII serial survives a write and a read' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        $serial = 'SN-' + [char]0x00E9
        Mock Get-DriveHealthStats2Row { "C:|Disk0|$serial|100||||" }
        $exitCode = Export-DriveHealthStats2
        $exitCode | Should -Be 0
        $artifact = Join-Path $script:clientDir 'Tools\DriveHealthStats2\drive-health.txt'
        $bytes = [System.IO.File]::ReadAllBytes($artifact)
        $bytes[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
        @([System.IO.File]::ReadAllLines($artifact)) | Should -Be @("C:|Disk0|$serial|100||||")
    }

    It 'returns exactly one error and exit 1 when the folder path exists as a file' {
        Mock Get-DriveHealthClientDirectory { $script:clientDir }
        Mock Get-DriveHealthStats2Row { 'C:|Disk0|S0|100|99|98|97|96' }
        $tools = Join-Path $script:clientDir 'Tools'
        $null = New-Item -Path $tools -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $tools 'DriveHealthStats2') -Value 'a file, not a folder'
        $err = @()
        $exitCode = Export-DriveHealthStats2 -ErrorVariable err -ErrorAction SilentlyContinue
        $exitCode | Should -Be 1
        # Exactly one 'could not write' report from the catch; the -ErrorAction Stop escalation
        # also records the raw New-Item error under -ErrorVariable, so count only the report.
        @($err | Where-Object { "$_" -match 'could not write the drive-health artifact' }).Count | Should -Be 1
    }
}

Describe 'Export-DriveHealthStats2-Package.ps1' {
    BeforeAll {
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
    }

    # Ignore (not SilentlyContinue) keeps a cmdlet's non-terminating error out of every
    # -ErrorVariable up the call chain, so a failed lookup or a race with an exiting smartctl
    # cannot become an error row. This is asserted on the syntax tree, not with a mock: a Pester
    # mock is a script function, and Windows PowerShell 5.1 throws NotSupportedException when a
    # script function given -ErrorAction Ignore calls Write-Error, so a Write-Error mock cannot
    # model a compiled cmdlet under Ignore on 5.1.
    It 'passes -ErrorAction Ignore to <Name>' -ForEach @(
        @{ Name = 'Stop-Process'; Match = { param($c) $c.GetCommandName() -eq 'Stop-Process' } }
        @{ Name = 'the MSFT_Partition lookup'; Match = { param($c) $c.GetCommandName() -eq 'Get-CimInstance' -and $c.Extent.Text -match 'MSFT_Partition' } }
        @{ Name = 'the per-drive MSFT_Disk lookup'; Match = { param($c) $c.GetCommandName() -eq 'Get-CimInstance' -and $c.Extent.Text -match 'MSFT_Disk' -and $c.Extent.Text -match 'Number=' } }
    ) {
        $calls = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { & $Match $_ })
        $calls.Count | Should -Be 1
        $elements = @($calls[0].CommandElements)
        $index = -1
        for ($k = 0; $k -lt $elements.Count; $k++) {
            if ($elements[$k] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$k].ParameterName -eq 'ErrorAction') { $index = $k }
        }
        $index | Should -BeGreaterThan -1
        $elements[$index + 1].Extent.Text | Should -Be 'Ignore'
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
        $strictMode[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ConstantExpressionAst] -and $_.Extent.Text -eq '3.0' } | Should -Not -BeNullOrEmpty
    }

    It 'declares SupportsShouldProcess and wraps the folder and file writes in ShouldProcess' {
        $script:Ast.Extent.Text | Should -Match '\[CmdletBinding\(SupportsShouldProcess\)\]'
        $script:Ast.Extent.Text | Should -Match '\$PSCmdlet\.ShouldProcess\(\$artifact'
        $script:Ast.Extent.Text | Should -Match '\$PSCmdlet\.ShouldProcess\(\$folder'
    }

    It 'defines the smartctl budget at 30000 ms and the CIM timeout at 10 s in one place' {
        $func = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-DriveHealth' }, $true))
        $func.Count | Should -Be 1
        $params = @($func[0].Body.ParamBlock.Parameters)
        $smartctlParam = @($params | Where-Object { $_.Name.VariablePath.UserPath -eq 'SmartctlBudgetMs' })
        $smartctlParam.Count | Should -Be 1
        $smartctlParam[0].DefaultValue.Extent.Text | Should -Be '30000'
        $cimParam = @($params | Where-Object { $_.Name.VariablePath.UserPath -eq 'CimOperationTimeoutSec' })
        $cimParam.Count | Should -Be 1
        $cimParam[0].DefaultValue.Extent.Text | Should -Be '10'
    }

    It 'the body is one call to Export-DriveHealthStats2 followed by exit $exitCode' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $topLevel.Count | Should -Be 3
        $topLevel[1] | Should -BeOfType [System.Management.Automation.Language.AssignmentStatementAst]
        @($topLevel[1].Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() }) | Should -Contain 'Export-DriveHealthStats2'
        $topLevel[2] | Should -BeOfType [System.Management.Automation.Language.ExitStatementAst]
        $topLevel[2].Pipeline.Extent.Text | Should -Be '$exitCode'
    }

    It 'writes the artifact atomically with a temp file, then Move or Replace' {
        $script:Ast.Extent.Text | Should -Match 'WriteAllLines\(\$tmp'
        $script:Ast.Extent.Text | Should -Match '\[System\.IO\.File\]::Replace\(\$Source, \$Destination, \[NullString\]::Value\)'
        $script:Ast.Extent.Text | Should -Match '\[System\.IO\.File\]::Move\(\$Source, \$Destination\)'
    }

    It 'names the pinned provenance source and the inlined functions in .NOTES' {
        $script:Ast.Extent.Text | Should -Match 'Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033'
        $script:Ast.Extent.Text | Should -Match 'Inlined Get-DriveHealth, Invoke-Smartctl and ConvertFrom-SmartVendorSpecific'
    }

    It 'launches smartctl -A with the device and waits for it with a finite timeout' {
        $func = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Smartctl' }, $true))
        $func.Count | Should -Be 1
        $text = $func[0].Extent.Text
        $text | Should -Match 'FileName = \$Path'
        $text | Should -Match 'Arguments = "-A \$Device"'
        $text | Should -Match '\$Device'
        $text | Should -Match 'WaitForExit\(\$TimeoutMilliseconds\)'
        $text | Should -Match 'ReadToEndAsync'
        $text | Should -Match 'HasExited'
        $text | Should -Match 'Stop-Process'
    }

    It 'stops smartctl with -WhatIf:$false -Confirm:$false so a -WhatIf run still stops it' {
        $stop = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Stop-Process' }, $true))
        $stop.Count | Should -Be 1
        $stop[0].Extent.Text | Should -Match '-WhatIf:\$false'
        $stop[0].Extent.Text | Should -Match '-Confirm:\$false'
    }

    It 'wraps every if/switch/loop used as a hashtable value in a subexpression' {
        $bad = @(
            foreach ($table in @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true))) {
                foreach ($pair in $table.KeyValuePairs) {
                    $value = $pair.Item2
                    if ($value -is [System.Management.Automation.Language.IfStatementAst] -or
                        $value -is [System.Management.Automation.Language.SwitchStatementAst] -or
                        $value -is [System.Management.Automation.Language.LoopStatementAst]) {
                        "hashtable key '$($pair.Item1.Extent.Text)' at line $($value.Extent.StartLineNumber) is a bare $($value.GetType().Name); wrap it in `$()"
                    }
                }
            }
        )
        $bad | Should -BeNullOrEmpty
    }

    It 'uses no Write-Host' {
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Host' }, $true)) |
            Should -BeNullOrEmpty
    }

    It 'has no Select-Object -First/-Last because Select-Object -First stops upstream with an exception that 5.1 can surface into catch' {
        $offenders = @(
            $script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
                Where-Object {
                    $_.GetCommandName() -eq 'Select-Object' -and
                    @($_.CommandElements |
                        Where-Object {
                            $_ -is [System.Management.Automation.Language.CommandParameterAst] -and
                            $_.ParameterName -in @('First', 'Last')
                        }).Count -gt 0
                }
        )
        $offenders | Should -BeNullOrEmpty
    }

    It 'has no Get-Command call because Get-Command for a missing command scans every module; about 2.8 s on the 32-bit 5.1 host' {
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-Command' }, $true)) |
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
