#Requires -Version 5.1

<#
.SYNOPSIS
    Reports the drive-health rows the Export-DriveHealthStats2 package collected.

.DESCRIPTION
    Reads the artifact written by the paired Export-DriveHealthStats2 package and returns its
    lines unchanged, one eight-column pipe-delimited line per drive or per failure:

        <DriveLetter>|<FriendlyName>|<SerialNumber>|<5>|<187>|<188>|<197>|<198>

    The sensor does no CIM query, no smartctl run, no PATH scan and no Get-Command: it only reads
    a file. The slow read moved to the package (R-30, issue #159).

    The artifact is <Tanium Client directory>\Tools\DriveHealthStats2\drive-health.txt. The client
    directory is read from the Path value of the Tanium Client registry key (R-14: the 64-bit view
    first, then the 32-bit view). A standard user cannot plant or edit the results; see .NOTES.

    A missing, unreadable, stale or malformed artifact, or a missing client directory, is a handled
    error: the sensor returns one 'Drive health could not be read|Sensor error|<message>|||||' row
    and still exits 0 (R-21). An artifact with zero lines is a complete run that found no SMART
    table (a virtual or NVMe-only endpoint), so the sensor returns nothing for it, with no row and
    exit 0, matching the pre-split sensor on such machines. Every line that does not split into
    exactly eight pipe-delimited fields is treated as a malformed file, and the single error row is
    returned instead of the file, because a partial file is not trustworthy.

.EXAMPLE
    .\Get-DriveHealthStats2-Sensor.ps1

    C:|<FriendlyName>|<SerialNumber>|<Value5>|<Value187>|<Value188>|<Value197>|<Value198>

    Example shape only; the values are the artifact's lines, unchanged.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows only. Read-only (R-17): it reads a file and
    writes nothing. It pairs with the Export-DriveHealthStats2 package, which does the slow read
    and writes the artifact (R-30).

    Artifact: <Tanium Client directory>\Tools\DriveHealthStats2\drive-health.txt. The client
    directory is read from the Path value of HKLM:\SOFTWARE\Tanium\Tanium Client; the same helper
    is inlined in both scripts. Staleness: the artifact is treated as stale when its
    LastWriteTimeUtc is older than 26 hours (a daily package schedule plus 2 hours); the limit is
    the Test-DriveHealthArtifactStale MaxAgeHours default. An artifact more than 5 minutes in the
    future is a distinct error (Test-DriveHealthArtifactFuture FutureToleranceMinutes default).

    Artifact location: the default install is under C:\Program Files, whose ACL gives BUILTIN\Users
    read and execute only (measured on the VM: Users:(RX), inherited (OI)(CI)(IO)(GR,GE)). So a
    standard user cannot plant or edit the file. They can hold a read handle, which only delays the
    package; that is why the package retries the write.

    The old all-in-one sensor measured about 1.2 s of in-process work on the 32-bit Windows
    PowerShell 5.1 host when smartctl was installed (range 1160-1443 ms), mostly the two Storage
    CIM lookups per drive, plus 0.5-1.7 s to start the 32-bit powershell.exe. That work now lives
    in the package; the sensor only reads the file. The split is #159.

    Measured on the Windows 11 VM (Windows PowerShell 5.1, 32-bit host, a fresh powershell.exe
    -NoProfile -NonInteractive -File per run, 7 runs, median), reading a two-row artifact: about
    2.0-2.1 s end to end against 1.66-1.69 s for an empty script, so the script's own cost is
    about 340-410 ms. On that VM the 32-bit PowerShell engine has no native (NGEN) image, which
    adds about 1.1 s to every 32-bit start (an empty script took 0.55 s under the 64-bit host).
    With that penalty removed, the effective cost is about 900-970 ms, inside the R-18 1000 ms
    budget. A Python sensor that could cut this further is evaluated in #160.
#>

Set-StrictMode -Version 3.0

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
        silently gives the default view. No CIM, no service lookup and no Get-Command, so the
        sensor stays fast.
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

function Test-DriveHealthArtifactStale {
    <#
    .SYNOPSIS
        Returns whether an artifact timestamp is older than the staleness limit.

    .PARAMETER LastWriteTimeUtc
        The artifact's last-write time in UTC.

    .PARAMETER MaxAgeHours
        The staleness limit in hours. Defaults to 26: a daily package schedule plus 2 hours.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [System.DateTime]$LastWriteTimeUtc,

        [double]$MaxAgeHours = 26
    )

    ([DateTime]::UtcNow - $LastWriteTimeUtc).TotalHours -gt $MaxAgeHours
}

function Test-DriveHealthArtifactFuture {
    <#
    .SYNOPSIS
        Returns whether an artifact timestamp is more than the tolerance in the future.

    .PARAMETER LastWriteTimeUtc
        The artifact's last-write time in UTC.

    .PARAMETER FutureToleranceMinutes
        How many minutes ahead of now is still treated as current. Defaults to 5.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [System.DateTime]$LastWriteTimeUtc,

        [double]$FutureToleranceMinutes = 5
    )

    ($LastWriteTimeUtc - [DateTime]::UtcNow).TotalMinutes -gt $FutureToleranceMinutes
}

function Test-DriveHealthLineWellFormed {
    <#
    .SYNOPSIS
        Returns whether a line is a well-formed drive-health row: exactly eight pipe-delimited fields.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Line
    )

    $Line.Split('|').Count -eq 8
}

function Read-DriveHealthArtifactLines {
    <#
    .SYNOPSIS
        Returns the artifact's lines. Throws when the file cannot be read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    # ReadAllLines throws on access-denied or a sharing violation, and detects a UTF-8 BOM, so
    # the caller's catch really runs (R-06). A plain .NET read also avoids the provider-cmdlet
    # startup cost on the 32-bit 5.1 host.
    [System.IO.File]::ReadAllLines($Path)
}

function Get-DriveHealthStats2Row {
    <#
    .SYNOPSIS
        Reads the drive-health artifact and returns its rows, or one handled error row.

    .DESCRIPTION
        Reads the artifact written by the Export-DriveHealthStats2 package and returns its lines
        unchanged. A missing client directory, or a missing, unreadable, stale, future-dated or
        malformed artifact, returns exactly one 'Drive health could not be read|Sensor error|<message>|||||'
        row instead, and the caller still exits 0 (R-21). An artifact with zero lines returns
        nothing (a complete run that found no SMART table).
    #>
    $clientDirectory = Get-DriveHealthClientDirectory
    if (-not $clientDirectory) {
        Format-DriveHealthError -Message "Tanium Client directory was not found; the 'Path' value under 'HKLM:\SOFTWARE\Tanium\Tanium Client' is missing"
        return
    }

    $artifact = [System.IO.Path]::Combine($clientDirectory, 'Tools', 'DriveHealthStats2', 'drive-health.txt')
    # Read first and classify the failure, rather than testing File.Exists: File.Exists returns
    # $false for some access-denied paths, which would report an unreadable artifact as
    # "not collected". Only a genuine not-found (file or folder) means the package has not run.
    try {
        $lines = @(Read-DriveHealthArtifactLines -Path $artifact)
    }
    catch {
        # A .NET method call that throws is wrapped in MethodInvocationException ("Exception
        # calling ... with N argument(s)"); classify and report the underlying exception, as
        # measured on the VM.
        $reason = $_.Exception
        if ($reason -is [System.Management.Automation.MethodInvocationException] -and $reason.InnerException) {
            $reason = $reason.InnerException
        }
        if ($reason -is [System.IO.FileNotFoundException] -or $reason -is [System.IO.DirectoryNotFoundException]) {
            Format-DriveHealthError -Message 'drive health data has not been collected; run the Export-DriveHealthStats2 package'
        }
        else {
            Format-DriveHealthError -Message "drive health data could not be read: $($reason.Message)"
        }
        return
    }

    # The file was just read, so it exists; GetLastWriteTimeUtc returns 1601-01-01 rather than
    # throwing only for a file that does not exist.
    $lastWriteTimeUtc = [System.IO.File]::GetLastWriteTimeUtc($artifact)
    if (Test-DriveHealthArtifactFuture -LastWriteTimeUtc $lastWriteTimeUtc) {
        Format-DriveHealthError -Message 'drive health data has a future timestamp; check the endpoint clock'
        return
    }
    if (Test-DriveHealthArtifactStale -LastWriteTimeUtc $lastWriteTimeUtc) {
        Format-DriveHealthError -Message 'drive health data is stale; run the Export-DriveHealthStats2 package'
        return
    }

    foreach ($line in $lines) {
        if (-not (Test-DriveHealthLineWellFormed -Line $line)) {
            Format-DriveHealthError -Message 'drive health data is malformed; a line does not split into eight pipe-delimited fields'
            return
        }
    }

    $lines
}

Get-DriveHealthStats2Row
exit 0
