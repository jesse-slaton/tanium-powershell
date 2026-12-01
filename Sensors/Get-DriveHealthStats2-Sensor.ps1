#Requires -Version 5.1

<#
.SYNOPSIS
    Reports selected SMART attribute values from smartctl as pipe-delimited lines.

.DESCRIPTION
    Reads one fixed drive at a time with smartctl -A and writes one eight-column
    pipe-delimited line per drive that reports SMART attributes:

        <DriveLetter>|<FriendlyName>|<SerialNumber>|<5>|<187>|<188>|<197>|<198>

    where the numbered fields are the normalized VALUE column of SMART attributes 5, 187,
    188, 197 and 198 (empty when the attribute is not reported). Reads only; changes
    nothing. One line is written per drive, and no line when no drive reports SMART
    attributes.

    Windows-only: it calls smartctl, Get-Partition, Get-Disk and the Win32_LogicalDisk
    CIM class, so it does not run on Linux or macOS. Requires smartctl.exe
    (smartmontools) on PATH, administrator rights, and the Storage module. Runs on
    Windows PowerShell 5.1 and PowerShell 7.

    When a drive cannot be read (smartctl cannot open a VHD, a Storage Spaces or RAID
    volume, or some USB enclosures), the other drives are still reported, followed by one
    'Drive health could not be read|Sensor error|<message>|||||' line per failure. A
    failure that stops the whole read (for example, Win32_LogicalDisk cannot be queried)
    writes that line once. Every error line has the same eight columns as a drive line.

    Exit code (R-21): every outcome here is a handled result or a handled error row, so
    the sensor always exits 0. Non-zero is reserved for a sensor that cannot run at all,
    which does not occur now that the logic is inlined (there is no module to fail to
    load). This changes the former behavior, which exited 1 after per-drive error rows.

.EXAMPLE
    .\Get-DriveHealthStats2-Sensor.ps1

    C:|<FriendlyName>|<SerialNumber>|<Value5>|<Value187>|<Value188>|<Value197>|<Value198>

    Example shape only; the values depend on the computer's disks.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows only. Needs smartctl.exe
    (smartmontools) on PATH, administrator rights, and the Storage module (Get-Partition,
    Get-Disk). Shaped as an endpoint-management sensor (one pipe-delimited line of eight
    values per fixed drive). A failure returns
    'Drive health could not be read|Sensor error|<message>|||||' and still exits 0.

    Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/FileSystem/Get-DriveHealthStats2-Sensor.ps1, Modules/StorageHealth/Public/Get-DriveHealth.ps1, Modules/StorageHealth/Private/StorageHealthHelpers.ps1.
    Inlined Get-DriveHealth, Invoke-Smartctl and ConvertFrom-SmartVendorSpecific with
    their module import removed. This copy is frozen at the pinned SHA and does not track
    later fixes made in powershell-utilities.
#>
Set-StrictMode -Version 3.0

function Get-DriveHealth {
    <#
    .SYNOPSIS
        Returns selected SMART health attributes for each disk, read from WMI or from smartctl.

    .DESCRIPTION
        Returns one object per disk with DriveLetter, FriendlyName, SerialNumber, BusType,
        FirmwareVersion and the normalized values (not raw counts) of five SMART attributes:
        ReallocatedSectorsCount (5), ReportedUncorrectableErrors (187), CommandTimeout (188),
        CurrentPendingSectorCount (197) and UncorrectableSectorCount (198). An attribute the
        disk does not report is $null. A disk with no SMART data gets no object. Read-only.

        -Source Wmi (the default) lists disks with Get-Disk whose BusType is ATA, SATA, RAID,
        NVMe, USB or SAS, and parses each disk's MSStorageDriver_FailurePredictData instance
        from root\WMI. DriveLetter is $null on this path.

        -Source Smartctl runs smartctl -A for each fixed logical disk (Win32_LogicalDisk,
        DriveType 3) and reads the VALUE column of its attribute table. FriendlyName,
        SerialNumber, BusType and FirmwareVersion come from the disk that holds the drive
        letter.

    .PARAMETER Source
        Wmi (the default) to read SMART data from root\WMI, or Smartctl to run smartctl.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [ValidateSet('Wmi', 'Smartctl')]
        [string]$Source = 'Wmi'
    )

    function ConvertTo-DriveHealthRecord {
        param($DriveLetter, $Disk, [hashtable]$Values)
        [pscustomobject]@{
            DriveLetter                 = $DriveLetter
            FriendlyName                = if ($Disk) { $Disk.FriendlyName }
            SerialNumber                = if ($Disk) { $Disk.SerialNumber }
            BusType                     = if ($Disk) { $Disk.BusType }
            FirmwareVersion             = if ($Disk) { $Disk.FirmwareVersion }
            ReallocatedSectorsCount     = $Values[5]
            ReportedUncorrectableErrors = $Values[187]
            CommandTimeout              = $Values[188]
            CurrentPendingSectorCount   = $Values[197]
            UncorrectableSectorCount    = $Values[198]
        }
    }

    if ($Source -eq 'Wmi') {
        $smartData = @(Get-CimInstance -Namespace 'root\WMI' -ClassName MSStorageDriver_FailurePredictData -ErrorAction Stop)
        $busTypes = 'ATA', 'SATA', 'RAID', 'NVMe', 'USB', 'SAS'
        foreach ($disk in @(Get-Disk | Where-Object { $busTypes -contains "$($_.BusType)" })) {
            $instance = @("$($disk.Path)" -split '#')[2]
            if (-not $instance) { continue }
            $smart = @($smartData | Where-Object { "$($_.InstanceName)" -match [regex]::Escape($instance) }) | Select-Object -First 1
            if (-not $smart) { continue }
            $values = @{}
            foreach ($attribute in @(ConvertFrom-SmartVendorSpecific -VendorSpecific $smart.VendorSpecific)) {
                $values[[int]$attribute.AttrID] = [int]$attribute.AttrValue
            }
            if ($values.Count -eq 0) { continue }
            ConvertTo-DriveHealthRecord -DriveLetter $null -Disk $disk -Values $values
        }
        return
    }

    $pattern = '^\s*(\d+)\s+(\w+)\s+(\w+)\s+(\d+)\s+(\d+)\s+([\d-]+)\s+([\w-]+)\s+(\w+)\s+([\w-]+)\s+(\d+)'
    foreach ($drive in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
        $letter = "$($drive.DeviceID)"
        $values = @{}
        foreach ($line in @(Invoke-Smartctl -Device $letter)) {
            if ("$line" -match $pattern) {
                $values[[int]$Matches[1]] = [int]$Matches[4]
            }
        }
        if ($values.Count -eq 0) { continue }
        # SilentlyContinue: a fixed drive with no matching partition reports empty disk
        # details rather than failing the drive.
        $partition = Get-Partition -DriveLetter $letter.Substring(0, 1) -ErrorAction SilentlyContinue | Select-Object -First 1
        # SilentlyContinue: a partition number with no matching disk reports empty disk
        # details rather than failing the drive.
        $disk = if ($partition) { Get-Disk -Number $partition.DiskNumber -ErrorAction SilentlyContinue }
        ConvertTo-DriveHealthRecord -DriveLetter $letter -Disk $disk -Values $values
    }
}

function Invoke-Smartctl {
    <#
    .SYNOPSIS
        Runs smartctl -A for one device with a finite wait and returns its output.

    .DESCRIPTION
        Runs smartctl (smartmontools) from PATH with -A and the device, and returns its
        output lines. smartctl's exit code is a bit mask: bits 0 and 1 (bad command line,
        device could not be opened) write a non-terminating error. Bit 2 (a SMART or ATA
        command failed, or a SMART data checksum was wrong) writes one too, unless the output
        still holds the attribute table (its 'ID# ATTRIBUTE_NAME' header), which is then
        returned. The higher bits report disk state, not a failure to read it, so they are
        ignored.

        smartctl is run with a finite wait and stopped when it outlives it, so a device that
        never answers cannot hang the sensor past its runtime budget. Output is captured in
        memory, never a temp file, so the sensor stays read-only.

    .PARAMETER Device
        The device to read, such as C: or /dev/sda.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Device
    )

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo.FileName = 'smartctl'
    $process.StartInfo.Arguments = "-A $Device"
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    try {
        $null = $process.Start()
        # Read both streams asynchronously BEFORE waiting so a long table cannot fill the
        # OS pipe buffer and deadlock smartctl before WaitForExit returns.
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(5000)) {
            $null = $process.Kill()
            $null = $process.WaitForExit()
            Write-Error -Message ("smartctl -A {0} timed out after 5 seconds and was stopped" -f $Device)
            return
        }
        $text = $stdoutTask.Result
        # stderr is discarded: the failure signal is the exit code and the stdout table, not stderr.
        $null = $stderrTask.Result
        $exitCode = $process.ExitCode

        # Drop only the trailing empty element the final newline leaves behind; interior
        # blank lines are kept, matching what the former @(& smartctl -A ...) call returned.
        $output = @($text -split "`r?`n")
        if ($output.Count -gt 0 -and $output[$output.Count - 1] -eq '') {
            $output = @($output | Select-Object -First ($output.Count - 1))
        }

        # Bit 2 alone can still come with a usable table; without one the drive would be skipped silently.
        $noTable = @($output -match '^\s*ID#\s+ATTRIBUTE_NAME').Count -eq 0
        if (($exitCode -band 3) -or (($exitCode -band 4) -and $noTable)) {
            Write-Error -Message ("smartctl -A {0} failed with exit code {1}: {2}" -f $Device, $exitCode, ($output -join ' '))
            return
        }
        $output
    }
    finally {
        $process.Dispose()
    }
}

function ConvertFrom-SmartVendorSpecific {
    <#
    .SYNOPSIS
        Parses the VendorSpecific bytes of MSStorageDriver_FailurePredictData into SMART attributes.

    .DESCRIPTION
        The buffer holds a 2-byte revision and then 30 attribute records of 12 bytes each:
        attribute ID, two status flag bytes, the normalized value, the worst value, six raw
        bytes and a reserved byte. Returns one object per record whose attribute ID is not
        zero (unused slots are zero), with AttrID, StatusFlag1, StatusFlag2, AttrValue,
        WorstValue, Raws (the six raw bytes) and Reserved. Bytes past the 30th record are
        not attributes and are ignored.

    .PARAMETER VendorSpecific
        The VendorSpecific byte array (normally 512 bytes).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowEmptyCollection()]
        [byte[]]$VendorSpecific = @()
    )

    for ($slot = 0; $slot -lt 30; $slot++) {
        $i = 2 + $slot * 12
        if ($i + 12 -gt $VendorSpecific.Length) { break }
        if ($VendorSpecific[$i] -eq 0) { continue }
        [pscustomobject]@{
            AttrID      = $VendorSpecific[$i]
            StatusFlag1 = $VendorSpecific[$i + 1]
            StatusFlag2 = $VendorSpecific[$i + 2]
            AttrValue   = $VendorSpecific[$i + 3]
            WorstValue  = $VendorSpecific[$i + 4]
            Raws        = $VendorSpecific[($i + 5)..($i + 10)]
            Reserved    = $VendorSpecific[$i + 11]
        }
    }
}

function Format-DriveHealthRow {
    <#
    .SYNOPSIS
        Formats one drive-health record as its eight-column sensor line.

    .PARAMETER Health
        The record returned by Get-DriveHealth.
    #>
    param(
        [Parameter(Mandatory)]
        [psobject]$Health
    )

    @(
        $Health.DriveLetter, $Health.FriendlyName, $Health.SerialNumber,
        $Health.ReallocatedSectorsCount, $Health.ReportedUncorrectableErrors, $Health.CommandTimeout,
        $Health.CurrentPendingSectorCount, $Health.UncorrectableSectorCount
    ) -join '|'
}

function Format-DriveHealthError {
    <#
    .SYNOPSIS
        Formats one drive-health failure as its eight-column error line.

    .PARAMETER Message
        The failure message; newlines, carriage returns and pipes are replaced with spaces.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Message
    )

    'Drive health could not be read|Sensor error|{0}|||||' -f ($Message -replace '[\r\n|]+', ' ')
}

$driveErrors = @()
$drives = @()
try {
    # One unreadable drive writes a non-terminating error; it must not hide the readable drives.
    $drives = @(Get-DriveHealth -Source Smartctl -ErrorAction SilentlyContinue -ErrorVariable driveErrors)
}
catch {
    # A failure that stops the whole read is a handled error: report its row and continue,
    # so the sensor still ends with the normal exit 0.
    Format-DriveHealthError -Message $_.Exception.Message
}
foreach ($health in $drives) {
    Format-DriveHealthRow -Health $health
}
foreach ($driveError in $driveErrors) {
    Format-DriveHealthError -Message $driveError.Exception.Message
}
exit 0
