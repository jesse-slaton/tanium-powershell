#Requires -Version 5.1

<#
.SYNOPSIS
    Starts a Windows Performance Recorder (WPR) session and records for a set duration.

.DESCRIPTION
    Starts a WPR recording (wpr.exe -start <profile> -filemode) with the given profile, waits
    for the given duration, then stops it with wpr -stop, which writes an ETL file named
    <ComputerName>_<yyyy-MM-dd_HH-mm-ss>.etl to OutputPath. The profile is used at its Light
    detail level, or at its Verbose level when the script is run with -Verbose. Progress
    messages (start and stop times, the saved ETL path) are written to the output stream as
    strings.

    If the script body throws (an invalid duration, or an OutputPath that is empty, missing or
    not a directory), the error is written with Write-Error, and the script tries to append it
    to <ComputerName>_<yyyy-MM-dd_HH-mm-ss>.log in the fixed
    %ProgramData%\Tanium\Logs\StartWPRSession directory (falling back to CommonApplicationData if
    %ProgramData% is unavailable). If wpr -start fails (for example,
    the session is not elevated, or another WPR trace is already running), that is reported the
    same way, and the script neither sleeps nor runs wpr -stop or wpr -cancel, so a trace
    someone else started is left alone. If wpr -stop fails, that is reported the same way too,
    no ETL file is claimed, and the script runs wpr -cancel so the trace does not keep running;
    a failed wpr -cancel is written as a warning.

    The error log is written before the error, so it is written even when the caller's
    ErrorActionPreference is Stop, which turns the error into a terminating one. The log write
    is best-effort: if it fails, the error is still reported and the script still exits 1.

    Every state change (starting, stopping and cancelling the trace, and writing the error log)
    is gated by $PSCmdlet.ShouldProcess, so -WhatIf starts nothing, records nothing, writes no
    file and stops or cancels nothing, and -Confirm prompts before each change. -WhatIf is a
    preview and exits 0; declining the start or stop prompt is a refused run and exits 1, so a
    run that recorded nothing never looks like success. The script exits 0 after a completed
    recording and 1 on any failure (an invalid duration, an empty, missing or non-directory
    OutputPath, a declined start or stop, or a failed start, stop or cancel).

    OutputPath is validated as an existing FileSystem directory and resolved to its native path
    (Convert-Path -LiteralPath) before the ETL path is built, so a relative path, a path with [
    or ] in it, or a temporary PowerShell drive (New-PSDrive) reaches wpr.exe as a real path.

.PARAMETER Duration
    Specifies the duration as one or more whole numbers, each followed by a unit: h, hr, hrs,
    hour or hours; m, min, mins, minute or minutes; s, sec, secs, second or seconds (any case,
    spaces allowed). Examples: '1m', '300s', '1h30m', '5min', '10minutes', '30sec', '1hr',
    '2hours', '1 hour 30 min'. All parts are added up. Fractions ('1.5h'), negative numbers and
    bare numbers without a unit are rejected. Default is '5m'.

.PARAMETER WprProfile
    Specifies the WPR profile to record from a predefined set of valid profiles. Default is
    'GeneralProfile'.

.PARAMETER OutputPath
    Specifies the output path for the ETL file. Default is the user's Desktop.

.EXAMPLE
    .\StartWPRSession-Sensor.ps1 -Duration "30m" -WprProfile "CPU" -OutputPath "C:\ETLs"

    This example starts a 30-minute recording session using the CPU profile and saves the ETL
    to C:\ETLs.

.EXAMPLE
    .\StartWPRSession-Sensor.ps1

    This example records the GeneralProfile for 5 minutes and saves the ETL to the current
    user's Desktop.

.NOTES
    Requires Windows, wpr.exe on the PATH (included in Windows 10 and later, and in the Windows
    Performance Toolkit), and an elevated (admin) session, because WPR needs admin rights to
    start a trace. Runs on Windows PowerShell 5.1 and PowerShell 7.

    If the script is stopped during the recording (Ctrl+C, or the pipeline is stopped), it
    cancels the trace with wpr -cancel, so no system-wide trace is left running and no ETL file
    is written. A process that is killed outright runs no cleanup; end such a trace with
    wpr -cancel.

    The script only cancels a trace it proved it started: wpr -start exits 0 only when it
    started a trace, so the cancel needs exit code 0 from the wpr.exe process this run launched.
    If the script is stopped while wpr -start is still running, it waits up to 10 seconds for
    that process and cancels only if it exited 0. If the outcome cannot be read (the process
    did not exit in time, or the stop landed before wpr.exe was launched and returned), it does
    NOT cancel, in case the trace belongs to someone else, and writes a warning telling the
    operator to check wpr -status and run wpr -cancel if the trace is theirs. This interrupted-start
    recovery has not been validated with a real WPR trace; a normal three-second recording was
    validated on Windows 11 with PowerShell 5.1. The remaining limitation is tracked in issue #129.

    Error logs use the fixed location `%ProgramData%\Tanium\Logs\StartWPRSession`, independent of
    OutputPath. The package creates that directory when needed, subject to ShouldProcess. If the
    directory cannot be created or written, the logging failure is reported as a warning and the
    original error is still written to the error stream; the script exits non-zero.

    This script changes endpoint state (it starts and stops a WPR trace), so it is a platform
    package, not a sensor, despite the -Sensor file name.

    For more information on Windows Performance Recorder, see the following:
    https://docs.microsoft.com/en-us/windows-hardware/test/wpt/windows-performance-recorder

    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/Network/StartWPRSession-Sensor.ps1.

.LINK
    https://docs.microsoft.com/en-us/windows-hardware/test/wpt/windows-performance-recorder
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Duration = "5m",
    [ValidateSet("GeneralProfile", "CPU", "DiskIO", "FileIO", "Registry", "Network", "Heap", "Pool", "VirtualAllocation", "Audio", "Video", "Power", "InternetExplorer", "EdgeBrowser", "Minifilter", "GPU", "Handle", "XAMLActivity", "HTMLActivity", "DesktopComposition", "XAMLAppResponsiveness", "HTMLResponsiveness", "ReferenceSet", "ResidentSet", "XAMLHTMLAppMemoryAnalysis", "UTC", "DotNET", "WdfTraceLoggingProvider", "HeapSnapshot")]
    [string]$WprProfile = "GeneralProfile",
    [string]$OutputPath = [Environment]::GetFolderPath([Environment+SpecialFolder]::Desktop)
)

Set-StrictMode -Version 3.0

function ConvertTo-Seconds {
    param([string]$InputDuration)

    # The whole string must be one or more <number><unit> parts, such as 1h30m or 5min; every
    # part counts. A unit is h/hr/hrs/hour/hours, m/min/mins/minute/minutes or s/sec/secs/second/seconds.
    $part = '(\d+)\s*(h(?:ours?|rs?)?|m(?:in(?:ute)?s?)?|s(?:ec(?:ond)?s?)?)'
    if ($InputDuration -notmatch "^\s*(?:$part\s*)+$") {
        throw "Invalid duration format. Please specify the duration in hours (h), minutes (m), or seconds (s), for example 1h30m."
    }

    # Accumulate in a long so a very large duration cannot overflow the intermediate int arithmetic.
    $total = [long]0
    foreach ($match in [regex]::Matches($InputDuration, $part, 'IgnoreCase')) {
        $value = [long]$match.Groups[1].Value
        # The unit is keyed on its first letter.
        switch ($match.Groups[2].Value.Substring(0, 1)) {
            'h' { $total += $value * 3600 }
            'm' { $total += $value * 60 }
            's' { $total += $value }
        }
    }

    # Start-Sleep -Seconds turns the value into milliseconds through an int, so the largest whole
    # number of seconds it accepts is [int]::MaxValue / 1000 = 2147483. Reject anything longer
    # before a recording can start.
    if ($total -gt 2147483) {
        throw "Duration is too long: $total seconds exceeds the maximum of 2147483 seconds."
    }

    [int]$total
}

function Invoke-Wpr {
    # Runs wpr.exe with the given arguments and returns its exit code. A nonzero exit code from
    # a native command does not throw, so every caller must check it. A separate function so
    # tests can mock it.
    param([string[]]$ArgumentList)

    $null = & wpr.exe @ArgumentList
    $LASTEXITCODE
}

function Get-NativeDirectoryPath {
    # Returns the native filesystem path of an existing directory, or $null when the path is
    # empty, does not exist, is not a directory, or is not on the FileSystem provider (for
    # example a registry key). The path is treated literally (so [ and ] are not wildcards) and a
    # relative path or a PowerShell-only drive (New-PSDrive) is resolved to the real path, because
    # wpr.exe is a native program that cannot see PowerShell locations or drives.
    param([string]$Path)

    try {
        if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $null }
        if ((Resolve-Path -LiteralPath $Path).Provider.Name -ne 'FileSystem') { return $null }
        Convert-Path -LiteralPath $Path
    }
    catch {
        $null
    }
}

function Get-WprLogDirectory {
    # Fixed endpoint log location per STANDARDS.md R-24. Do not derive package logs from the
    # caller-selected ETL OutputPath or current working directory.
    $programData = $env:ProgramData
    if ([string]::IsNullOrWhiteSpace($programData)) {
        $programData = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
    }
    if ([string]::IsNullOrWhiteSpace($programData)) { return $null }
    [System.IO.Path]::Combine($programData, 'Tanium', 'Logs', 'StartWPRSession')
}

function InvokeWPRSession {
    <#
    .SYNOPSIS
    Invokes a WPR recording session.

    .DESCRIPTION
    Starts a WPR recording session with the specified profile. It runs the WPR process in the background hidden from the user.
    The function uses Start-Sleep to allow the recording to proceed for the specified duration and then stops the recording.

    'wpr -start' exits as soon as the trace is running, and the trace keeps recording until 'wpr -stop' ends it. So the
    function waits for 'wpr -start' to exit and checks its exit code, then uses Start-Sleep to let the trace record for the
    desired duration before issuing the stop command to end the recording session and produce the ETL file.

    If 'wpr -start' exits with a nonzero code (for example, another WPR trace is already running), the function throws
    before it sleeps, and runs neither 'wpr -stop' nor 'wpr -cancel', which would act on that other trace.

    The launch of 'wpr -start' is inside the cleanup scope. Exit code 0 from the wpr.exe process this call launched is
    the only proof that it owns the trace, and the cancel is issued only with that proof. If the call is interrupted
    during the start and the process exits 0, the trace is cancelled; if the outcome cannot be established, nothing is
    cancelled and a warning tells the operator to check wpr -status.

    Declining the start or stop prompt (-Confirm) throws, so the caller records a failure; -WhatIf returns without error.

    If 'wpr -stop' exits with a nonzero code, the function runs 'wpr -cancel' so the trace does not keep running, and
    throws without claiming an ETL file. A nonzero exit code from 'wpr -cancel' is written as a warning.

    Starting, stopping and cancelling the trace are each gated by $PSCmdlet.ShouldProcess, so -WhatIf
    starts nothing, records nothing and stops or cancels nothing, and -Confirm prompts before each change.

    .PARAMETER WprProfile
    The WPR profile to be used for the recording session.

    .PARAMETER OutputFile
    The path to the output ETL file.

    .PARAMETER Seconds
    The duration for the recording session in seconds.

    .OUTPUTS
    If verbose output is enabled, outputs the process ID of the WPR recording session.
    #>

    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$WprProfile,
        [string]$OutputFile,
        [int]$Seconds
    )

    if (-not $WhatIfPreference) {
        Write-Output "Starting WPR recording for profile '$WprProfile' at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')."
    }

    $profileExtension = if ($VerbosePreference -eq 'Continue') { ".verbose" } else { ".light" }
    $profileName = "$WprProfile$profileExtension"
    $wprArguments = "-start $profileName -filemode"

    # Distinguish the two reasons ShouldProcess returns false. -WhatIf is a preview: return
    # without starting anything, so the failure flag stays false and the run exits 0. A declined
    # -Confirm prompt is a refused run, so throw so the caller records the failure and exits 1.
    # $WhatIfPreference is dynamically scoped, so it reflects the caller's -WhatIf here.
    if (-not $PSCmdlet.ShouldProcess($profileName, 'Start WPR recording')) {
        if ($WhatIfPreference) {
            return
        }
        throw "WPR recording was not started: the start prompt was declined."
    }

    # The trace is system-wide and outlives this script, so everything from the launch of
    # 'wpr -start' onward is inside one try, and the finally block cancels the trace if the
    # script is stopped (Ctrl+C, a stopped pipeline) or fails before 'wpr -stop' has run.
    #
    # The cancel is only ever issued for a trace this invocation provably started. wpr -start
    # exits 0 only when it started a trace; when another trace is already running (or the
    # session is not elevated) it exits nonzero. So ownership is proven by exit code 0 from the
    # wpr.exe process this invocation launched, and by nothing else. Start-Process is not given
    # -Wait: with -Wait an interruption would leave no process object, and so no way to learn
    # the outcome. Without it the process object is held here, so an interrupted wait can still
    # be settled in the finally block.
    $wprProcess = $null
    $traceOwned = $false
    $startFailed = $false
    $stopExitCode = $null
    $stopped = $false
    try {
        $wprProcess = Start-Process wpr.exe -ArgumentList $wprArguments -WindowStyle Hidden -PassThru -ErrorAction Stop

        # Reading Handle caches the process handle, so ExitCode is available after the process exits
        # (Windows PowerShell 5.1 returns a null ExitCode for a -PassThru process otherwise).
        $null = $wprProcess.Handle

        Write-Verbose "WPR process started with ID: $($wprProcess.Id)"

        # Wait for 'wpr -start' to exit, so its exit code can be checked.
        Wait-Process -InputObject $wprProcess

        # A failed start (another trace already running, not elevated) means this script owns no
        # trace, so it must not stop or cancel one.
        if ($wprProcess.ExitCode -ne 0) {
            $startFailed = $true
            throw "wpr $wprArguments failed with exit code $($wprProcess.ExitCode)."
        }
        $traceOwned = $true

        # Sleep for the specified duration to allow the WPR to record.
        # This is necessary because the WPR process runs indefinitely and does not have a built-in timeout.
        Start-Sleep -Seconds $Seconds

        # Stop the WPR recording, which will complete the process and generate the ETL file.
        if ($PSCmdlet.ShouldProcess($OutputFile, 'Stop WPR recording')) {
            $stopExitCode = Invoke-Wpr -ArgumentList '-stop', $OutputFile
            if ($stopExitCode -ne 0) {
                throw "wpr -stop $OutputFile failed with exit code $stopExitCode."
            }
        }
        elseif (-not $WhatIfPreference) {
            # A -Confirm prompt was declined (not -WhatIf): leave the trace to the finally block's
            # cancel, and fail the run rather than claim an ETL file.
            throw "wpr -stop was not confirmed, so the recording was not stopped."
        }
        $stopped = $true
    }
    finally {
        if (-not $stopped -and -not $startFailed) {
            if (-not $traceOwned) {
                # Interrupted (or failed to launch) before the start outcome was read. Settle it from
                # the process this invocation launched: exit code 0 proves it started the trace.
                $exited = $false
                if ($null -ne $wprProcess) {
                    try { $exited = $wprProcess.WaitForExit(10000) } catch { $exited = $false }
                }
                if ($exited -and $wprProcess.ExitCode -eq 0) {
                    $traceOwned = $true
                }
                elseif ($exited -and $null -ne $wprProcess.ExitCode) {
                    # The start failed, so no trace of ours exists; leave any other trace alone.
                }
                else {
                    Write-Warning "The WPR start did not finish, so it could not be confirmed whether this run started a trace. The trace was NOT cancelled, in case it belongs to another process. Check with wpr -status, and end the trace with wpr -cancel if it is yours."
                }
            }
            if ($traceOwned) {
                if ($PSCmdlet.ShouldProcess('WPR trace', 'Cancel WPR recording')) {
                    $cancelExitCode = Invoke-Wpr -ArgumentList '-cancel'
                    if ($cancelExitCode -ne 0) {
                        # A warning, not a throw: a throw here would hide the error that got us here.
                        Write-Warning "wpr -cancel failed with exit code $cancelExitCode. Check for a running WPR trace and end it with wpr -cancel if needed."
                    }
                }
                elseif (-not $WhatIfPreference) {
                    # A -Confirm prompt was declined (not -WhatIf): the trace may still be running.
                    # The run already fails through the pending throw that got us here, so this only
                    # warns the operator to clean up. This path cannot be unit-tested without an
                    # interactive host to answer the prompt.
                    Write-Warning "wpr -cancel was not confirmed, so a WPR trace may still be running; end it with wpr -cancel."
                }
            }
        }
    }

    Write-Output "WPR recording has stopped (wpr -stop exit code $stopExitCode)."
    Write-Output "ETL file saved to $OutputFile."
}

function Invoke-WPRSensor {
    <#
    .SYNOPSIS
    The script body: records one WPR session, and logs errors under
    %ProgramData%\Tanium\Logs\StartWPRSession.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$Duration,
        [string]$WprProfile,
        [string]$OutputPath
    )

    # Set before anything can fail, so the error log is always named <ComputerName>_<timestamp>.log.
    $computerName = $env:COMPUTERNAME
    $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"

    try {
        # Validate the output path up front: an empty or whitespace path (the Desktop folder can
        # resolve to empty under SYSTEM) must fail here with a clear message, before any path
        # construction or Test-Path call can throw or misreport.
        if ([string]::IsNullOrWhiteSpace($OutputPath)) {
            throw "Output path is empty or whitespace, so the ETL file cannot be written."
        }

        if (-not $WhatIfPreference) {
            Write-Output "Script execution started at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')."
        }

        $seconds = ConvertTo-Seconds -InputDuration $Duration

        # Validate the directory and resolve it to a native filesystem path: wpr.exe cannot see a
        # PowerShell drive or the current PowerShell location, so a temporary PSDrive path or a
        # relative path must not reach 'wpr -stop' as written. Convert-Path -LiteralPath (inside
        # the helper) also keeps [ and ] literal.
        $nativeOutputPath = Get-NativeDirectoryPath -Path $OutputPath
        if ($null -eq $nativeOutputPath) {
            throw "Output path does not exist or is not a directory: $OutputPath"
        }

        # [System.IO.Path]::Combine, not Join-Path: Join-Path has no -LiteralPath on 5.1, and
        # neither it nor Add-Content may treat [ and ] in the path as wildcards.
        $fileName = "$computerName" + "_" + "$timestamp.etl"
        $fullPath = [System.IO.Path]::Combine($nativeOutputPath, $fileName)

        InvokeWPRSession -WprProfile $WprProfile -OutputFile $fullPath -Seconds $seconds

        if (-not $WhatIfPreference) {
            Write-Output "Script execution completed at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')."
        }
    }
    catch {
        # Set the failure flag first: a throw while building or writing the log below must not
        # skip it, or the script would fall through to exit 0 (see the top-level exit).
        $script:WprSessionFailed = $true
        $errorMessage = $_.Exception.Message

        # Log first, in its own try/catch so a log failure cannot hide the real error or skip the
        # non-zero exit. R-24 uses one fixed endpoint path, independent of caller OutputPath/cwd.
        # Logging before Write-Error means the log is attempted even when ErrorActionPreference is Stop.
        try {
            $logDirectory = Get-WprLogDirectory
            if ($null -ne $logDirectory) {
                if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
                    if ($PSCmdlet.ShouldProcess($logDirectory, 'Create WPR error log directory')) {
                        # New-Item has no -LiteralPath in Windows PowerShell 5.1; its -Path is literal.
                        $null = New-Item -ItemType Directory -Path $logDirectory -Force -ErrorAction Stop
                    }
                }
                if (Test-Path -LiteralPath $logDirectory -PathType Container) {
                    $logFile = [System.IO.Path]::Combine($logDirectory, "${computerName}_$timestamp.log")
                    if ($PSCmdlet.ShouldProcess($logFile, 'Write error log')) {
                        Add-Content -LiteralPath $logFile -Value "Error: $errorMessage" -ErrorAction Stop
                        Write-Verbose "Error details have been logged to $logFile."
                    }
                }
            }
        }
        catch {
            Write-Warning "Could not write the WPR error log: $($_.Exception.Message)"
        }

        Write-Error "An error occurred: $errorMessage"
    }
}

$script:WprSessionFailed = $false
Invoke-WPRSensor -Duration $Duration -WprProfile $WprProfile -OutputPath $OutputPath
if ($script:WprSessionFailed) { exit 1 }
exit 0
