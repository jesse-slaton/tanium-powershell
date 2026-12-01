#Requires -Version 5.1
# Pester tests for Sensors/Get-DriveHealthStats2-Sensor.ps1
# Behavior tests mock every machine call and never execute the script body. The inlined
# functions are extracted as top-level functions with Get-ScriptFunctionDefinition.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    Register-CommandStub -Name Get-CimInstance -Parameter ClassName, Namespace, Filter
    Register-CommandStub -Name Get-Disk -Parameter Number
    Register-CommandStub -Name Get-Partition -Parameter DriveLetter
    Register-CommandStub -Name New-CimSessionOption -Parameter Protocol
    Register-CommandStub -Name New-CimSession -Parameter ComputerName, SessionOption, OperationTimeoutSec
    Register-CommandStub -Name Remove-CimSession -Parameter CimSession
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
    Remove-CommandStub -Name Get-CimInstance, Get-Disk, Get-Partition, New-CimSessionOption, New-CimSession, Remove-CimSession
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
        Mock Get-Disk {
            [pscustomobject]@{ FriendlyName = 'Disk A'; SerialNumber = 'SN-A'; BusType = 'SATA'; FirmwareVersion = '1.0'; Path = '\\?\scsi#disk&ven_a#4&aaa&0&000000#{53f56307}' }
            [pscustomobject]@{ FriendlyName = 'Disk B'; SerialNumber = 'SN-B'; BusType = 'NVMe'; FirmwareVersion = '2.0'; Path = '\\?\scsi#disk&ven_b#4&bbb&0&000100#{53f56307}' }
            [pscustomobject]@{ FriendlyName = 'Disk C'; SerialNumber = 'SN-C'; BusType = 'SATA'; FirmwareVersion = '3.0'; Path = '\\?\scsi#disk&ven_c#4&ccc&0&000200#{53f56307}' }
            [pscustomobject]@{ FriendlyName = 'Virtual'; SerialNumber = 'SN-V'; BusType = 'File Backed Virtual'; FirmwareVersion = '0'; Path = '\\?\scsi#disk&ven_v#4&vvv&0&000300#{53f56307}' }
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
        @($a.FriendlyName, $a.BusType, $a.FirmwareVersion) | Should -Be @('Disk A', 'SATA', '1.0')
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
        Mock Get-Disk {
            [pscustomobject]@{ FriendlyName = 'Short'; SerialNumber = 'SN-S'; BusType = 'SATA'; FirmwareVersion = '1'; Path = '\\?\short#x' }
            [pscustomobject]@{ FriendlyName = 'Ok'; SerialNumber = 'SN-O'; BusType = 'SATA'; FirmwareVersion = '1'; Path = '\\?\scsi#disk#inst#{g}' }
        }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'MSStorageDriver_FailurePredictData' } {
            [pscustomobject]@{ InstanceName = 'SCSI\Disk\inst_0'; VendorSpecific = (New-SmartBuffer -Values ([ordered]@{ 5 = 100 })) }
        }
        @(Get-DriveHealth -Source Wmi | ForEach-Object FriendlyName) | Should -Be @('Ok')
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
        Mock Get-Command { [pscustomobject]@{ Name = 'smartctl' } } -ParameterFilter { $Name -eq 'smartctl' }
        Mock New-CimSessionOption { [pscustomobject]@{ Protocol = 'Dcom' } }
        Mock New-CimSession { [pscustomobject]@{ Id = 1; ComputerName = 'localhost' } }
        Mock Remove-CimSession { }
        Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
            [pscustomobject]@{ DeviceID = 'C:' }
            [pscustomobject]@{ DeviceID = 'D:' }
            [pscustomobject]@{ DeviceID = 'E:' }
        }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'C:' } { $smartctlC }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'D:' } { $smartctlD }
        Mock Invoke-Smartctl -ParameterFilter { $Device -eq 'E:' } { 'Read SMART Data failed' }
        Mock Get-Partition { [pscustomobject]@{ DiskNumber = [int][char]"$DriveLetter" - [int][char]'C' } }
        Mock Get-Disk { [pscustomobject]@{ FriendlyName = "Disk $Number"; SerialNumber = "SN-$Number"; BusType = 'SATA'; FirmwareVersion = '1.0' } }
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
        Should -Invoke Get-Partition -Times 2 -Exactly
    }

    It 'throws one clear error up front when smartctl is not on PATH' {
        Mock Get-Command { } -ParameterFilter { $Name -eq 'smartctl' }
        { Get-DriveHealth -Source Smartctl -ErrorAction SilentlyContinue } | Should -Throw '*smartctl.exe was not found on PATH*'
        Should -Invoke Get-CimInstance -Times 0 -Exactly
        Should -Invoke Invoke-Smartctl -Times 0 -Exactly
    }

    It 'reports empty disk columns when no partition matches a fixed drive' {
        Mock Get-Partition { }
        $result = @(Get-DriveHealth -Source Smartctl)
        $c = $result | Where-Object DriveLetter -eq 'C:' | Select-Object -First 1
        @($c.FriendlyName, $c.SerialNumber, $c.BusType, $c.FirmwareVersion) | Should -BeNullOrEmpty
        @($c.ReallocatedSectorsCount, $c.ReportedUncorrectableErrors, $c.CommandTimeout, $c.CurrentPendingSectorCount, $c.UncorrectableSectorCount) |
            Should -Be @(100, 99, 98, 97, 96)
    }
}

Describe 'Invoke-Smartctl' {
    BeforeAll {
        # A CodeMethod backed by a real static .NET method reproduces the .NET Framework Kill()
        # race faithfully: Kill() throws InvalidOperationException, which PowerShell wraps as
        # MethodInvocationException, and the sensor's catch [InvalidOperationException] catches it.
        # A ScriptMethod cannot reproduce this (its throw is wrapped a level deeper).
        if (-not ('SmartctlProcessFake' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Management.Automation;

public static class SmartctlProcessFake {
    public static bool KillThrows = false;
    public static int KillCalls = 0;
    public static bool StartThrows = false;
    public static int StartCalls = 0;
    public static object Start(PSObject self) {
        StartCalls++;
        if (StartThrows) {
            throw new System.ComponentModel.Win32Exception("The system cannot find the file specified");
        }
        return true;
    }
    public static object Kill(PSObject self) {
        KillCalls++;
        if (KillThrows) {
            throw new InvalidOperationException("no process is associated with this object");
        }
        return null;
    }
}
'@
        }
    }

    BeforeEach {
        $script:smartctlLines = @()
        $script:smartctlExitCode = 0
        $script:smartctlExited = $true
        $script:smartctlDisposed = $false
        $script:smartctlCalls = @()
        $script:lastSmartctlProcess = $null
        [SmartctlProcessFake]::KillThrows = $false
        [SmartctlProcessFake]::KillCalls = 0
        [SmartctlProcessFake]::StartThrows = $false
        [SmartctlProcessFake]::StartCalls = 0
        Mock New-Object {
            $process = [pscustomobject]@{}
            # StartInfo is one NoteProperty object so the FileName and Arguments the sensor sets
            # stay on it and can be asserted (a ScriptProperty would rebuild it on every read).
            $process | Add-Member -MemberType NoteProperty -Name StartInfo -Value ([pscustomobject]@{
                    FileName = ''; Arguments = ''; UseShellExecute = $false
                    RedirectStandardOutput = $true; RedirectStandardError = $true
                })
            $process | Add-Member -MemberType CodeMethod -Name Start -Value ([SmartctlProcessFake].GetMethod('Start'))
            $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
                param([int]$Milliseconds = -1)
                $script:smartctlCalls += 'WaitForExit'
                $script:smartctlExited
            }
            $process | Add-Member -MemberType CodeMethod -Name Kill -Value ([SmartctlProcessFake].GetMethod('Kill'))
            $process | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
                $script:smartctlCalls += 'Dispose'
                $script:smartctlDisposed = $true
            }
            $process | Add-Member -MemberType ScriptProperty -Name ExitCode -Value { $script:smartctlExitCode }
            $process | Add-Member -MemberType ScriptProperty -Name StandardOutput -Value {
                $so = [pscustomobject]@{}
                $so | Add-Member -MemberType ScriptMethod -Name ReadToEndAsync -Value {
                    $script:smartctlCalls += 'StdOut.ReadToEndAsync'
                    [System.Threading.Tasks.Task]::FromResult(($script:smartctlLines -join "`r`n") + "`r`n")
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
        @(Invoke-Smartctl -Device 'C:') | Should -Be @('attribute table')
    }

    It 'writes an error for exit bit 2 when no attribute table was printed' {
        $script:smartctlLines = @('Read SMART Data failed: Input/output error')
        $script:smartctlExitCode = 4
        $result = Invoke-Smartctl -Device 'C:' -ErrorVariable err -ErrorAction SilentlyContinue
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
        $result = @(Invoke-Smartctl -Device 'C:' -ErrorVariable err -ErrorAction SilentlyContinue)
        $result.Count | Should -Be 3
        $err | Should -BeNullOrEmpty
    }

    It 'writes an error when smartctl cannot open the device' {
        $script:smartctlLines = @('Smartctl open device: C: failed')
        $script:smartctlExitCode = 2
        $result = Invoke-Smartctl -Device 'C:' -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match 'smartctl -A C: failed with exit code 2'
    }

    It 'stops smartctl and writes an error when it outlives the wait' {
        $script:smartctlExited = $false
        $result = Invoke-Smartctl -Device 'D:' -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        [SmartctlProcessFake]::KillCalls | Should -Be 1
        "$err" | Should -Match 'smartctl -A D: timed out after 2000 ms and was stopped'
    }

    It 'starts reading both streams before it waits for the process' {
        $script:smartctlLines = @('attribute table')
        $null = Invoke-Smartctl -Device 'C:' -ErrorVariable err -ErrorAction SilentlyContinue
        $stdoutIndex = [array]::IndexOf($script:smartctlCalls, 'StdOut.ReadToEndAsync')
        $waitIndex = [array]::IndexOf($script:smartctlCalls, 'WaitForExit')
        $stdoutIndex | Should -BeGreaterOrEqual 0
        $stdoutIndex | Should -BeLessThan $waitIndex
    }

    It 'disposes the process and still lets a Start failure reach the caller' {
        [SmartctlProcessFake]::StartThrows = $true
        { Invoke-Smartctl -Device 'C:' } | Should -Throw
        $script:smartctlDisposed | Should -BeTrue
    }

    It 'stops after a failed Start under SilentlyContinue, as the sensor body calls it' {
        # The same call shape as the body (Get-DriveHealth -ErrorAction SilentlyContinue). A .NET
        # method exception does not stop a function under that preference, so Invoke-Smartctl must
        # throw explicitly: exactly one row, and no process method runs after the failed Start.
        Mock Get-Command { [pscustomobject]@{ Name = 'smartctl' } } -ParameterFilter { $Name -eq 'smartctl' }
        Mock New-CimSessionOption { [pscustomobject]@{ Protocol = 'Dcom' } }
        Mock New-CimSession { [pscustomobject]@{ Id = 1 } }
        Mock Remove-CimSession { }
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
        $result = @(Invoke-Smartctl -Device 'C:')
        $result.Count | Should -Be 3
        $result[0] | Should -Be 'ID# ATTRIBUTE_NAME'
        $result[1] | Should -Be ''
        $result[2] | Should -Be '  5 Reallocated_Sector_Ct'
    }

    It 'launches smartctl with the -A argument for the device' {
        $script:smartctlLines = @('attribute table')
        $script:smartctlExitCode = 0
        $null = Invoke-Smartctl -Device 'C:' -ErrorVariable err -ErrorAction SilentlyContinue
        $script:lastSmartctlProcess.StartInfo.FileName | Should -Be 'smartctl'
        $script:lastSmartctlProcess.StartInfo.Arguments | Should -Be '-A C:'
    }

    It 'reads the output when the process exits between the timeout and the kill' {
        $script:smartctlLines = @('attribute table')
        $script:smartctlExitCode = 0
        $script:smartctlExited = $false
        [SmartctlProcessFake]::KillThrows = $true
        $result = @(Invoke-Smartctl -Device 'C:' -TimeoutMilliseconds 2000 -ErrorVariable err -ErrorAction SilentlyContinue)
        $result | Should -Be @('attribute table')
        # -ErrorVariable still records the caught Kill exception; what matters is that no
        # timeout or failure error was written for the read.
        "$err" | Should -Not -Match 'timed out|failed with exit code'
        [SmartctlProcessFake]::KillCalls | Should -Be 1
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
        Mock Get-Command { } -ParameterFilter { $Name -eq 'smartctl' }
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
}

Describe 'Get-DriveHealthStats2-Sensor.ps1' {
    BeforeAll {
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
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

    It 'ends with a single top-level exit 0 (a handled error row exits 0)' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $exit = @($topLevel | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true) })
        $exit.Count | Should -Be 1
        $exit[0].Pipeline.Extent.Text | Should -Be '0'
    }

    It 'names the pinned provenance source and the inlined functions in .NOTES' {
        $script:Ast.Extent.Text | Should -Match 'Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033'
        $script:Ast.Extent.Text | Should -Match 'Inlined Get-DriveHealth, Invoke-Smartctl and ConvertFrom-SmartVendorSpecific'
    }

    It 'launches smartctl -A with the device and waits for it with a finite timeout' {
        $func = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Smartctl' }, $true))
        $func.Count | Should -Be 1
        $text = $func[0].Extent.Text
        $text | Should -Match "'smartctl'"
        $text | Should -Match 'Arguments = "-A \$Device"'
        $text | Should -Match '\$Device'
        $text | Should -Match 'WaitForExit\(\$TimeoutMilliseconds\)'
        $text | Should -Match 'ReadToEndAsync'
        $text | Should -Match '\.Kill\(\)'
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
