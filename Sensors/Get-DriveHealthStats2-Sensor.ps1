#Requires -Version 5.1

<#
.SYNOPSIS
    Reports the drive-health rows the Export-DriveHealthStats2 package collected.

.DESCRIPTION
    Reads the artifact written by the paired Export-DriveHealthStats2 package and returns its
    lines unchanged, one eight-column pipe-delimited line per drive or per failure:

        <DriveLetter>|<FriendlyName>|<SerialNumber>|<5>|<187>|<188>|<197>|<198>

    The sensor does no CIM query, no smartctl run, no PATH scan and no Get-Command: it only reads
    a file, so it finishes in under 1000 ms (R-18). The slow read moved to the package (R-30,
    issue #159).

    The artifact is <Tanium Client directory>\Tools\DriveHealthStats2\drive-health.txt, read from
    the Path value of HKLM:\SOFTWARE\Tanium\Tanium Client. Only SYSTEM and administrators can
    write under the Tanium Client directory, so a standard user cannot plant or edit the results;
    a ProgramData subfolder would let standard users create files by default.

    A missing, empty, unreadable, stale or malformed artifact, or a missing client directory, is a
    handled error: the sensor returns one 'Drive health could not be read|Sensor error|<message>|||||'
    row and still exits 0 (R-21). Every line that does not split into exactly eight pipe-delimited
    fields is treated as a malformed file, and the single error row is returned instead of the
    file, because a partial file is not trustworthy.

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
    the Test-DriveHealthArtifactStale MaxAgeHours default.

    The old all-in-one sensor measured about 1.2 s of in-process work on the 32-bit Windows
    PowerShell 5.1 host when smartctl was installed (range 1160-1443 ms), mostly the two Storage
    CIM lookups per drive, plus 0.5-1.7 s to start the 32-bit powershell.exe. That work now lives
    in the package; the sensor only reads the file. The split is #159. The new runtime is not
    claimed here; the lead measures it on the VM.
#>

Set-StrictMode -Version 3.0

function Get-DriveHealthClientDirectory {
    <#
    .SYNOPSIS
        Returns the Tanium Client installation directory, or $null when it cannot be read.

    .DESCRIPTION
        Reads the Path value of the Tanium Client registry key. Under a 32-bit host this key
        resolves through WOW6432Node, where the 32-bit client registers; under a 64-bit host it
        reads the native view. That is the correct view for whichever client bitness runs the
        script, so no explicit registry view is forced. No CIM, no service lookup and no
        Get-Command, so the sensor stays fast.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Ignore: a client that is not installed (or an older client that did not write Path) reports
    # no value, which the caller turns into an error row, rather than a terminating error (R-06).
    Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Tanium\Tanium Client' -Name 'Path' -ErrorAction Ignore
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

    ((Get-Date).ToUniversalTime() - $LastWriteTimeUtc).TotalHours -gt $MaxAgeHours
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

    Get-Content -LiteralPath $Path
}

function Get-DriveHealthStats2Row {
    <#
    .SYNOPSIS
        Reads the drive-health artifact and returns its rows, or one handled error row.

    .DESCRIPTION
        Reads the artifact written by the Export-DriveHealthStats2 package and returns its lines
        unchanged. A missing client directory, or a missing, empty, unreadable, stale or malformed
        artifact, returns exactly one 'Drive health could not be read|Sensor error|<message>|||||'
        row instead, and the caller still exits 0 (R-21).
    #>
    $clientDirectory = Get-DriveHealthClientDirectory
    if (-not $clientDirectory) {
        Format-DriveHealthError -Message "Tanium Client directory was not found; the 'Path' value under 'HKLM:\SOFTWARE\Tanium\Tanium Client' is missing"
        return
    }

    $artifact = Join-Path -Path $clientDirectory -ChildPath 'Tools\DriveHealthStats2\drive-health.txt'
    if (-not (Test-Path -LiteralPath $artifact -PathType Leaf)) {
        Format-DriveHealthError -Message 'drive health data has not been collected; run the Export-DriveHealthStats2 package'
        return
    }

    $item = Get-Item -LiteralPath $artifact
    if (Test-DriveHealthArtifactStale -LastWriteTimeUtc $item.LastWriteTimeUtc) {
        Format-DriveHealthError -Message 'drive health data is stale; run the Export-DriveHealthStats2 package'
        return
    }

    try {
        $lines = @(Read-DriveHealthArtifactLines -Path $artifact)
    }
    catch {
        Format-DriveHealthError -Message "drive health data could not be read: $($_.Exception.Message)"
        return
    }

    if ($lines.Count -eq 0) {
        Format-DriveHealthError -Message 'drive health data is empty; run the Export-DriveHealthStats2 package'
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
