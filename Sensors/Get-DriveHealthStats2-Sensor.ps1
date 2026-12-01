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

    Windows-only: it calls smartctl and the Win32_LogicalDisk, MSFT_Partition and
    MSFT_Disk CIM classes, so it does not run on Linux or macOS. Requires smartctl.exe
    (smartmontools) on PATH and administrator rights; it does not need the Storage module.
    Runs on Windows PowerShell 5.1 and PowerShell 7.

    When a drive cannot be read (smartctl cannot open a VHD, a Storage Spaces or RAID
    volume, or some USB enclosures), the other drives are still reported, followed by one
    'Drive health could not be read|Sensor error|<message>|||||' line per failure. A
    drive reached after the shared smartctl runtime budget is spent is not read and writes
    one such line with the budget message instead. A failure that stops the whole read
    (for example, Win32_LogicalDisk cannot be queried) writes that line once. Every error
    line has the same eight columns as a drive line.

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
    (smartmontools) on PATH and administrator rights; it reads partition and disk details
    from the MSFT_Partition and MSFT_Disk CIM classes, so it does not need the Storage
    module. Shaped as an endpoint-management sensor (one pipe-delimited line of eight
    values per fixed drive). A failure returns
    'Drive health could not be read|Sensor error|<message>|||||' and still exits 0.

    Every machine call is bounded (R-18). The Win32_LogicalDisk query and the two Storage
    CIM lookups each run with a 2-second operation timeout, and smartctl shares a single
    2000 ms runtime budget across all drives, with only smartctl time charged against it.
    smartctl is located once up front with a PATH scan (Find-Smartctl), not Get-Command, so
    a missing smartctl does not pay Get-Command's module scan. The worst case is the sum of

        2 s   the logical-disk query,
        2 s   the shared smartctl budget, plus up to 1 s for each process it must stop
              (at most one) or up to 250 ms to finish reading the output of the drive
              that spends the budget, and
        4 s   per fixed drive (a 2-second partition lookup and a 2-second disk lookup),

    so about 9 seconds on a one-drive endpoint and 21 seconds on a four-drive endpoint, plus
    the up-front PATH scan (a few hundred milliseconds on a 5.1 host).
    Measured on a Windows PowerShell 5.1 VM: the logical-disk query took about 330 ms,
    smartctl about 150 ms, and each Storage CIM lookup about 0.5-1.1 s, so a healthy
    endpoint reads in a few seconds. On the 32-bit 5.1 host with smartctl absent, the common
    endpoint case, Get-Command took about 2.8 s (2860, 2704, 2899 ms) because a missing
    command scans every module, and a direct PATH scan took about 0.17-0.26 s (261, 170,
    185 ms); the whole sensor measured about 345 ms median with smartctl absent (range
    339-386 ms) and about 1272 ms with it present (range 1160-1443 ms). So on the 32-bit
    host this sensor does NOT meet R-18 (under 1000 ms) when smartctl is installed, even on
    healthy storage; most of the time is the two Storage CIM lookups per drive. Bringing it
    under 1000 ms (an R-30 package-plus-sensor split or an in-box SMART source) is #159, and
    a Python port is being evaluated in #160.

    Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/FileSystem/Get-DriveHealthStats2-Sensor.ps1, Modules/StorageHealth/Public/Get-DriveHealth.ps1, Modules/StorageHealth/Private/StorageHealthHelpers.ps1.
    Inlined Get-DriveHealth, Invoke-Smartctl and ConvertFrom-SmartVendorSpecific with
    their module import removed. This copy is frozen at the pinned SHA and does not track
    later fixes made in powershell-utilities.
    Declared differences from the pinned source: the two single-result lookups (the WMI
    $smart lookup and the per-drive partition lookup) collect into an array and index it
    rather than piping through Select-Object -First 1, because on Windows PowerShell 5.1
    Select-Object -First stops its upstream cmdlet by throwing StopUpstreamCommandsException,
    which a streaming CIM cmdlet such as Get-CimInstance can surface into the enclosing
    try/catch as a false failure. Get-Partition and Get-Disk are replaced by the
    MSFT_Partition and MSFT_Disk CIM classes, each read with a 2-second operation timeout,
    because autoloading the Storage module measured 5.5 to 9.3 s on the 32-bit host. On the
    Wmi path, BusType is the raw MSFT_Disk numeric code (11 for SATA) where the pinned source
    printed the Storage module's enum name. smartctl is located once up front with a PATH scan
    (Find-Smartctl) instead of relying on the call operator to resolve a bare 'smartctl' as
    the pinned source did with "& smartctl", and its resolved full path is passed to
    Invoke-Smartctl, so smartctl is launched from exactly that file.

    Residual risk (#162): a PATH entry on a fixed local drive can still be a directory junction
    or symlink whose target is a share, which the drive-type check does not see because it reads
    only the drive letter's type, not the directory's reparse data. A drive letter that reports
    Fixed while its storage is remote (an iSCSI LUN, a VHD/VHDX attached from an SMB share, a
    userspace filesystem mount) passes the drive-type check. Reading that reparse data is out of
    scope here.
#>
Set-StrictMode -Version 3.0

function Get-LocalDriveType {
    <#
    .SYNOPSIS
        Returns the DriveType of a drive letter without reading the drive's contents.

    .DESCRIPTION
        Wraps System.IO.DriveInfo.DriveType, which the OS answers with the local GetDriveType
        value for a drive letter and never opens the target (a mapped network drive is reported
        as Network with no network round trip). Kept in its own function so tests can mock it
        instead of constructing a real DriveInfo for a fake letter (#162). An invalid drive
        letter throws; Find-Smartctl passes only letters it already matched as rooted drives, so
        it never throws in the sensor.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.DriveType])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Letter
    )

    (New-Object System.IO.DriveInfo $Letter).DriveType
}

function Test-SmartctlFile {
    <#
    .SYNOPSIS
        Returns whether smartctl.exe exists in a directory, without throwing for a malformed path.

    .DESCRIPTION
        Wraps [System.IO.File]::Exists([System.IO.Path]::Combine($Directory, 'smartctl.exe')).
        Both methods accept any valid path string and never throw, so a PATH entry the .NET path
        rules reject is still answered with $false rather than a thrown error that would leak into
        the caller's -ErrorVariable. Kept in its own function so tests can mock the file check
        without reaching the real file system.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Directory
    )

    [System.IO.File]::Exists([System.IO.Path]::Combine($Directory, 'smartctl.exe'))
}

function Find-Smartctl {
    <#
    .SYNOPSIS
        Returns the full path of smartctl.exe found on PATH, or $null when it is not installed.

    .DESCRIPTION
        smartctl is often not installed on endpoints. Get-Command for a missing command scans
        every module on the module path, which measured about 2.8 s on the 32-bit Windows
        PowerShell 5.1 host. A direct scan of the PATH directories takes a few hundred
        milliseconds instead. This walks $env:Path, skips empty entries, and returns the full
        path of the first smartctl.exe found. A malformed PATH entry (illegal characters) is
        skipped rather than thrown.

        A sensor must never reach a remote file system (#162): if every endpoint checks a
        share at once the file server is flooded and the sensor hangs. So each PATH entry is
        decided local before its file path is built or checked, using only string and drive-type
        checks that never touch the entry. UNC entries, relative entries, unexpanded %VAR%
        entries, entries with an illegal path character and entries on a drive that is not fixed
        and local are all skipped without touching them.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Skip every entry that could be remote or is not a rooted local drive before its file path
    # is built or checked, so the scan never reaches a share (#162). The drive-type result is
    # cached per letter so Get-LocalDriveType runs once per drive.
    $driveType = @{}
    foreach ($dir in @($env:Path -split ';')) {
        if (-not $dir) { continue }
        # UNC (including \\?\UNC\...) and forward-slash UNC never touch a share (#162).
        if ($dir -match '^\\\\|^//') { continue }
        # Only a rooted drive-letter entry is local; this skips relative entries, %VAR% entries,
        # drive-relative entries such as C:tools, and anything else before its file path is ever
        # built or checked. Windows accepts either separator after the drive letter, so C:/tools
        # is the same directory as C:\tools; normalize it before it is probed.
        if ($dir -notmatch '^[A-Za-z]:[\\/]') { continue }
        $dir = $dir.Replace('/', '\')
        # A PATH entry holding a character .NET rejects is skipped before any path API runs, so
        # the scan never throws and never leaks into the caller's -ErrorVariable (R-06).
        if ($dir.IndexOfAny([System.IO.Path]::GetInvalidPathChars()) -ge 0) { continue }
        $letter = $dir.Substring(0, 1)
        if (-not $driveType.ContainsKey($letter)) {
            # Get-LocalDriveType is a local GetDriveType read that never opens the target. The
            # rooted-drive regex above guarantees a valid drive letter, so the DriveInfo
            # constructor does not throw, and nothing here can leak into the caller.
            $driveType[$letter] = Get-LocalDriveType -Letter $letter
        }
        if ($driveType[$letter] -ne 'Fixed') { continue }
        # Test-SmartctlFile wraps [System.IO.File]::Exists([System.IO.Path]::Combine(...)),
        # which never throws for a valid path string, so the entry is decided local first and
        # the file is tested without leaking an error into the caller's -ErrorVariable (R-06).
        if (Test-SmartctlFile -Directory $dir) {
            return [System.IO.Path]::Combine($dir, 'smartctl.exe')
        }
    }
}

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
        BusType and FirmwareVersion are the raw MSFT_Disk CIM values: BusType is the numeric
        code (for example 11 for SATA), not the Storage module's enum name.

        -Source Wmi (the default) lists disks from the MSFT_Disk CIM class whose BusType is
        ATA, SATA, RAID, NVMe, USB or SAS, and parses each disk's MSStorageDriver_FailurePredictData
        instance from root\WMI. DriveLetter is $null on this path.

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
            FriendlyName                = $(if ($Disk) { $Disk.FriendlyName })
            SerialNumber                = $(if ($Disk) { $Disk.SerialNumber })
            BusType                     = $(if ($Disk) { $Disk.BusType })
            FirmwareVersion             = $(if ($Disk) { $Disk.FirmwareVersion })
            ReallocatedSectorsCount     = $Values[5]
            ReportedUncorrectableErrors = $Values[187]
            CommandTimeout              = $Values[188]
            CurrentPendingSectorCount   = $Values[197]
            UncorrectableSectorCount    = $Values[198]
        }
    }

    if ($Source -eq 'Wmi') {
        $smartData = @(Get-CimInstance -Namespace 'root\WMI' -ClassName MSStorageDriver_FailurePredictData -ErrorAction Stop -OperationTimeoutSec 2)
        # MSFT_Disk.BusType is a raw UInt16 (the Storage module's Get-Disk maps it to an enum
        # name): ATA=3, USB=7, RAID=8, SAS=10, SATA=11, NVMe=17.
        $busTypes = 3, 7, 8, 10, 11, 17
        foreach ($disk in @(Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_Disk -ErrorAction Stop -OperationTimeoutSec 2 | Where-Object { $busTypes -contains [int]$_.BusType })) {
            $pathParts = @("$($disk.Path)" -split '#')
            if ($pathParts.Count -lt 3) { continue }
            $instance = $pathParts[2]
            if (-not $instance) { continue }
            $smart = @($smartData | Where-Object { "$($_.InstanceName)" -match [regex]::Escape($instance) })
            if ($smart) { $smart = $smart[0] }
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

    # smartctl is often not installed on endpoints. Check once, up front, and fail the whole read
    # with a terminating throw (which -ErrorAction SilentlyContinue on the caller does not
    # suppress) instead of relying on Process.Start() failing: a .NET method exception does not
    # stop a function that runs under SilentlyContinue, so each later statement would still run.
    # Find-Smartctl scans PATH directly instead of calling Get-Command, which scans every module
    # on the module path for a missing command (about 2.8 s on the 32-bit 5.1 host). Its full
    # path is kept and passed to Invoke-Smartctl so smartctl is launched from exactly that file.
    $smartctlPath = Find-Smartctl
    if (-not $smartctlPath) {
        throw 'smartctl.exe was not found on PATH; install smartmontools to read drive health'
    }
    $pattern = '^\s*(\d+)\s+(\w+)\s+(\w+)\s+(\d+)\s+(\d+)\s+([\d-]+)\s+([\w-]+)\s+(\w+)\s+([\w-]+)\s+(\d+)'
    # Bound every machine call (R-18). Partition and disk details come from the
    # root/Microsoft/Windows/Storage CIM classes (MSFT_Partition, MSFT_Disk), not the Storage
    # cmdlets, so the Storage module is never autoloaded (its first Get-Partition/Get-Disk call
    # costs about 6.5 s on Windows PowerShell 5.1). Each lookup carries its own 2-second
    # operation timeout. smartctl shares one 2000 ms budget across all drives instead of waiting
    # 5 seconds per drive, and only time spent inside smartctl counts against that budget.
    $smartctlBudgetMs = 2000
    $smartctlElapsed = [long]0
    foreach ($drive in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop -OperationTimeoutSec 2)) {
        $letter = "$($drive.DeviceID)"
        # Compute the remaining smartctl budget ONCE per drive. Only the time measured around
        # Invoke-Smartctl below spends it; the logical-disk query and the two Storage CIM lookups
        # are bounded by their own -OperationTimeoutSec and never consume this budget. A
        # non-positive remaining means the budget is spent: report it and skip the drive without
        # calling smartctl (a negative timeout would make WaitForExit wait forever).
        $remaining = $smartctlBudgetMs - $smartctlElapsed
        if ($remaining -le 0) {
            Write-Error -Message ("smartctl runtime budget of {0} ms was spent before reading {1}; the drive was not read" -f $smartctlBudgetMs, $letter)
            continue
        }
        $callWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $values = @{}
        foreach ($line in @(Invoke-Smartctl -Device $letter -TimeoutMilliseconds $remaining -Path $smartctlPath)) {
            if ("$line" -match $pattern) {
                $values[[int]$Matches[1]] = [int]$Matches[4]
            }
        }
        $callWatch.Stop()
        $smartctlElapsed += $callWatch.ElapsedMilliseconds
        if ($values.Count -eq 0) { continue }
        # Ignore: a fixed drive with no matching partition (or a Storage provider that will not
        # answer) reports empty disk details rather than failing the drive, and Ignore keeps the
        # error out of the caller's -ErrorVariable (SilentlyContinue on an assigned call would
        # leak it into a spurious error row) (R-06).
        $partition = @(Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_Partition -Filter "DriveLetter='$($letter.Substring(0, 1))'" -OperationTimeoutSec 2 -ErrorAction Ignore)
        if ($partition) { $partition = $partition[0] }
        $disk = if ($partition) {
            # Ignore: a partition number with no matching disk reports empty disk details rather
            # than failing the drive (R-06).
            Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_Disk -Filter "Number=$($partition.DiskNumber)" -OperationTimeoutSec 2 -ErrorAction Ignore
        }
        ConvertTo-DriveHealthRecord -DriveLetter $letter -Disk $disk -Values $values
    }
}

function Invoke-Smartctl {
    <#
    .SYNOPSIS
        Runs smartctl -A for one device with a finite wait and returns its output.

    .DESCRIPTION
        Runs smartctl (smartmontools) with -A and the device, and returns its output lines.
        smartctl's exit code is a bit mask: bits 0 and 1 (bad command line, device could not
        be opened) write a non-terminating error. Bit 2 (a SMART or ATA command failed, or a
        SMART data checksum was wrong) writes one too, unless the output still holds the
        attribute table (its 'ID# ATTRIBUTE_NAME' header), which is then returned. The higher
        bits report disk state, not a failure to read it, so they are ignored.

        smartctl is run with a finite wait and stopped when it outlives it, so a device that
        never answers cannot hang the sensor past its runtime budget. Output is captured in
        memory, never a temp file, so the sensor stays read-only.

    .PARAMETER Device
        The device to read, such as C: or /dev/sda.

    .PARAMETER TimeoutMilliseconds
        How long to wait for smartctl before stopping it. The caller passes the time left in
        the sensor's shared runtime budget, so a hung drive cannot exceed it.

    .PARAMETER Path
        The full path of the smartctl.exe to launch. The caller resolves it once with
        Find-Smartctl and passes it here, so CreateProcess does not re-resolve a bare 'smartctl'
        through PATH for every drive. Required, with no default, so smartctl is always launched
        from the resolved full path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Device,

        [int]$TimeoutMilliseconds = 2000,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo.FileName = $Path
    $process.StartInfo.Arguments = "-A $Device"
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    try {
        try {
            $null = $process.Start()
        }
        catch {
            # smartctl could not be launched. Without a catch, a method exception here does not
            # stop the function when the caller runs under -ErrorAction SilentlyContinue: the next
            # statements would run against a process that never started. Throw: a script-terminating
            # error stops the read under any preference.
            throw "smartctl could not be started: $($_.Exception.Message)"
        }
        # Read both streams asynchronously BEFORE waiting so a long table cannot fill the
        # OS pipe buffer and deadlock smartctl before WaitForExit returns.
        $readWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $timedOut = $false
        $stopConfirmed = $false
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            $timedOut = $true
            if ($process.HasExited) {
                # The process exited on its own between the timeout and this check. Read its output
                # normally instead of failing the read (the .NET Framework Kill() race).
                $timedOut = $false
            }
            else {
                # Ignore: Stop-Process on a process that exited mid-call throws, and Ignore keeps
                # the error out of the caller's -ErrorVariable. The open $process handle keeps the
                # PID from being reused while it is stopped (R-06).
                Stop-Process -Id $process.Id -Force -ErrorAction Ignore
                # Bound the post-stop wait: a parameterless WaitForExit() could hang until
                # smartctl's storage IOCTL finishes (the case the timeout exists for). If it is
                # still alive after 1000 ms, give up and move on rather than block the sensor
                # past its runtime budget.
                $stopConfirmed = $process.WaitForExit(1000)
            }
        }
        if ($timedOut) {
            # Say "was stopped" only when the second wait confirmed the exit; pending storage I/O
            # can keep a terminated process alive past the 1000 ms grace.
            if ($stopConfirmed) {
                Write-Error -Message ("smartctl -A {0} timed out after {1} ms and was stopped" -f $Device, $TimeoutMilliseconds)
            }
            else {
                Write-Error -Message ("smartctl -A {0} timed out after {1} ms and had not exited 1000 ms after it was told to stop" -f $Device, $TimeoutMilliseconds)
            }
            return
        }
        # Bound the drain too. The streams normally reach end of stream as soon as smartctl
        # exits, but a child process that inherited a pipe could hold it open, and .Result
        # would then wait without limit. Wait for what is left of this call's budget, with a
        # 250 ms floor so a read that is finishing as the budget runs out is not reported as a
        # failure; the caller charges this time against the shared budget.
        $drainMs = [System.Math]::Max(250, $TimeoutMilliseconds - [int]$readWatch.ElapsedMilliseconds)
        if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), $drainMs)) {
            Write-Error -Message ("smartctl -A {0} exited but its output was not read within {1} ms" -f $Device, $drainMs)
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
            $output = [System.Collections.Generic.List[string]]$output
            $output.RemoveAt($output.Count - 1)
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
        An empty message is replaced with 'unknown error' so the row is still emitted.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message
    )

    if (-not $Message) {
        # A failure with an empty message would otherwise print no row (breaking R-21), so
        # fall back to a generic text and still report the failure.
        $Message = 'unknown error'
    }
    'Drive health could not be read|Sensor error|{0}|||||' -f ($Message -replace '[\r\n|]+', ' ')
}

function Get-DriveHealthStats2Row {
    <#
    .SYNOPSIS
        Runs the drive-health sensor and writes its eight-column rows.

    .DESCRIPTION
        Runs Get-DriveHealth with -Source Smartctl, then writes one eight-column drive row per
        drive and one eight-column error row per failure. A failure that stops the whole read
        writes its one error row and skips the per-drive error rows, then the sensor still
        exits 0 (R-21).
    #>
    $driveErrors = @()
    $drives = @()
    try {
        # One unreadable drive writes a non-terminating error; it must not hide the readable drives.
        $drives = @(Get-DriveHealth -Source Smartctl -ErrorAction SilentlyContinue -ErrorVariable driveErrors)
    }
    catch {
        # A failure that stops the whole read is a handled error: report its row, then clear the
        # error variable so the loop below does not repeat the same terminating error once per
        # call frame (which also wrote a strict-mode error under StrictMode 3).
        Format-DriveHealthError -Message $_.Exception.Message
        $driveErrors = @()
    }
    foreach ($health in $drives) {
        Format-DriveHealthRow -Health $health
    }
    foreach ($driveError in $driveErrors) {
        # -ErrorVariable can hold a bare terminating exception (a CmdletInvocationException)
        # alongside ErrorRecords; only an ErrorRecord has an .Exception property, so read the
        # message through a safe accessor rather than touching .Exception under StrictMode 3.
        $message = if ($driveError -is [System.Management.Automation.ErrorRecord]) {
            $driveError.Exception.Message
        }
        else {
            "$driveError"
        }
        Format-DriveHealthError -Message $message
    }
}

Get-DriveHealthStats2Row
exit 0
