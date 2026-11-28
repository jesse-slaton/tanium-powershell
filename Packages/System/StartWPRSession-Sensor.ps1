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
    to <ComputerName>_<yyyy-MM-dd_HH-mm-ss>.log in OutputPath. If wpr -start fails (for example,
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
    file and stops or cancels nothing, and -Confirm prompts before each change. The script exits
    0 after a completed recording and 1 on any failure (an invalid duration, an empty, missing or
    non-directory OutputPath, or a failed start, stop or cancel), so a failed run never looks
    like success.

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

    The error log is written to OutputPath only when OutputPath is a writable directory; when it
    is empty, missing, or not a directory, the log cannot be written. In that case the error is
    still reported on the error stream and the script exits non-zero.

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

    # -WhatIf (or a -Confirm declined by the caller) reports the change and returns without
    # recording, sleeping, stopping or cancelling, so nothing is changed and no ETL is written.
    if (-not $PSCmdlet.ShouldProcess($profileName, 'Start WPR recording')) {
        return
    }

    # Start the trace and wait for 'wpr -start' to exit, so its exit code can be checked.
    $wprProcess = Start-Process wpr.exe -ArgumentList $wprArguments -WindowStyle Hidden -PassThru -Wait

    Write-Verbose "WPR process started with ID: $($wprProcess.Id)"

    # A failed start (another trace already running, not elevated) means this script owns no
    # trace, so it must not stop or cancel one.
    if ($wprProcess.ExitCode -ne 0) {
        throw "wpr $wprArguments failed with exit code $($wprProcess.ExitCode)."
    }

    # The trace is system-wide and outlives this script, so cancel it if the script is
    # stopped (Ctrl+C, a stopped pipeline) or fails before 'wpr -stop' has run.
    $stopExitCode = $null
    $stopped = $false
    try {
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
        else {
            # -Confirm declined the stop: leave the trace to the finally block's cancel, and
            # report the recording as not completed rather than claiming an ETL file.
            throw "wpr -stop was not confirmed, so the recording was not stopped."
        }
        $stopped = $true
    }
    finally {
        if (-not $stopped) {
            if ($PSCmdlet.ShouldProcess('WPR trace', 'Cancel WPR recording')) {
                $cancelExitCode = Invoke-Wpr -ArgumentList '-cancel'
                if ($cancelExitCode -ne 0) {
                    # A warning, not a throw: a throw here would hide the error that got us here.
                    Write-Warning "wpr -cancel failed with exit code $cancelExitCode. Check for a running WPR trace and end it with wpr -cancel if needed."
                }
            }
            else {
                # -Confirm declined the cancel, so a trace is still running. This path cannot be
                # tested without an interactive host to answer the prompt.
                Write-Warning "wpr -cancel was not confirmed, so a WPR trace may still be running; end it with wpr -cancel."
            }
        }
    }

    Write-Output "WPR recording has stopped (wpr -stop exit code $stopExitCode)."
    Write-Output "ETL file saved to $OutputFile."
}

function Invoke-WPRSensor {
    <#
    .SYNOPSIS
    The script body: records one WPR session, and logs any error to a file in OutputPath.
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

        # [System.IO.Path]::Combine, not Join-Path: Join-Path has no -LiteralPath on 5.1, and
        # neither it nor Add-Content may treat [ and ] in the path as wildcards.
        $fileName = "$computerName" + "_" + "$timestamp.etl"
        $fullPath = [System.IO.Path]::Combine($OutputPath, $fileName)

        if (-not (Test-Path -LiteralPath $OutputPath -PathType Container)) {
            throw "Output path does not exist or is not a directory: $OutputPath"
        }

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
        # non-zero exit. Logging before Write-Error (below) means the log is written even when a
        # caller's ErrorActionPreference is Stop, which makes Write-Error terminate. A null or
        # whitespace OutputPath has no log location, so the write is skipped rather than pointed
        # at the current directory.
        if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
            try {
                $logFile = [System.IO.Path]::Combine($OutputPath, "${computerName}_$timestamp.log")
                if ($PSCmdlet.ShouldProcess($logFile, 'Write error log')) {
                    Add-Content -LiteralPath $logFile -Value "Error: $errorMessage"
                    Write-Verbose "Error details have been logged to $logFile."
                }
            }
            catch {
                Write-Verbose "Could not write the error log: $($_.Exception.Message)"
            }
        }

        Write-Error "An error occurred: $errorMessage"
    }
}

$script:WprSessionFailed = $false
Invoke-WPRSensor -Duration $Duration -WprProfile $WprProfile -OutputPath $OutputPath
if ($script:WprSessionFailed) { exit 1 }
exit 0
