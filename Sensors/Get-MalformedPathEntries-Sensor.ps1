#Requires -Version 5.1

<#
.SYNOPSIS
    Reports malformed entries in the PATH environment variable from the file the paired package wrote, one pipe-delimited row each.

.DESCRIPTION
    Reads <Tanium Client directory>\Tools\MalformedPathEntries\malformed-path-entries.csv, the
    snapshot the Export-MalformedPathEntries package wrote after it analyzed the PATH (R-30, issue
    #183), and writes one row per finding, in the order found:

        <Entry>|<Issue>|<SuggestedEntry>

    The issues are the ones the package documents: unbalanced double quotes, a semicolon that
    splits a drive root from a relative entry, an empty or blank entry, a duplicate, a directory
    that does not exist, a quoted span holding several entries, and a %VAR% that a REG_SZ PATH
    left unexpanded. Writes nothing when the snapshot is fresh and reports no findings. Carriage
    return, line feed and pipe runs inside a field value are replaced with one space, so a row
    always has exactly three columns; tabs and empty fields are kept.

    The sensor only reads the file. It makes no existence probe, never reads or analyzes the PATH,
    and writes nothing. The Tanium Client directory comes from the Path value of
    HKLM:\SOFTWARE\Tanium\Tanium Client (64-bit view first, then the 32-bit view); each candidate
    is tried in turn and the first whose file can be read is used, so a leftover 64-bit key cannot
    hide a good 32-bit one. The file is the artifact the package published atomically, so the
    sensor never reads a half-written file.

    The file must have the exact header Entry,Issue,SuggestedEntry,CollectedAtUtc, a first
    metadata record (empty Entry, Issue CollectionSucceeded or CollectionFailed, a round-trip UTC
    CollectedAtUtc), and findings that each have an Issue and an empty CollectedAtUtc. The whole
    snapshot is validated before any finding is written. A snapshot that holds only the metadata
    record is a healthy PATH. The checks run in this order: read, schema and metadata, future
    timestamp, stale, CollectionFailed, findings.

    Every handled failure writes exactly one three-column row on the success stream and exits 0
    (R-21), so Tanium's column parsing keeps working:

        PATH results unavailable|Sensor error|<reason>

    The reasons, each ending with an instruction where the package can fix it:
    - missing: PATH results have not been collected; run the Export-MalformedPathEntries package
    - empty (no content, or a header with no metadata record): PATH results file is empty; run
      the Export-MalformedPathEntries package
    - unreadable (access or sharing failure, CSV that does not parse, wrong header, bad metadata,
      a finding without an Issue, or no usable Tanium Client directory): PATH results could not
      be read: <message>; run the Export-MalformedPathEntries package
    - future (more than 5 minutes ahead of now): PATH results have a future timestamp; check the
      endpoint clock
    - stale (older than 26 hours): PATH results are stale (collected <yyyy-MM-dd HH:mm> UTC, limit
      26 hours); run the Export-MalformedPathEntries package

    A fresh CollectionFailed snapshot (the package could not analyze the PATH, for example it was
    empty) writes the row

        PATH could not be analyzed|Sensor error|<message>; rerun the Export-MalformedPathEntries package

    The age comes from the CollectedAtUtc inside the file, which survives a copy or a restore,
    and is compared with this endpoint's clock. The 26 hours assume the package runs daily plus 2
    hours; change the MaxAgeHours default of Get-MalformedPathRow if the schedule differs.

    Windows-only: Tanium runs PowerShell sensors on Windows, and this reports the Windows PATH.
    Read-only (R-17): it reads one registry value and one file. Runs in-process on Windows
    PowerShell 5.1 and PowerShell 7.

    The file is trusted: it is only as safe as the folder it sits in. Under the default Tanium
    Client directory only SYSTEM and administrators can write there; a client installed in a
    folder that standard users can write would let them forge the result.

.EXAMPLE
    .\Get-MalformedPathEntries-Sensor.ps1

    C:\;Program Files\Foo|Incorrect semicolon after drive letter, suggest joining|C:\Program Files\Foo

    Example shape only; the rows depend on the snapshot the package wrote.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows only. No admin rights needed.
    Published as an endpoint sensor with three columns: Entry, Issue, SuggestedEntry.
    Pairs with Packages/System/Export-MalformedPathEntries-Package.ps1.
    Imported from jesse-slaton/powershell-utilities at
    759837f06d42a6d10c38da2dfbaf247572b1e033, from
    Scripts/System/Get-MalformedPathEntries-Sensor.ps1,
    Modules/PathRepair/Public/Get-MalformedPathEntry.ps1 and
    Modules/PathRepair/Private/PathHelpers.ps1. The analysis moved to the package in #183; this
    script keeps the #181 row formatter.

    The file is read with [System.IO.File]::ReadAllText and parsed with ConvertFrom-Csv rather
    than Import-Csv: it is the same parser, and ReadAllText raises typed exceptions (file not
    found, access denied) that the sensor classifies, with no provider startup cost on the 32-bit
    host.

    R-18 history this split retires: the all-in-one sensor took about 21 s with one unreachable
    UNC entry on the Windows 11 validation VM (about 42 s with three), against the 1000 ms budget.
    The sensor now does no PATH check and no network access.

    Rule R-17 allowlist: the script calls only its own functions, Set-StrictMode and
    ConvertFrom-Csv, and it never probes for a file or directory first, because a probe that
    reports an access failure as not found would hide the real cause.
#>
[CmdletBinding()]
param ()

Set-StrictMode -Version 3.0


function Get-TaniumClientPathFromView {
    <#
    .SYNOPSIS
        Returns the raw Path value of the Tanium Client registry key in one registry view, or $null.

    .DESCRIPTION
        Opens the given registry view and reads the Path value of the Tanium Client key. The raw
        value (still possibly quoted or empty) is returned; the caller trims it and checks its
        shape. Kept in its own function so tests can mock the per-view read (the seam).

    .PARAMETER View
        'Registry64' or 'Registry32': which registry view to open.

    .EXAMPLE
        Get-TaniumClientPathFromView -View Registry64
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

function Get-MalformedPathClientCandidate {
    <#
    .SYNOPSIS
        Returns the candidate Tanium Client directories, 64-bit view first.

    .DESCRIPTION
        Reads the Path value in the 64-bit then the 32-bit registry view (R-14), trims whitespace
        and surrounding double quotes, and keeps a value that is a drive-rooted path (a drive letter, a colon and a backslash first). A
        UNC, device, relative or drive-relative value is refused by its text alone. There is no
        existence probe: the caller reads the file under each candidate and keeps the first that
        reads. Duplicates are dropped.

    .EXAMPLE
        Get-MalformedPathClientCandidate
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $candidates = @()
    foreach ($view in 'Registry64', 'Registry32') {
        try {
            $candidate = Get-TaniumClientPathFromView -View $view
        }
        catch {
            # A failing view must not stop the fallback to the other one; the reader reports a
            # missing artifact when neither view yields a usable directory.
            continue
        }
        if (-not $candidate) { continue }
        $candidate = $candidate.Trim().Trim('"')
        if ($candidate -notmatch '^[A-Za-z]:\\') { continue }
        # A mapped network drive reports Network without being contacted; a read from it could
        # still block, so only a fixed local drive is a candidate.
        if ((Get-MalformedPathDriveType -Path $candidate) -ne [System.IO.DriveType]::Fixed) { continue }
        if ($candidates -notcontains $candidate) { $candidates += $candidate }
    }
    $candidates
}

function Get-MalformedPathDriveType {
    <#
    .SYNOPSIS
        Returns the drive type of a drive-rooted path, or nothing when it cannot be read.

    .DESCRIPTION
        Reads [System.IO.DriveInfo] for the path's root. This is local mount metadata, so a mapped
        but unreachable network drive reports Network without being contacted; the caller then
        refuses it, because reading an artifact from it could block the sensor (R-18).

    .PARAMETER Path
        A drive-rooted path such as a Tanium Client directory.
    #>
    [CmdletBinding()]
    param ([string]$Path)

    try {
        $root = [System.IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrEmpty($root)) { return $null }
        ([System.IO.DriveInfo]::new($root)).DriveType
    }
    catch {
        return $null
    }
}

function Format-PathSensorRow {
    <#
    .SYNOPSIS
        Formats one finding as a three-column, pipe-delimited sensor row.

    .DESCRIPTION
        Replaces runs of carriage return, line feed or pipe inside a value with one space, so
        a PATH entry that holds them cannot add a column or split the row. Outputs one string.

    .PARAMETER Entry
        The PATH entry as found.

    .PARAMETER Issue
        The issue name.

    .PARAMETER SuggestedEntry
        The corrected entry, or Delete.

    .EXAMPLE
        Format-PathSensorRow -Entry 'C:\Tools' -Issue 'Duplicate entry' -SuggestedEntry 'Delete'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [string]$Entry,

        [AllowEmptyString()]
        [string]$Issue,

        [AllowEmptyString()]
        [string]$SuggestedEntry
    )

    $pattern = '[\r\n|]+'
    '{0}|{1}|{2}' -f ($Entry -replace $pattern, ' '), ($Issue -replace $pattern, ' '), ($SuggestedEntry -replace $pattern, ' ')
}

function Format-PathSensorError {
    <#
    .SYNOPSIS
        Formats one handled failure as its three-column error row.

    .DESCRIPTION
        Outputs '<Title>|Sensor error|<Reason>' with carriage return, line feed and pipe runs in
        the reason replaced by one space. An empty reason becomes 'unknown error', so a failure
        with no message still writes its row (R-21).

    .PARAMETER Title
        The first column: 'PATH results unavailable' or 'PATH could not be analyzed'.

    .PARAMETER Reason
        The failure text.

    .EXAMPLE
        Format-PathSensorError -Title 'PATH results unavailable' -Reason 'PATH results file is empty'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Title,

        [AllowEmptyString()]
        [string]$Reason
    )

    if (-not $Reason -or -not $Reason.Trim()) {
        $Reason = 'unknown error'
    }
    '{0}|Sensor error|{1}' -f $Title, ($Reason -replace '[\r\n|]+', ' ')
}

function Test-MalformedPathReparsePoint {
    <#
    .SYNOPSIS
        True when any component of a path is a reparse point (a symlink or junction).

    .DESCRIPTION
        A fixed client drive does not stop a directory under it from being a symlink to a UNC
        share; reading through it would perform network I/O and could block the sensor. Every
        component is checked with File.GetAttributes before the caller reads the file. A missing
        component is not a reparse point: the read reports it.

    .PARAMETER Path
        The artifact path.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($full)
    $current = $root
    foreach ($part in ($full.Substring($root.Length) -split '[\\/]')) {
        if (-not $part) { continue }
        $current = [System.IO.Path]::Combine($current, $part)
        try {
            $attributes = [System.IO.File]::GetAttributes($current)
        }
        catch {
            return $false
        }
        if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
    }
    return $false
}

function Read-MalformedPathArtifactText {
    <#
    .SYNOPSIS
        Returns the artifact's text. Throws when the file cannot be read.

    .DESCRIPTION
        [System.IO.File]::ReadAllText throws a typed exception for a missing file or folder, an
        access failure or a sharing violation, and honors a UTF-8 BOM. It also avoids the
        provider-cmdlet startup cost on the 32-bit 5.1 host. No existence check comes first.

    .PARAMETER Path
        The artifact path.

    .EXAMPLE
        Read-MalformedPathArtifactText -Path 'C:\Program Files\Tanium\Tanium Client\Tools\MalformedPathEntries\malformed-path-entries.csv'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (Test-MalformedPathReparsePoint -Path $Path) {
        throw 'the artifact path contains a reparse point (a symlink or junction), which could reach a network share'
    }
    [System.IO.File]::ReadAllText($Path)
}

function ConvertFrom-MalformedPathSnapshot {
    <#
    .SYNOPSIS
        Parses and validates the snapshot text, returning its metadata and findings.

    .DESCRIPTION
        Parses the text with ConvertFrom-Csv and validates the whole snapshot before anything is
        returned. Outputs one object with State (Ok or Empty), Metadata (the first record, Ok
        only), CollectedAtUtc (a UTC DateTime, Ok only) and Findings. Blank or whitespace-only
        text, and a header with no record, give Empty. Throws a message fit for the unreadable row
        when the CSV does not parse, a record lacks a field, the header is not exactly Entry,
        Issue, SuggestedEntry, CollectedAtUtc, the first record is not a valid metadata record, or
        a later record is a metadata record, has a timestamp, or has no Issue.

    .PARAMETER Text
        The artifact text.

    .EXAMPLE
        ConvertFrom-MalformedPathSnapshot -Text $text
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowEmptyString()]
        [string]$Text
    )

    if (-not $Text -or -not $Text.Trim()) {
        return [pscustomobject]@{ State = 'Empty'; Metadata = $null; CollectedAtUtc = $null; Findings = @() }
    }

    try {
        $records = @($Text | ConvertFrom-Csv -ErrorAction Stop)
    }
    catch {
        throw "the CSV could not be parsed ($($_.Exception.Message))"
    }
    if ($records.Count -eq 0) {
        return [pscustomobject]@{ State = 'Empty'; Metadata = $null; CollectedAtUtc = $null; Findings = @() }
    }

    $expected = 'Entry,Issue,SuggestedEntry,CollectedAtUtc'
    foreach ($record in $records) {
        $names = @()
        foreach ($property in $record.PSObject.Properties) {
            $names += $property.Name
        }
        if (($names -join ',') -cne $expected) {
            throw "the header is not $expected"
        }
        foreach ($property in $record.PSObject.Properties) {
            if ($null -eq $property.Value) {
                throw 'a record has fewer fields than the header'
            }
        }
    }

    $metadata = $records[0]
    if ($metadata.Entry -ne '') {
        throw 'the first record is not a metadata record (its Entry is not empty)'
    }
    if ($metadata.Issue -cne 'CollectionSucceeded' -and $metadata.Issue -cne 'CollectionFailed') {
        throw 'the first record is not a metadata record (its Issue is not CollectionSucceeded or CollectionFailed)'
    }
    $collected = [System.DateTime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::RoundtripKind
    $parsed = [System.DateTime]::TryParseExact($metadata.CollectedAtUtc, 'o', [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$collected)
    if (-not $parsed -or $collected.Kind -ne [System.DateTimeKind]::Utc) {
        throw 'the metadata record has no valid UTC CollectedAtUtc'
    }

    $findings = @()
    for ($index = 1; $index -lt $records.Count; $index++) {
        $record = $records[$index]
        if ($record.Issue -ceq 'CollectionSucceeded' -or $record.Issue -ceq 'CollectionFailed') {
            throw 'a metadata record appears after the first record'
        }
        if ($record.CollectedAtUtc -ne '') {
            throw 'a finding has a CollectedAtUtc value'
        }
        if ($record.Issue -eq '') {
            throw 'a finding has no Issue'
        }
        $findings += $record
    }

    [pscustomobject]@{ State = 'Ok'; Metadata = $metadata; CollectedAtUtc = $collected; Findings = $findings }
}

function Get-MalformedPathRow {
    <#
    .SYNOPSIS
        Reads the snapshot and returns its rows, or one handled error row.

    .DESCRIPTION
        Reads the artifact the Export-MalformedPathEntries package wrote under each candidate
        Tanium Client directory and parses the first file that reads. Returns one row per
        finding, nothing for a healthy snapshot, or exactly one error row for a missing, empty,
        unreadable, future-dated, stale or CollectionFailed snapshot; the caller still exits 0
        (R-21). See the script help for the row texts.

    .PARAMETER NowUtc
        The current time in UTC. Defaults to the clock; tests pass a fixed time.

    .PARAMETER MaxAgeHours
        The staleness limit in hours. Defaults to 26: a daily package schedule plus 2 hours.

    .PARAMETER FutureToleranceMinutes
        How many minutes ahead of now a timestamp may be. Defaults to 5.

    .EXAMPLE
        Get-MalformedPathRow
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [System.DateTime]$NowUtc = [System.DateTime]::UtcNow,

        [double]$MaxAgeHours = 26,

        [double]$FutureToleranceMinutes = 5
    )

    $title = 'PATH results unavailable'
    $rerun = 'run the Export-MalformedPathEntries package'

    $text = $null
    $haveText = $false
    $missing = $false
    $unreadable = $null
    $candidates = @(Get-MalformedPathClientCandidate)
    foreach ($directory in $candidates) {
        $artifact = [System.IO.Path]::Combine($directory, 'Tools', 'MalformedPathEntries', 'malformed-path-entries.csv')
        # Read first and classify the failure rather than probing: a probe can answer "not
        # found" for an access-denied path. Only a genuine not-found means it was not collected.
        try {
            $text = Read-MalformedPathArtifactText -Path $artifact
            $haveText = $true
            break
        }
        catch {
            # A .NET method call that throws is wrapped in MethodInvocationException; classify
            # the underlying exception.
            $reason = $_.Exception
            if ($reason -is [System.Management.Automation.MethodInvocationException] -and $reason.InnerException) {
                $reason = $reason.InnerException
            }
            if ($reason -is [System.IO.FileNotFoundException] -or $reason -is [System.IO.DirectoryNotFoundException]) {
                $missing = $true
            }
            elseif (-not $unreadable) {
                $unreadable = $reason.Message
            }
        }
    }

    if (-not $haveText) {
        if ($unreadable) {
            Format-PathSensorError -Title $title -Reason "PATH results could not be read: $unreadable; $rerun"
        }
        elseif ($missing) {
            Format-PathSensorError -Title $title -Reason "PATH results have not been collected; $rerun"
        }
        else {
            Format-PathSensorError -Title $title -Reason "PATH results could not be read: Tanium Client directory not found; $rerun"
        }
        return
    }

    try {
        $snapshot = ConvertFrom-MalformedPathSnapshot -Text $text
    }
    catch {
        Format-PathSensorError -Title $title -Reason "PATH results could not be read: $($_.Exception.Message); $rerun"
        return
    }
    if ($snapshot.State -eq 'Empty') {
        Format-PathSensorError -Title $title -Reason "PATH results file is empty; $rerun"
        return
    }

    if (($snapshot.CollectedAtUtc - $NowUtc).TotalMinutes -gt $FutureToleranceMinutes) {
        Format-PathSensorError -Title $title -Reason 'PATH results have a future timestamp; check the endpoint clock'
        return
    }
    if (($NowUtc - $snapshot.CollectedAtUtc).TotalHours -gt $MaxAgeHours) {
        $collectedText = $snapshot.CollectedAtUtc.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        Format-PathSensorError -Title $title -Reason "PATH results are stale (collected $collectedText UTC, limit $MaxAgeHours hours); $rerun"
        return
    }
    if ($snapshot.Metadata.Issue -ceq 'CollectionFailed') {
        $failure = [string]$snapshot.Metadata.SuggestedEntry -replace '[\r\n|]+', ' '
        if (-not $failure.Trim()) { $failure = 'unknown error' }
        Format-PathSensorError -Title 'PATH could not be analyzed' -Reason "$failure; rerun the Export-MalformedPathEntries package"
        return
    }

    foreach ($finding in $snapshot.Findings) {
        Format-PathSensorRow -Entry $finding.Entry -Issue $finding.Issue -SuggestedEntry $finding.SuggestedEntry
    }
}

Get-MalformedPathRow
exit 0
