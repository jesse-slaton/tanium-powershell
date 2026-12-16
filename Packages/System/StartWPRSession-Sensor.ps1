#Requires -Version 5.1

<#
.SYNOPSIS
    Starts a Windows Performance Recorder (WPR) session and records for a set duration.

.DESCRIPTION
    Starts a WPR recording (wpr.exe -start <profile> -filemode -instancename <name>) with the
    given profile, waits for the given duration, then stops it with wpr -stop, which writes an
    ETL file named <ComputerName>_<yyyy-MM-dd_HH-mm-ss>.etl to OutputPath. The profile is used
    at its Light detail level, or at its Verbose level when the script is run with -Verbose.
    Progress messages (start and stop times, the saved ETL path) are written to the output
    stream as strings.

    Every run gives its trace a unique WPR instance name (TaniumWpr plus 16 hex characters) and
    puts that name last on every wpr.exe command it issues (start, stop and cancel), so the
    script can only ever act on the trace it started. The name is written to the output stream
    just before the trace is launched ("WPR instance name: <name>."), so it is on record even if
    the process is later killed.

    If the script body throws (an invalid duration, or an OutputPath that is empty, missing or
    not a directory), the error is written with Write-Error, and the script tries to append it
    to <ComputerName>_<yyyy-MM-dd_HH-mm-ss>.log in the log folder (see LogPath). If wpr -start fails (for example, the session is not
    elevated), that is reported the same way, and the script neither sleeps nor runs wpr -stop
    or wpr -cancel. On Windows 11 (WPR 10.0.26100) a named trace starts and records beside an
    unrelated default trace, in either start order, and cancelling the named trace leaves the
    default one running. Every command names this run's instance, so a trace someone else
    started is left alone either way. If wpr -stop fails, that is
    reported the same way too, no ETL file is claimed, and the script runs wpr -cancel for its
    own instance so the trace does not keep running; a failed wpr -cancel is written as a
    warning.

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
    Specifies the folder for the ETL file. When omitted it is the machine environment variable
    SUPPORT_PATH (read with [Environment]::GetEnvironmentVariable(name, 'Machine'), because the
    Tanium client service keeps the environment it started with), else the user's TEMP folder,
    or the machine TEMP folder when the script runs as SYSTEM. A missing folder chosen that way
    is created (after ShouldProcess), and a relative value is resolved against the PowerShell
    location; an explicit OutputPath must already exist. Earlier versions
    defaulted to the user's Desktop; pass -OutputPath to keep a fixed location.

.PARAMETER LogPath
    Specifies the folder for the error log. When omitted it is the machine environment variable
    SUPPORT_LOGS_PATH, else the user's TEMP folder, or the machine TEMP folder as SYSTEM. The
    folder is created only when an error is logged. Earlier versions logged to
    %ProgramData%\Tanium\Logs\StartWPRSession; pass -LogPath to keep that location.

.EXAMPLE
    .\StartWPRSession-Sensor.ps1 -Duration "30m" -WprProfile "CPU" -OutputPath "C:\ETLs"

    This example starts a 30-minute recording session using the CPU profile and saves the ETL
    to C:\ETLs.

.EXAMPLE
    .\StartWPRSession-Sensor.ps1

    This example records the GeneralProfile for 5 minutes and saves the ETL to SUPPORT_PATH, or to
    TEMP when it is not set.

.NOTES
    Requires Windows, wpr.exe on the PATH (included in Windows 10 and later, and in the Windows
    Performance Toolkit), and an elevated (admin) session, because WPR needs admin rights to
    start a trace. Runs on Windows PowerShell 5.1 and PowerShell 7.

    If the script is stopped during the recording (Ctrl+C, or the pipeline is stopped), it
    cancels its own trace with wpr -cancel -instancename <name>, so no system-wide trace is left
    running and no ETL file is written. A process that is killed outright (for example, a
    terminated Tanium action) runs no cleanup; end such a trace with
    wpr -cancel -instancename <name>, using the name printed first in the action output
    ("WPR instance name: <name>."). A trace leaked by an older version of this script has no
    name; end it with a plain wpr -cancel.

    Ownership is settled by name, not by guessing. Each run starts its trace as a uniquely named
    WPR instance and issues wpr -stop and wpr -cancel with the same instance name, so a cancel
    can never reach a trace that another process started. The script reads wpr.exe exit codes
    only (never wpr -status output, which is localized) and never kills the wpr -start process.
    If the script is stopped while wpr -start is still running, it waits up to 10 seconds for
    that process. Exit code 0 means the trace exists and it is cancelled by name; a nonzero exit
    code means no trace was started and nothing is run. If the outcome cannot be read (the
    process did not exit in time, or the stop landed before wpr.exe was launched and returned),
    it repeats the bounded settle up to three times (wait up to 10 seconds, then a named cancel,
    which is safe even if the instance does not exist yet). If it still cannot confirm the
    cancel, it writes a warning with the instance name and the exact recovery commands
    (wpr -status -instancename <name>, then wpr -cancel -instancename <name> if the trace is
    recording). A cancel that throws (for example, wpr.exe is missing) becomes a warning and
    never hides the original error.

    Validation status: validated on Windows 11 (WPR 10.0.26100) with Windows PowerShell 5.1:
    - a 25-character instance name is accepted, a named start records, a named cancel exits 0,
      and a second identical cancel exits -984076288;
    - with an unrelated default trace running, wpr -cancel -instancename <absent name> exits
      -984076288 and leaves that trace recording;
    - named and default traces run beside each other in either start order;
    - 173 simulated interrupts (100 randomized across 0 to 4000 ms, 60 across 0 to 1100 ms and
      13 near 950 ms) left the endpoint clean except once: a 952 ms interrupt left a trace
      behind, because the named cancel raced the trace being created. The script warned with the
      instance name and the recovery command, and wpr -cancel -instancename <name> then ended
      it. An unrelated default trace survived every sweep;
    - a start wedged behind a 40-second shim ended in the same warning with the exact recovery
      command, and the named cancel then cleaned the trace up.

    Not validated: a run from a Tanium action under Constrained Language Mode (skipped for this
    change) and a real Ctrl+C in an interactive console. The interrupts above were simulated by
    stopping a PowerShell job, which stops the pipeline the same way.

    R-24: ETL parameter -OutputPath, variable SUPPORT_PATH, artifact <ComputerName>_<timestamp>.etl;
    log parameter -LogPath, variable SUPPORT_LOGS_PATH, artifact <ComputerName>_<timestamp>.log.
    The lookup is inlined (Get-EnvironmentValue, Test-RunningAsSystem and Resolve-SupportFolder)
    so the package stays self-contained. Neither folder is the current directory. If the log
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
    [string]$OutputPath,
    [string]$LogPath
)

Set-StrictMode -Version 3.0

function Get-EnvironmentValue {
    # A separate function so tests can mock the environment.
    param([string]$Name, [string]$Target)
    [Environment]::GetEnvironmentVariable($Name, $Target)
}

function Test-RunningAsSystem {
    # A separate function so tests can mock the identity.
    [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
}

function Resolve-SupportFolder {
    # Parameter, else the machine variable, else the user's TEMP (the machine TEMP as SYSTEM).
    param(
        [string]$Path,
        [Parameter(Mandatory)][ValidateSet('SUPPORT_PATH', 'SUPPORT_LOGS_PATH')][string]$VariableName
    )

    if (-not [string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $machineValue = Get-EnvironmentValue -Name $VariableName -Target 'Machine'
    if (-not [string]::IsNullOrWhiteSpace($machineValue)) { return $machineValue }
    $target = if (Test-RunningAsSystem) { 'Machine' } else { 'Process' }
    $temp = Get-EnvironmentValue -Name 'TEMP' -Target $target
    if ([string]::IsNullOrWhiteSpace($temp)) {
        throw "No output folder: no parameter, no machine $VariableName and no $target TEMP value."
    }
    $temp
}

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

function New-WprInstanceName {
    # A unique WPR instance name for one run: TaniumWpr plus 16 lowercase hex characters (25
    # characters, letters and digits only, so it needs no quoting). A separate function so tests
    # can mock it.
    #
    # The LAST 16 hex characters of the GUID are used, not the first: PowerShell 7.5 and later
    # return a time-ordered version 7 GUID, whose leading 48 bits are a millisecond timestamp
    # (two names made in the same millisecond would collide). The trailing 64 bits are random
    # (62 random bits) in both version 4 (Windows PowerShell 5.1) and version 7. ToString() is the
    # documented API for the text form; do not read a .Guid property from the value.
    $hex = (New-Guid).ToString() -replace '[^0-9a-f]', ''
    'TaniumWpr' + $hex.Substring($hex.Length - 16)
}

function Invoke-Wpr {
    # Runs wpr.exe with the given arguments and returns its exit code. A nonzero exit code from
    # a native command does not throw, so every caller must check it. A separate function so
    # tests can mock it.
    #
    # The instance name is mandatory and appended here, as the last argument (WPR requires
    # -instancename to be last), so no wpr.exe command can be issued without naming the trace it
    # acts on. The exit code is the only result read; no WPR text is parsed.
    param(
        [string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$InstanceName
    )

    $null = & wpr.exe @ArgumentList -instancename $InstanceName
    $LASTEXITCODE
}

function Get-WprStartOutcome {
    # Settles the outcome of 'wpr -start' from the process object this run launched. Returns
    # 'Started' (it exited 0, so the named trace exists), 'Failed' (it exited nonzero, so no
    # trace was started) or 'Unknown' (no process object, the wait threw or timed out, or the exit
    # code is unreadable). Waits up to $WaitMilliseconds. Never kills the process. A separate
    # function so tests can mock it.
    param($Process, [int]$WaitMilliseconds)

    if ($null -eq $Process) { return 'Unknown' }
    try {
        if (-not $Process.WaitForExit($WaitMilliseconds)) { return 'Unknown' }
        $exitCode = $Process.ExitCode
    }
    catch {
        return 'Unknown'
    }
    if ($null -eq $exitCode) { return 'Unknown' }
    if ($exitCode -eq 0) { return 'Started' }
    'Failed'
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
    # The error log folder per STANDARDS.md R-24: LogPath, else SUPPORT_LOGS_PATH, else TEMP. Do
    # not derive package logs from the ETL output folder or the current working directory.
    param([string]$LogPath)

    Resolve-SupportFolder -Path $LogPath -VariableName 'SUPPORT_LOGS_PATH'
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

    Every wpr.exe command carries the same per-call instance name as its last argument (-instancename <name>), and the
    name is written to the output stream before the launch. A command can therefore only act on the trace this call
    started, never on a trace another process owns.

    If 'wpr -start' exits with a nonzero code (for example, the session is not elevated), the function throws before it
    sleeps, and runs neither 'wpr -stop' nor 'wpr -cancel': no trace of this call exists.

    The launch of 'wpr -start' is inside the cleanup scope. If the call is interrupted during the start and the process
    exits 0, the named trace is cancelled. If the outcome cannot be established (no process object, or the process has
    not exited), the function makes up to three bounded rounds of waiting up to 10 seconds and then cancelling the named
    instance; if the cancel still cannot be confirmed, a warning gives the instance name and the recovery commands.
    A throw from the cleanup cancel becomes a warning, and the original error is kept.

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
    # A unique instance name for this call. Every wpr.exe command below ends with
    # -instancename <this name>, so each one can only act on the trace this call starts.
    $instanceName = New-WprInstanceName
    $wprArguments = "-start $profileName -filemode -instancename $instanceName"

    # Distinguish the two reasons ShouldProcess returns false. -WhatIf is a preview: return
    # without starting anything, so the failure flag stays false and the run exits 0. A declined
    # -Confirm prompt is a refused run, so throw so the caller records the failure and exits 1.
    # $WhatIfPreference is dynamically scoped, so it reflects the caller's -WhatIf here.
    if (-not $PSCmdlet.ShouldProcess("$profileName (instance $instanceName)", 'Start WPR recording')) {
        if ($WhatIfPreference) {
            return
        }
        throw "WPR recording was not started: the start prompt was declined."
    }

    # The name goes to the output stream before the launch, so the operator has the recovery
    # handle (wpr -cancel -instancename <name>) even if this process is later killed outright
    # and no finally block runs. This point is only reached when the start was not previewed.
    Write-Output "WPR instance name: $instanceName."

    # The trace is system-wide and outlives this script, so everything from the launch of
    # 'wpr -start' onward is inside one try, and the finally block cancels the trace if the
    # script is stopped (Ctrl+C, a stopped pipeline) or fails before 'wpr -stop' has run.
    #
    # Every cancel names this invocation's instance, so it can only ever reach a trace this
    # invocation started; another process's trace has a different (or the default) name. When
    # the start outcome is known, exit code 0 from the wpr.exe process this invocation launched
    # means the trace exists (cancel it) and a nonzero exit means there is none (do nothing).
    # When the outcome is not known, a bounded settle loop of named cancels covers a trace that
    # may appear late. Start-Process is not given -Wait: with -Wait an interruption would leave
    # no process object, and so no way to learn the outcome. Without it the process object is
    # held here, so an interrupted wait can still be settled in the finally block. The start
    # process is never killed.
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

        # A failed start (for example, the session is not elevated) means this script owns no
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
        if ($PSCmdlet.ShouldProcess("$OutputFile (instance $instanceName)", 'Stop WPR recording')) {
            $stopExitCode = Invoke-Wpr -ArgumentList '-stop', $OutputFile -InstanceName $instanceName
            if ($stopExitCode -ne 0) {
                throw "wpr -stop $OutputFile failed with exit code $stopExitCode."
            }
            # Set as soon as the stop has succeeded, so an interrupt after this point does not
            # run the cleanup cancel against a trace that has already ended.
            $stopped = $true
        }
        elseif (-not $WhatIfPreference) {
            # A -Confirm prompt was declined (not -WhatIf): leave the trace to the finally block's
            # cancel, and fail the run rather than claim an ETL file.
            throw "wpr -stop was not confirmed, so the recording was not stopped."
        }
        else {
            # -WhatIf: nothing was started or stopped, so there is nothing to clean up.
            $stopped = $true
        }
    }
    finally {
        if (-not $stopped -and -not $startFailed) {
            # Interrupted (or failed to launch) before the stop. Learn the start outcome from the
            # process this invocation launched when it is not already known. 'Failed' means
            # wpr -start exited nonzero, so no trace of ours exists: run nothing and say nothing.
            $outcome = if ($traceOwned) { 'Started' } else { Get-WprStartOutcome -Process $wprProcess -WaitMilliseconds 10000 }
            if ($outcome -ne 'Failed') {
                # One prompt for the whole cleanup, not one per attempt. A non-interactive
                # -Confirm throws, and this is a finally block: do not let that escape.
                $cancelConfirmed = $false
                try {
                    $cancelConfirmed = $PSCmdlet.ShouldProcess("WPR instance $instanceName", 'Cancel WPR recording')
                }
                catch {
                    Write-Verbose "Cleanup of WPR instance $instanceName was not confirmed: $($_.Exception.Message)"
                }
                if ($cancelConfirmed) {
                    # With a process object and an unknown outcome the trace may still be
                    # starting, so a nonzero cancel is ambiguous (not created yet, or never
                    # created): wait and try again, up to three attempts. Otherwise one attempt.
                    $maxAttempts = if ($outcome -eq 'Unknown' -and $null -ne $wprProcess) { 3 } else { 1 }
                    $attempts = 0
                    while ($true) {
                        $attempts++
                        # A throw (for example, wpr.exe missing) must not escape the finally block
                        # and hide the error that got us here.
                        try { $cancelExitCode = Invoke-Wpr -ArgumentList '-cancel' -InstanceName $instanceName }
                        catch { $cancelExitCode = $null }

                        if ($cancelExitCode -eq 0) {
                            Write-Verbose "WPR instance $instanceName was cancelled."
                            break
                        }
                        if ($outcome -eq 'Started') {
                            # The trace is known to exist, so a failed cancel leaves it running.
                            $failure = if ($null -eq $cancelExitCode) { 'an error (wpr.exe could not be run)' } else { "exit code $cancelExitCode" }
                            # A warning, not a throw: a throw here would hide the error that got us here.
                            # -WarningAction Continue keeps a caller's $WarningPreference = 'Stop'
                            # (or 'Inquire') from turning this into a terminating error or a prompt
                            # inside the finally block, which would replace the original error.
                            Write-Warning -Message "wpr -cancel -instancename $instanceName failed with $failure. Check for a running WPR trace with wpr -status -instancename $instanceName and end it with wpr -cancel -instancename $instanceName if needed." -WarningAction Continue
                            break
                        }
                        if ($attempts -ge $maxAttempts) {
                            Write-Warning -Message "The WPR start did not finish, so it could not be confirmed whether this run started a trace. WPR instance $instanceName was not confirmed cancelled. Other WPR traces were not cancelled. Check with wpr -status -instancename $instanceName; if it is recording, end it with wpr -cancel -instancename $instanceName. If wpr.exe was still starting when this stopped, run the cancel again after it finishes." -WarningAction Continue
                            break
                        }
                        # Ambiguous nonzero: re-read the start outcome (waits up to 10 seconds).
                        # Failed ends clean; Started cancels once more; Unknown tries again.
                        $outcome = Get-WprStartOutcome -Process $wprProcess -WaitMilliseconds 10000
                        if ($outcome -eq 'Failed') { break }
                    }
                }
                elseif (-not $WhatIfPreference) {
                    # A -Confirm prompt was declined (not -WhatIf): the trace may still be running.
                    # The run already fails through the pending throw that got us here, so this only
                    # warns the operator to clean up. This path cannot be unit-tested without an
                    # interactive host to answer the prompt.
                    Write-Warning -Message "wpr -cancel was not confirmed, so a WPR trace may still be running; end it with wpr -cancel -instancename $instanceName." -WarningAction Continue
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
    The script body: records one WPR session, and logs errors to the support logs folder
    (LogPath, else SUPPORT_LOGS_PATH, else TEMP). An OutputPath that is not passed is
    SUPPORT_PATH, else TEMP; an explicit empty OutputPath is an error.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$Duration,
        [string]$WprProfile,
        [string]$OutputPath,
        [string]$LogPath
    )

    # Set before anything can fail, so the error log is always named <ComputerName>_<timestamp>.log.
    $computerName = $env:COMPUTERNAME
    $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"

    try {
        # Validate the output path up front: an empty or whitespace path (explicitly passed) must
        # fail here with a clear message, before any path construction or Test-Path call can
        # throw or misreport. A path that was not passed comes from the support folder lookup.
        $outputIsDefault = -not $PSBoundParameters.ContainsKey('OutputPath')
        if ($outputIsDefault) {
            $OutputPath = Resolve-SupportFolder -VariableName 'SUPPORT_PATH'
        }
        if ([string]::IsNullOrWhiteSpace($OutputPath)) {
            throw "Output path is empty or whitespace, so the ETL file cannot be written."
        }

        if (-not $WhatIfPreference) {
            Write-Output "Script execution started at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')."
        }

        $seconds = ConvertTo-Seconds -InputDuration $Duration

        # A missing folder chosen by the lookup is created; an explicit OutputPath must exist.
        if ($outputIsDefault -and -not (Test-Path -LiteralPath $OutputPath -PathType Container)) {
            if ($PSCmdlet.ShouldProcess($OutputPath, 'Create WPR output directory')) {
                # Resolve against the PowerShell location first: the .NET API resolves a relative
                # path against the process working directory, which can differ.
                $null = [System.IO.Directory]::CreateDirectory($PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputPath))
            }
        }

        # Validate the directory and resolve it to a native filesystem path: wpr.exe cannot see a
        # PowerShell drive or the current PowerShell location, so a temporary PSDrive path or a
        # relative path must not reach 'wpr -stop' as written. Convert-Path -LiteralPath (inside
        # the helper) also keeps [ and ] literal.
        $nativeOutputPath = Get-NativeDirectoryPath -Path $OutputPath
        if ($null -eq $nativeOutputPath -and $outputIsDefault -and $WhatIfPreference) {
            # -WhatIf did not create the folder; the path is only reported.
            $nativeOutputPath = $OutputPath
        }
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
        # non-zero exit. R-24: the log folder is LogPath, SUPPORT_LOGS_PATH or TEMP, never the ETL
        # OutputPath or the current directory.
        # Logging before Write-Error means the log is attempted even when ErrorActionPreference is Stop.
        try {
            $logDirectory = Get-WprLogDirectory -LogPath $LogPath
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
            # Continue, not the caller's preference: an escalating warning here would skip the
            # Write-Error below and hide the real error.
            Write-Warning -Message "Could not write the WPR error log: $($_.Exception.Message)" -WarningAction Continue
        }

        Write-Error "An error occurred: $errorMessage"
    }
}

$script:WprSessionFailed = $false
$sensorArguments = @{ Duration = $Duration; WprProfile = $WprProfile; LogPath = $LogPath }
# An OutputPath that was not passed stays unbound, so the support folder lookup applies.
if ($PSBoundParameters.ContainsKey('OutputPath')) { $sensorArguments.OutputPath = $OutputPath }
Invoke-WPRSensor @sensorArguments
if ($script:WprSessionFailed) { exit 1 }
exit 0
