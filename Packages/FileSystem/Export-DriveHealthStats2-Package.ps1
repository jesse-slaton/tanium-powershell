#Requires -Version 5.1

<#
.SYNOPSIS
    Collects drive-health SMART rows with smartctl and writes them to a file for the paired sensor.

.DESCRIPTION
    Reads one fixed drive at a time with smartctl -A and formats one eight-column pipe-delimited
    line per drive that reports SMART attributes:

        <DriveLetter>|<FriendlyName>|<SerialNumber>|<5>|<187>|<188>|<197>|<198>

    where the numbered fields are the normalized VALUE column of SMART attributes 5, 187, 188,
    197 and 198 (empty when the attribute is not reported). A drive that cannot be read writes one
    'Drive health could not be read|Sensor error|<message>|||||' line instead, and a failure that
    stops the whole read writes that line once. Every line has the same eight columns.

    This package does the slow read the Get-DriveHealthStats2 sensor used to do in-process, and
    writes the rows to a file the sensor then only reads (R-30, issue #159). Splitting keeps the
    sensor under its 1000 ms budget while the package, which is not bound by R-18, does the work.

    The artifact is <Tanium Client directory>\Tools\DriveHealthStats2\drive-health.txt. The Tanium
    Client directory is read from the Path value of HKLM:\SOFTWARE\Tanium\Tanium Client. The file
    is written atomically: the rows go to a temp file in the same folder, which is then moved or
    replaced into place, so the sensor never reads a half-written file. The file has no header and
    no timestamp column (Tanium best practice: limit returned data; the file time carries
    freshness). The location is chosen because only SYSTEM and administrators can write under the
    Tanium Client directory, so a standard user cannot plant or edit the results; a ProgramData
    subfolder would let standard users create files by default.

    Windows-only: it calls smartctl and the Win32_LogicalDisk, MSFT_Partition and MSFT_Disk CIM
    classes, so it does not run on Linux or macOS. Requires smartctl.exe (smartmontools) on PATH
    and administrator rights; it does not need the Storage module. Runs on Windows PowerShell 5.1.

.EXAMPLE
    .\Export-DriveHealthStats2-Package.ps1

    Writes the drive-health rows to the artifact file and exits 0, or writes the reason to the
    error stream and exits non-zero when the file cannot be written.

.NOTES
    Windows PowerShell 5.1 on Windows only. Needs smartctl.exe (smartmontools) on PATH and
    administrator rights; it reads partition and disk details from the MSFT_Partition and MSFT_Disk
    CIM classes, so it does not need the Storage module. It writes the artifact read by the
    Get-DriveHealthStats2 sensor (R-30). This is the same inlined read logic the sensor carried
    before the split; the sensor's former R-18 measurement and declared differences now live here.

    Limits (package-sized, not sensor-sized; each defined in one place as a Get-DriveHealth
    parameter default and documented there):
    - smartctl shares one 30000 ms (30 s) runtime budget across all drives.
    - every CIM lookup runs with a 10-second operation timeout.

    Runtime: the typical run is a few seconds on a healthy endpoint (see the R-18 history below).
    Worst case, the single logical-disk query can take its full 10 s CIM operation timeout, the
    smartctl budget is up to 30 s shared across all drives, and each drive's two Storage CIM
    lookups (partition and disk) can take up to 10 s each, so a four-drive endpoint where every
    call times out is about 10 + 30 + 4 * 20 = 120 s, past R-25's roughly 30 s rate-limit
    threshold. R-25: this package is meant to run on a daily Tanium schedule, so the R-25 registry
    rate limiter is not added here; the schedule itself bounds how often the work runs.

    Exit codes (R-27 does not apply; this is a platform package): 0 when the artifact was written,
    even if it holds error rows (the sensor reports those). Non-zero only when the artifact could
    not be written (no Tanium Client directory, or a write failure), with the reason on the error
    stream. The script body is one call plus the exit.

    R-22 (idempotent): running it twice rewrites the same rows to the same path. R-23: it declares
    SupportsShouldProcess and wraps the folder creation and the file write in ShouldProcess, so
    -WhatIf writes nothing. R-24: the artifact is the package's output, not a log; this package
    writes no log.

    Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/FileSystem/Get-DriveHealthStats2-Sensor.ps1, Modules/StorageHealth/Public/Get-DriveHealth.ps1, Modules/StorageHealth/Private/StorageHealthHelpers.ps1.
    Inlined Get-DriveHealth, Invoke-Smartctl and ConvertFrom-SmartVendorSpecific with their module
    import removed. This copy is frozen at the pinned SHA and does not track later fixes made in
    powershell-utilities.
    Declared differences from the pinned source: the two single-result lookups (the WMI $smart
    lookup and the per-drive partition lookup) collect into an array and index it rather than
    piping through Select-Object -First 1, because on Windows PowerShell 5.1 Select-Object -First
    stops its upstream cmdlet by throwing StopUpstreamCommandsException, which a streaming CIM
    cmdlet such as Get-CimInstance can surface into the enclosing try/catch as a false failure.
    Get-Partition and Get-Disk are replaced by the MSFT_Partition and MSFT_Disk CIM classes,
    because autoloading the Storage module measured 5.5 to 9.3 s on the 32-bit host. On the Wmi
    path, BusType is the raw MSFT_Disk numeric code (11 for SATA) where the pinned source printed
    the Storage module's enum name. smartctl is located once up front with a PATH scan
    (Find-Smartctl) instead of relying on the call operator to resolve a bare 'smartctl', and its
    resolved full path is passed to Invoke-Smartctl. The CIM operation timeout and the shared
    smartctl budget are Get-DriveHealth parameters (defaults 10 s and 30 s) rather than literals,
    so the package uses package-sized limits and a test can pass a small budget. The whole-read
    body writes rows to the artifact file instead of the sensor's success stream. The rows are
    written UTF-8 with a BOM instead of ASCII, so a non-ASCII friendly name or serial survives (the
    sensor's ReadAllLines honors the BOM). Format-DriveHealthRow replaces '|', CR and LF in every
    data field with a space, the same way Format-DriveHealthError already did.

    The R-18 history this split retires, kept here for context. The old all-in-one sensor measured
    on a Windows PowerShell 5.1 VM: the logical-disk query took about 330 ms, smartctl about
    150 ms, and each Storage CIM lookup about 0.5-1.1 s, so a healthy endpoint reads in a few
    seconds. On the 32-bit 5.1 host with smartctl absent, the common endpoint case, Get-Command
    took about 2.8 s (2860, 2704, 2899 ms) because a missing command scans every module, and a
    direct PATH scan took about 0.17-0.26 s (261, 170, 185 ms); the whole sensor measured about
    345 ms median with smartctl absent (range 339-386 ms) and about 1272 ms with it present (range
    1160-1443 ms). So on the 32-bit host the old sensor did NOT meet R-18 (under 1000 ms) when
    smartctl was installed, even on healthy storage; most of the time was the two Storage CIM
    lookups per drive. Moving that work here (R-30) is #159.

    Residual risk (#162): a PATH entry on a fixed local drive can still be a directory junction or
    symlink whose target is a share, which the drive-type check does not see because it reads only
    the drive letter's type, not the directory's reparse data. A drive letter that reports Fixed
    while its storage is remote passes the drive-type check. Reading that reparse data is out of
    scope here.
#>

[CmdletBinding(SupportsShouldProcess)]
param()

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
        it never throws in the package.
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

        The package must never reach a remote file system (#162): if every endpoint checks a
        share at once the file server is flooded and the package hangs. So each PATH entry is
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

    .PARAMETER SmartctlBudgetMs
        The shared runtime budget, in milliseconds, for all smartctl runs. Only smartctl time is
        charged against it. Package-sized at 30 s (30000 ms); a test passes a small value.

    .PARAMETER CimOperationTimeoutSec
        The operation timeout, in seconds, for every CIM lookup. Package-sized at 10 s.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [ValidateSet('Wmi', 'Smartctl')]
        [string]$Source = 'Wmi',

        [int]$SmartctlBudgetMs = 30000,

        [int]$CimOperationTimeoutSec = 10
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
        $smartData = @(Get-CimInstance -Namespace 'root\WMI' -ClassName MSStorageDriver_FailurePredictData -ErrorAction Stop -OperationTimeoutSec $CimOperationTimeoutSec)
        # MSFT_Disk.BusType is a raw UInt16 (the Storage module's Get-Disk maps it to an enum
        # name): ATA=3, USB=7, RAID=8, SAS=10, SATA=11, NVMe=17.
        $busTypes = 3, 7, 8, 10, 11, 17
        foreach ($disk in @(Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_Disk -ErrorAction Stop -OperationTimeoutSec $CimOperationTimeoutSec | Where-Object { $busTypes -contains [int]$_.BusType })) {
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
    # Bound every machine call. Partition and disk details come from the
    # root/Microsoft/Windows/Storage CIM classes (MSFT_Partition, MSFT_Disk), not the Storage
    # cmdlets, so the Storage module is never autoloaded (its first Get-Partition/Get-Disk call
    # costs about 6.5 s on Windows PowerShell 5.1). Each lookup carries its own operation timeout.
    # smartctl shares one budget (SmartctlBudgetMs) across all drives instead of waiting a fixed
    # time per drive, and only time spent inside smartctl counts against that budget.
    $smartctlElapsed = [long]0
    foreach ($drive in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop -OperationTimeoutSec $CimOperationTimeoutSec)) {
        $letter = "$($drive.DeviceID)"
        # Compute the remaining smartctl budget ONCE per drive. Only the time measured around
        # Invoke-Smartctl below spends it; the logical-disk query and the two Storage CIM lookups
        # are bounded by their own -OperationTimeoutSec and never consume this budget. A
        # non-positive remaining means the budget is spent: report it and skip the drive without
        # calling smartctl (a negative timeout would make WaitForExit wait forever).
        $remaining = $SmartctlBudgetMs - $smartctlElapsed
        if ($remaining -le 0) {
            Write-Error -Message ("smartctl runtime budget of {0} ms was spent before reading {1}; the drive was not read" -f $SmartctlBudgetMs, $letter)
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
        $partition = @(Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_Partition -Filter "DriveLetter='$($letter.Substring(0, 1))'" -OperationTimeoutSec $CimOperationTimeoutSec -ErrorAction Ignore)
        if ($partition) { $partition = $partition[0] }
        $disk = if ($partition) {
            # Ignore: a partition number with no matching disk reports empty disk details rather
            # than failing the drive (R-06).
            Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_Disk -Filter "Number=$($partition.DiskNumber)" -OperationTimeoutSec $CimOperationTimeoutSec -ErrorAction Ignore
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
        never answers cannot hang the package past its budget. Output is captured in memory,
        never a temp file.

        Stopping is requested, not guaranteed. If smartctl has not exited 1000 ms after it is
        told to stop, the storage call it is blocked in has not returned, and Windows ends the
        process only when that call returns. No user-mode handle or wait can end it sooner, so
        the function reports "had not exited 1000 ms after it was told to stop" and moves on
        rather than block the package. A run leaves at most one such process per drive, and
        each ends when its storage call returns.

    .PARAMETER Device
        The device to read, such as C: or /dev/sda.

    .PARAMETER TimeoutMilliseconds
        How long to wait for smartctl before stopping it. The caller passes the time left in
        the package's shared budget, so a hung drive cannot exceed it.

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
                # PID from being reused while it is stopped (R-06). -WhatIf:$false -Confirm:$false:
                # stopping our own timed-out child is cleanup, not a change, so a -WhatIf run must
                # still stop it.
                Stop-Process -Id $process.Id -Force -ErrorAction Ignore -WhatIf:$false -Confirm:$false
                # Bound the post-stop wait: a parameterless WaitForExit() could hang until
                # smartctl's storage IOCTL finishes (the case the timeout exists for). If it is
                # still alive after 1000 ms, give up and move on rather than block the package
                # past its budget.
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

    .DESCRIPTION
        Replaces '|', carriage returns and line feeds in every data field with a space, the same
        way Format-DriveHealthError does, so one drive with a pipe in its model or serial string
        cannot corrupt the row contract (a declared difference from the pinned source; R-16).

    .PARAMETER Health
        The record returned by Get-DriveHealth.
    #>
    param(
        [Parameter(Mandatory)]
        [psobject]$Health
    )

    $fields = @(
        [string]$Health.DriveLetter, [string]$Health.FriendlyName, [string]$Health.SerialNumber,
        [string]$Health.ReallocatedSectorsCount, [string]$Health.ReportedUncorrectableErrors, [string]$Health.CommandTimeout,
        [string]$Health.CurrentPendingSectorCount, [string]$Health.UncorrectableSectorCount
    ) -replace '[\r\n|]+', ' '
    $fields -join '|'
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
        Runs the drive-health read and returns its eight-column rows.

    .DESCRIPTION
        Runs Get-DriveHealth with -Source Smartctl, then returns one eight-column drive row per
        drive and one eight-column error row per failure. A failure that stops the whole read
        returns its one error row and skips the per-drive error rows.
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

function Get-TaniumClientPathFromView {
    <#
    .SYNOPSIS
        Returns the raw Path value of the Tanium Client registry key in one registry view, or $null.

    .DESCRIPTION
        Opens the given registry view and reads the Path value of the Tanium Client key. The raw
        value (still possibly quoted or empty) is returned; the caller trims it and checks that the
        directory exists. Kept in its own function so tests can mock the per-view read (the seam).

    .PARAMETER View
        'Registry64' or 'Registry32': which registry view to open.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.RegistryView]$View
    )

    $result = $null
    $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $View)
    $subKey = $null
    try {
        $subKey = $baseKey.OpenSubKey('SOFTWARE\Tanium\Tanium Client')
        if ($subKey) {
            $value = $subKey.GetValue('Path')
            if ($value -is [string]) { $result = $value }
        }
    }
    finally {
        if ($subKey) { $subKey.Dispose() }
        $baseKey.Dispose()
    }
    $result
}

function Get-DriveHealthClientDirectory {
    <#
    .SYNOPSIS
        Returns the Tanium Client installation directory, or $null when it cannot be read.

    .DESCRIPTION
        Reads the Path value of the Tanium Client registry key. R-14: the Tanium Client routes
        package actions through a 32-bit process by default, the repo's older scripts hard-code
        WOW6432Node, and a 64-bit client registers natively. So the 64-bit view is tried first,
        then the 32-bit view. The value is trimmed of whitespace and surrounding double quotes, and
        the first value that is non-empty and whose directory exists is returned; a leftover key
        from an upgraded client whose directory is gone is skipped. On a 32-bit OS, Registry64
        silently gives the default view. No CIM, no service lookup and no Get-Command, so the read
        stays fast.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    foreach ($view in 'Registry64', 'Registry32') {
        $candidate = Get-TaniumClientPathFromView -View $view
        if (-not $candidate) { continue }
        $candidate = $candidate.Trim().Trim('"')
        if ($candidate -and [System.IO.Directory]::Exists($candidate)) {
            return $candidate
        }
    }
    return $null
}

function Move-DriveHealthArtifact {
    <#
    .SYNOPSIS
        Moves or replaces the temp file into the artifact path.

    .DESCRIPTION
        Replaces the existing artifact with the temp file, or moves the temp file into place when
        there is no existing artifact. Kept in its own function so tests can mock the final
        replace/move (the seam for the retry).

    .PARAMETER Source
        The temp file path.

    .PARAMETER Destination
        The artifact path.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Source,

        [Parameter(Mandatory)]
        [string]$Destination
    )

    if ([System.IO.File]::Exists($Destination)) {
        # [NullString]::Value, not $null: PowerShell converts $null to '' for a .NET string
        # argument, and File.Replace rejects '' as the backup path on both .NET Framework (5.1)
        # and .NET (7). NullString passes a real null, meaning no backup (#159).
        [System.IO.File]::Replace($Source, $Destination, [NullString]::Value)
    }
    else {
        [System.IO.File]::Move($Source, $Destination)
    }
}

function Export-DriveHealthStats2 {
    <#
    .SYNOPSIS
        Reads the drive-health rows and writes them to the artifact file, returning the exit code.

    .DESCRIPTION
        Runs the slow read once (Get-DriveHealthStats2Row), then writes the rows atomically to
        <Tanium Client directory>\Tools\DriveHealthStats2\drive-health.txt: the rows go to a temp
        file in the same folder, which is moved or replaced into place (retried when a reader holds
        the file). Returns 0 when the artifact was written, even if it holds error rows (the sensor
        reports those), and 1 when it could not be written (no Tanium Client directory, or a write
        failure).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param()

    $clientDirectory = Get-DriveHealthClientDirectory
    if (-not $clientDirectory) {
        Write-Error "the Tanium Client directory was not found; the 'Path' value under 'HKLM:\SOFTWARE\Tanium\Tanium Client' is missing"
        return 1
    }

    $folder = Join-Path -Path $clientDirectory -ChildPath 'Tools\DriveHealthStats2'
    $artifact = Join-Path -Path $folder -ChildPath 'drive-health.txt'

    # R-23: -WhatIf and -Confirm report and write nothing. The check runs BEFORE the read, so a
    # -WhatIf run never starts smartctl or the CIM queries.
    if (-not $PSCmdlet.ShouldProcess($artifact, 'write the drive-health rows')) {
        return 0
    }

    $rows = [string[]]@(Get-DriveHealthStats2Row)

    $tmp = Join-Path -Path $folder -ChildPath ('.drive-health.' + [System.Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            if ($PSCmdlet.ShouldProcess($folder, 'create the Tools\DriveHealthStats2 folder')) {
                # -ErrorAction Stop: a folder-create failure is exactly one error and exit 1.
                $null = New-Item -Path $folder -ItemType Directory -ErrorAction Stop
            }
        }

        # R-06: Ignore keeps a sweep failure out of the package's own error reporting. Remove temp
        # files left by a killed run that are older than an hour, so a crash on every run does not
        # grow the folder by one file each time (R-22). -Force so the dot-prefixed temp files are
        # seen on every host (hidden on Unix-like file systems).
        Get-ChildItem -LiteralPath $folder -Filter '.drive-health.*.tmp' -File -Force -ErrorAction Ignore |
            Where-Object { ([DateTime]::UtcNow - $_.LastWriteTimeUtc).TotalHours -gt 1 } |
            Remove-Item -Force -ErrorAction Ignore

        # UTF-8 with a BOM: the sensor's ReadAllLines honors the BOM, so a non-ASCII friendly name
        # or serial survives a write and a read.
        [System.IO.File]::WriteAllLines($tmp, $rows, (New-Object System.Text.UTF8Encoding $true))

        # Retry the final replace/move when a reader holds the artifact without FILE_SHARE_DELETE
        # (a sharing violation). Only System.IO.IOException is retried; anything else, and the last
        # attempt, rethrows.
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try {
                Move-DriveHealthArtifact -Source $tmp -Destination $artifact
                break
            }
            catch [System.IO.IOException] {
                if ($attempt -eq 5) { throw }
                Start-Sleep -Milliseconds 200
            }
        }
    }
    catch {
        Write-Error "could not write the drive-health artifact: $($_.Exception.Message)"
        # Ignore: a cleanup failure must not mask the write failure this package is reporting (R-06).
        Remove-Item -LiteralPath $tmp -Force -ErrorAction Ignore
        return 1
    }
    return 0
}

$exitCode = Export-DriveHealthStats2
exit $exitCode
