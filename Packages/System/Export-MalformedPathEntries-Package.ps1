#Requires -Version 5.1

<#
.SYNOPSIS
    Finds malformed entries in the PATH environment variable and writes them to a file for the paired sensor.

.DESCRIPTION
    Splits the PATH of this process (the merged Machine and User PATH) on semicolons outside
    double quotes (on every semicolon when the quotes are unbalanced) and checks each entry for:
    - Unbalanced double quotes
    - A semicolon after a drive root that splits one entry in two: a bare drive root followed by
      a relative entry, such as C:\;Program Files\Foo, reported as one entry when the joined path
      (C:\Program Files\Foo) is an existing directory and holds no %VAR% reference
    - An empty or blank entry
    - A duplicate of an earlier entry (case-insensitive)
    - A directory that does not exist (a bare drive root such as C:\ is never reported)
    - A quoted entry holding semicolons that is not a directory (stray quotes around entries)
    - A %VAR% reference that this process can expand but Windows did not: the process PATH is
      already expanded, so it came from a REG_SZ PATH, where Windows does not expand %VAR%. It is
      reported with SuggestedEntry the entry unchanged, since the fix is to make that PATH
      REG_EXPAND_SZ, even when a folder with the literal %VAR% name exists (it is never checked
      for existence). An entry whose variable is not set is checked as written, like any other

    This package does the slow check the Get-MalformedPathEntries sensor used to do in-process,
    and writes the result to a file the sensor then only reads (R-30, issue #183). Each entry is
    checked with [System.IO.Directory]::Exists, which has no timeout, so one unreachable UNC entry
    costs about 21 s. Splitting keeps the sensor under its 1000 ms budget (R-18) while this
    package, which is not bound by R-18, does the work.

    The artifact is <Tanium Client directory>\Tools\MalformedPathEntries\malformed-path-entries.csv.
    The Tanium Client directory is read from the Path value of HKLM:\SOFTWARE\Tanium\Tanium Client
    (64-bit view first, then the 32-bit view, R-14) and must be a rooted path on a Fixed local
    drive; a UNC, relative, mapped or removable location is refused and nothing is written. The
    location is chosen because only SYSTEM and administrators can write under the default Tanium
    Client directory, so a standard user cannot plant or edit the results; that protection is a
    deployment prerequisite, and a client installed in a folder that standard users can write
    would let them forge a healthy result or flood the sensor with rows.

    CSV contract, four columns in this order, written as UTF-8 with a BOM and read with
    ConvertFrom-Csv:

        Entry,Issue,SuggestedEntry,CollectedAtUtc

    Record 1 is always a metadata record: Entry is empty, Issue is CollectionSucceeded or
    CollectionFailed, SuggestedEntry is empty (or the analyzer error message when the analysis
    failed) and CollectedAtUtc is the round-trip UTC time (format 'o') taken AFTER the analysis
    finished, so a long run over unreachable UNC entries is not born stale. Records 2 onward are
    the findings in the order found, with the raw Entry, Issue and SuggestedEntry values and an
    empty CollectedAtUtc; a CollectionFailed snapshot has none. A healthy PATH is therefore the
    header plus the one CollectionSucceeded record. The sensor strips carriage returns, line
    feeds and pipes when it formats a row; the file keeps the raw values.

    The file is written atomically: the text goes to a temp file in the same folder, which is then
    moved or replaced into place, so the sensor never reads a half-written file. A failed publish
    leaves the previous snapshot in place.

    Freshness: the sensor treats a snapshot older than 26 hours as stale and one more than 5
    minutes in the future as a clock problem. Scheduling this package is deployment wiring and out
    of scope here; the 26 hours assume a daily schedule plus 2 hours, so change the sensor's one
    default if the schedule differs. The package analyzes the PATH of the process it runs in,
    which for a Tanium action is the Tanium Client's environment, not an interactive session's.
    Package actions run in a 32-bit process by default (R-14), so WOW64 file system redirection
    hides System32-only directories from the check; compare the findings with the old in-process
    sensor on one machine before relying on them.

    Windows-only: Tanium runs PowerShell packages on Windows, and this reports the Windows PATH.
    Runs in-process on Windows PowerShell 5.1 and PowerShell 7. No admin rights are needed by the
    code itself, but writing under the Tanium Client directory needs SYSTEM or administrator.

    Exit codes (R-27 does not apply; this is a platform package): 0 when a CollectionSucceeded
    snapshot was published, or when -WhatIf or -Confirm declined the write. 1 when there is no
    usable Tanium Client directory (nothing is written), when the snapshot could not be published,
    or when the PATH could not be analyzed (an empty PATH, for example). In the last case a
    CollectionFailed snapshot is published first, so the sensor reports the failure, and then the
    error is written and the package exits 1 so the Tanium action shows as failed. This differs
    from the drive-health pair, which exits 0 with error rows; a failed analysis should fail the
    action. The script body is one call plus the exit.

    R-22 (idempotent): running it twice rewrites the same file. R-23: it declares
    SupportsShouldProcess; one ShouldProcess check runs before the analysis, so -WhatIf runs no
    PATH checks and writes nothing, and a second one gates the folder creation. R-24: the artifact
    is the package's output, not a log; this package writes no log. R-25: no registry rate limiter
    is added; the daily schedule bounds how often it runs. Worst case the run takes about 21 s per
    unreachable UNC entry on PATH, so the Tanium action timeout must exceed that.

.EXAMPLE
    .\Export-MalformedPathEntries-Package.ps1

    Analyzes the PATH and publishes the snapshot to the Tanium Client Tools folder.

.EXAMPLE
    .\Export-MalformedPathEntries-Package.ps1 -WhatIf

    Reports the write it would make and does nothing else; no PATH entry is checked.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows only. Pairs with
    Sensors/Get-MalformedPathEntries-Sensor.ps1, which reads the artifact.
    Imported from jesse-slaton/powershell-utilities at
    759837f06d42a6d10c38da2dfbaf247572b1e033, from
    Scripts/System/Get-MalformedPathEntries-Sensor.ps1,
    Modules/PathRepair/Public/Get-MalformedPathEntry.ps1 and
    Modules/PathRepair/Private/PathHelpers.ps1.
    Get-MalformedPathEntry, Read-EnvironmentVariable, Test-PathDirectory, Join-SplitDriveRoot and
    Split-PathValue were moved here unchanged from the #181 sensor (#183). This copy is frozen at
    the pinned SHA and does not track later fixes made in powershell-utilities.

    The R-18 history this split retires, kept for context: the all-in-one sensor measured on the
    Windows 11 validation VM, Windows PowerShell 5.1, process PATH only, about 8 ms for five local
    entries in steady state, 149 ms for the first call in the process, about 21 s for one
    unreachable UNC entry and about 42 s for three.
#>

[CmdletBinding(SupportsShouldProcess)]
param()

Set-StrictMode -Version 3.0

function Get-MalformedPathEntry {
    <#
    .SYNOPSIS
        Reports malformed entries in the PATH environment variable of the current process.

    .DESCRIPTION
        Splits the current process PATH on semicolons outside double quotes and checks each
        entry, as this script's help describes. Outputs one object per malformed entry with
        Entry, Issue and SuggestedEntry properties. When an entry has several issues, the
        last check that matched wins, in the order listed, except that a duplicate copy of an
        unexpanded %VAR% entry stays a Duplicate entry (Delete): the first copy carries the
        %VAR% report. SuggestedEntry is either a corrected entry or the word Delete. For a
        split drive root, Entry is the pair as it appears in PATH and SuggestedEntry the
        joined path, or Delete when the joined path repeats an earlier entry. A later entry
        equal to a joined path (C:\;Tools;C:\Tools) is a duplicate only once that join is
        applied, so it is reported with the Issue naming the joined entry and SuggestedEntry
        'Delete after joining' (not a bare Delete); a later entry equal to a real earlier
        entry stays a plain duplicate to Delete. Reads only; changes nothing.

        The alias Get-MalformedPathEntries is kept.

    .EXAMPLE
        Get-MalformedPathEntry

        Lists the malformed entries of the current PATH.

    .EXAMPLE
        Get-MalformedPathEntry | ForEach-Object { "$($_.Entry)|$($_.Issue)|$($_.SuggestedEntry)" }

        Formats the result as pipe-delimited rows.

    .NOTES
        A drive root followed by a rooted entry (C:\;D:\Tools), a quoted one, or a join that
        is not an existing directory is not a split entry. Nor is a join holding a %VAR%
        reference: the process PATH is already expanded, so that %VAR% is one Windows did
        not expand, and such a pair is not joined. The entry after the drive root is then
        checked on its own, as listed above.
    #>
    [CmdletBinding()]
    [Alias('Get-MalformedPathEntries')]
    param ()

    $pathRaw = Read-EnvironmentVariable -Name 'PATH'
    if ([string]::IsNullOrEmpty($pathRaw)) {
        Write-Error 'An error occurred while analyzing the PATH variable: The PATH environment variable is empty or not set.'
        return
    }

    # Remove leading/trailing semicolons and split on semicolons outside quotes
    $pathEntries = @(Split-PathValue -Value $pathRaw.Trim(';'))
    $seenPaths = @{}
    # Joined paths proposed so far. A later entry equal to one is a duplicate only once that join
    # is applied, so it is not in $seenPaths (which holds real entries).
    $joinedPaths = @{}

    for ($index = 0; $index -lt $pathEntries.Count; $index++) {
        $entry = $pathEntries[$index]
        $suggestedEntry = $entry
        $issue = $null

        # The pair is reported once, and the entry after the drive root is not checked alone.
        if ($index + 1 -lt $pathEntries.Count) {
            $next = $pathEntries[$index + 1]
            $joined = Join-SplitDriveRoot -Entry $entry -Next $next
            # The process PATH is already expanded, so any %VAR% still in it is one Windows did
            # not expand: the REG_SZ rule of Repair-PathEntry applies, and such a pair is not
            # joined. Its halves are checked one by one below.
            if ($joined -and $joined -notmatch '%[^%;]+%' -and (Test-PathDirectory -Path $joined -Literal)) {
                if ($seenPaths.ContainsKey($joined) -or $joinedPaths.ContainsKey($joined)) {
                    [PSCustomObject]@{
                        Entry          = "$entry;$next"
                        Issue          = 'Incorrect semicolon after drive letter, joined entry is a duplicate'
                        SuggestedEntry = 'Delete'
                    }
                } else {
                    [PSCustomObject]@{
                        Entry          = "$entry;$next"
                        Issue          = 'Incorrect semicolon after drive letter, suggest joining'
                        SuggestedEntry = $joined
                    }
                    $joinedPaths[$joined] = $true
                }
                $index++
                continue
            }
        }

        $quoteCount = ($entry -split '"').Count - 1
        if ($quoteCount % 2 -ne 0) {
            $suggestedEntry = $entry -replace '"', ''
            $issue = 'Unbalanced double-quotes, suggest removal'
        }

        if ([string]::IsNullOrWhiteSpace($entry)) {
            $issue = 'Empty or blank entry'
            $suggestedEntry = 'Delete'
        }

        $duplicate = $seenPaths.ContainsKey($entry)
        if ($duplicate) {
            $issue = 'Duplicate entry'
            $suggestedEntry = 'Delete'
        } else {
            $seenPaths[$entry] = $true
            if ($joinedPaths.ContainsKey($entry)) {
                # Only a proposed join repeats it: deleting this copy without that join would lose it.
                $issue = "Duplicate of the joined entry '$entry' above, only once that join is applied"
                $suggestedEntry = 'Delete after joining'
            }
        }

        # The process PATH is already expanded, so a %VAR% left in it was never expanded by
        # Windows (a REG_SZ PATH). That is reported whether or not a folder of that literal
        # name exists, since the user means the expanded folder; a duplicate copy keeps its
        # Delete suggestion (the first copy carries this report). Every other entry is
        # checked as written.
        $unexpanded = $entry -match '%[^%;]+%' -and [System.Environment]::ExpandEnvironmentVariables($entry) -cne $entry
        if ($unexpanded) {
            if (-not $duplicate) {
                $issue = 'REG_SZ PATH: %VAR% is not expanded by Windows, suggest REG_EXPAND_SZ'
                $suggestedEntry = $entry
            }
        } elseif ($entry -notmatch '^("?)[A-Z]:\\\1$' -and -not (Test-PathDirectory -Path $entry -Literal)) {
            # A drive root, with or without a balanced pair of quotes, is exempt. -notmatch ignores case.
            $issue = 'Non-existent directory'
            $suggestedEntry = 'Delete'
            if ($entry -match '^"(?=[^"]*[^";\s])[^"]*;[^"]*"$') {
                $issue = 'Quoted span holds several entries, suggest removing the quotes'
                $suggestedEntry = @($entry.Trim('"') -split ';' | Where-Object { $_.Trim() }) -join ';'
            }
        }

        if ($issue) {
            [PSCustomObject]@{
                Entry          = $entry
                Issue          = $issue
                SuggestedEntry = $suggestedEntry
            }
        }
    }
}

function Read-EnvironmentVariable {
    <#
    .SYNOPSIS
        Returns the value of an environment variable in one scope.

    .DESCRIPTION
        Calls [System.Environment]::GetEnvironmentVariable. Returns $null when the variable
        is not set. Reads only; changes nothing.

    .PARAMETER Name
        The variable name, such as PATH.

    .PARAMETER Target
        Process (the default), User or Machine.

    .EXAMPLE
        Read-EnvironmentVariable -Name PATH
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [System.EnvironmentVariableTarget]$Target = 'Process'
    )

    [System.Environment]::GetEnvironmentVariable($Name, $Target)
}

function Test-PathDirectory {
    <#
    .SYNOPSIS
        Reports whether a PATH entry names an existing directory.

    .DESCRIPTION
        Strips surrounding double quotes, expands %VAR% references for this check only (the
        entry itself is never changed) unless Literal is set, and returns $true when the
        result is an existing file-system directory, $false otherwise (including for a blank
        entry). Uses [System.IO.Directory]::Exists, so the path is taken literally (no
        wildcards, no PowerShell drives such as Env: or ~), and a relative entry is resolved
        against the process working directory. Reads only; changes nothing.

    .PARAMETER Path
        The PATH entry to check.

    .PARAMETER Literal
        Check the entry as written, without expanding %VAR% references: Windows does not
        expand them in a REG_SZ PATH or in a process PATH, which is already expanded.

    .EXAMPLE
        Test-PathDirectory -Path 'C:\Windows\System32'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [AllowEmptyString()]
        [string]$Path,

        [switch]$Literal
    )

    $trimmed = $Path.Trim('"')
    if (-not $Literal) {
        $trimmed = [System.Environment]::ExpandEnvironmentVariables($trimmed)
    }
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return $false
    }
    # Not Test-Path: it is provider-aware, so '~', 'Env:' or 'HKCU:\' would count as directories.
    [System.IO.Directory]::Exists($trimmed)
}

function Join-SplitDriveRoot {
    <#
    .SYNOPSIS
        Joins a bare drive root and the relative entry after it, when they read as one path.

    .DESCRIPTION
        A misplaced semicolon (C:\;Program Files\Foo) splits one PATH entry into a bare drive
        root and a relative remainder. When Entry is an unquoted bare drive root and Next
        is relative (not blank, no drive, not starting with a backslash, a slash, %, a
        dot or white space, and holding no double quote anywhere), outputs Entry followed
        by Next. Otherwise outputs $null, so a stray quote is left to UnbalancedQuotes.
        Checks text only; whether the joined path exists is the caller's test.

    .PARAMETER Entry
        The PATH entry that may be a bare drive root.

    .PARAMETER Next
        The PATH entry right after it.

    .EXAMPLE
        Join-SplitDriveRoot -Entry 'C:\' -Next 'Program Files\Foo'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [string]$Entry,

        [AllowEmptyString()]
        [string]$Next
    )

    if ($Entry -notmatch '^[A-Za-z]:\\$' -or [string]::IsNullOrWhiteSpace($Next) -or $Next -match '^([A-Za-z]:|[\\/%.\s])' -or $Next.Contains('"')) {
        return $null
    }
    $Entry + $Next
}

function Split-PathValue {
    <#
    .SYNOPSIS
        Splits a PATH value into its entries, keeping quoted semicolons inside an entry.

    .DESCRIPTION
        Splits on every semicolon that is outside double quotes, so 'A;"B;C";D' gives A,
        "B;C" and D. Only a quoted span that covers the whole entry keeps its semicolons:
        any other segment that still holds a semicolon (two stray quotes, 'A";B;C"') is
        split on every semicolon. When the value has an odd number of double quotes,
        quoting cannot be trusted and the value is split on every semicolon instead. Outputs
        one string per entry, including empty ones; an empty value gives one empty entry.

    .PARAMETER Value
        The PATH value to split.

    .EXAMPLE
        Split-PathValue -Value 'C:\Windows;"C:\Program Files\Tool";C:\Bin'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [string]$Value
    )

    if ((($Value -split '"').Count - 1) % 2 -ne 0) {
        return $Value.Split(';')
    }
    $segments = New-Object System.Collections.Generic.List[string]
    $current = New-Object System.Text.StringBuilder
    $inQuotes = $false
    foreach ($char in $Value.ToCharArray()) {
        if ($char -eq '"') {
            $inQuotes = -not $inQuotes
        }
        if ($char -eq ';' -and -not $inQuotes) {
            $segments.Add($current.ToString())
            $null = $current.Clear()
        } else {
            $null = $current.Append($char)
        }
    }
    $segments.Add($current.ToString())

    # Only a quoted span covering the whole entry keeps its semicolons. Two stray quotes
    # (an even total) would otherwise glue every entry between them into one.
    foreach ($segment in $segments) {
        if ($segment.Contains(';') -and $segment -notmatch '^"[^"]*"$') {
            $segment.Split(';')
        } else {
            $segment
        }
    }
}

function Get-LocalDriveType {
    <#
    .SYNOPSIS
        Returns the DriveType of a drive letter without reading the drive's contents.

    .DESCRIPTION
        Wraps System.IO.DriveInfo.DriveType, which the OS answers with the local GetDriveType
        value for a drive letter and never opens the target (a mapped network drive is reported
        as Network with no network round trip). Kept in its own function so tests can mock it.
        An invalid drive letter throws.

    .PARAMETER Letter
        The drive letter, such as C.

    .EXAMPLE
        Get-LocalDriveType -Letter C
    #>
    [CmdletBinding()]
    [OutputType([System.IO.DriveType])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Letter
    )

    (New-Object System.IO.DriveInfo $Letter).DriveType
}

function Get-TaniumClientPathFromView {
    <#
    .SYNOPSIS
        Returns the raw Path value of the Tanium Client registry key in one registry view, or $null.

    .DESCRIPTION
        Opens the given registry view and reads the Path value of the Tanium Client key. The raw
        value (still possibly quoted or empty) is returned; the caller trims it and checks the
        location. Kept in its own function so tests can mock the per-view read (the seam).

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

function Test-TaniumClientDirectory {
    <#
    .SYNOPSIS
        Reports whether a path is an existing directory.

    .DESCRIPTION
        Wraps [System.IO.Directory]::Exists, which never throws and takes the path literally.
        Kept in its own function so tests can mock it instead of needing a real drive letter.

    .PARAMETER Path
        The path to check.

    .EXAMPLE
        Test-TaniumClientDirectory -Path 'C:\Program Files\Tanium\Tanium Client'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    [System.IO.Directory]::Exists($Path)
}

function Get-MalformedPathClientDirectory {
    <#
    .SYNOPSIS
        Returns the Tanium Client installation directory, or $null when it cannot be used.

    .DESCRIPTION
        Reads the Path value of the Tanium Client registry key. R-14: the Tanium Client routes
        package actions through a 32-bit process by default and a 64-bit client registers
        natively, so the 64-bit view is tried first, then the 32-bit view. The value is trimmed of
        whitespace and surrounding double quotes. A value is used only when it is a drive-rooted
        path (UNC, device, relative and drive-relative paths are refused), the drive reports
        Fixed (DriveInfo answers locally, with no network round trip), and the directory exists;
        a leftover key from an upgraded client whose directory is gone is skipped. There is no
        fallback to a temp or ProgramData folder.

    .EXAMPLE
        Get-MalformedPathClientDirectory
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    foreach ($view in 'Registry64', 'Registry32') {
        $candidate = Get-TaniumClientPathFromView -View $view
        if (-not $candidate) { continue }
        $candidate = $candidate.Trim().Trim('"')
        if ($candidate -notmatch '^[A-Za-z]:\\') { continue }
        try {
            $driveType = Get-LocalDriveType -Letter $candidate.Substring(0, 1)
        }
        catch {
            continue
        }
        if ("$driveType" -ne 'Fixed') { continue }
        if (Test-TaniumClientDirectory -Path $candidate) {
            return $candidate
        }
    }
    return $null
}

function ConvertTo-MalformedPathSnapshotText {
    <#
    .SYNOPSIS
        Builds the CSV text of one snapshot: the metadata record, then the findings.

    .DESCRIPTION
        Outputs the header and one quoted record per line group, with the columns Entry, Issue,
        SuggestedEntry and CollectedAtUtc. Record 1 is the metadata record (Entry empty, Issue
        CollectionSucceeded, or CollectionFailed with the message in SuggestedEntry, and the
        round-trip UTC time in CollectedAtUtc). Findings follow with their raw values and an
        empty CollectedAtUtc; a failure carries none. Uses ConvertTo-Csv, which quotes every
        field, so pipes, commas, quotes, tabs and line breaks in a value survive. Changes nothing
        on disk.

    .PARAMETER Finding
        The objects from Get-MalformedPathEntry (Entry, Issue, SuggestedEntry).

    .PARAMETER FailureMessage
        The analyzer error message. When set, the snapshot is CollectionFailed and holds no
        findings.

    .PARAMETER CollectedAtUtc
        When the collection finished.

    .EXAMPLE
        ConvertTo-MalformedPathSnapshotText -CollectedAtUtc ([DateTime]::UtcNow)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyCollection()]
        [object[]]$Finding = @(),

        [AllowEmptyString()]
        [string]$FailureMessage,

        [Parameter(Mandatory)]
        [System.DateTime]$CollectedAtUtc
    )

    $failed = $PSBoundParameters.ContainsKey('FailureMessage')
    $stamp = $CollectedAtUtc.ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
    $records = New-Object 'System.Collections.Generic.List[object]'
    $records.Add([pscustomobject][ordered]@{
            Entry          = ''
            Issue          = $(if ($failed) { 'CollectionFailed' } else { 'CollectionSucceeded' })
            SuggestedEntry = $(if ($failed) { $FailureMessage } else { '' })
            CollectedAtUtc = $stamp
        })
    if (-not $failed) {
        foreach ($item in $Finding) {
            $records.Add([pscustomobject][ordered]@{
                    Entry          = [string]$item.Entry
                    Issue          = [string]$item.Issue
                    SuggestedEntry = [string]$item.SuggestedEntry
                    CollectedAtUtc = ''
                })
        }
    }
    # No -NoTypeInformation: PowerShell 7.4 and later warn that it is obsolete, while 5.1 needs it
    # to omit the #TYPE line. Drop that first line when 5.1 writes it, so both hosts agree.
    $lines = @($records | ConvertTo-Csv)
    if ($lines[0].StartsWith('#TYPE')) { $lines = $lines[1..($lines.Count - 1)] }
    ($lines -join "`r`n") + "`r`n"
}

function Move-MalformedPathArtifact {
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

    .EXAMPLE
        Move-MalformedPathArtifact -Source $tmp -Destination $artifact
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
        # and .NET (7). NullString passes a real null, meaning no backup.
        [System.IO.File]::Replace($Source, $Destination, [NullString]::Value)
    }
    else {
        [System.IO.File]::Move($Source, $Destination)
    }
}

function Export-MalformedPathEntries {
    <#
    .SYNOPSIS
        Analyzes the PATH and writes the snapshot to the artifact file, returning the exit code.

    .DESCRIPTION
        Resolves the Tanium Client directory, asks ShouldProcess once, runs the analysis once
        (Get-MalformedPathEntry), then writes the snapshot atomically to
        <Tanium Client directory>\Tools\MalformedPathEntries\malformed-path-entries.csv: the text
        goes to a temp file in the same folder, which is moved or replaced into place (retried when
        a reader holds the file). Returns 0 when a CollectionSucceeded snapshot was published or
        the write was declined, and 1 when there is no usable Tanium Client directory, the publish
        failed, or the PATH could not be analyzed (a CollectionFailed snapshot is published first
        when the destination is usable).

    .EXAMPLE
        $exitCode = Export-MalformedPathEntries
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param()

    $clientDirectory = Get-MalformedPathClientDirectory
    if (-not $clientDirectory) {
        Write-Error "the Tanium Client directory was not found on a fixed local drive; the 'Path' value under 'HKLM:\SOFTWARE\Tanium\Tanium Client' is missing or unusable"
        return 1
    }

    $folder = Join-Path -Path $clientDirectory -ChildPath 'Tools\MalformedPathEntries'
    $artifact = Join-Path -Path $folder -ChildPath 'malformed-path-entries.csv'
    $tmp = Join-Path -Path $folder -ChildPath ('.malformed-path.' + [System.Guid]::NewGuid().ToString('N') + '.part')
    $analysisError = $null

    try {
        # R-23: -WhatIf and -Confirm report and write nothing. The check runs BEFORE the analysis,
        # so a -WhatIf run never checks a PATH entry (an unreachable UNC entry costs about 21 s).
        if (-not $PSCmdlet.ShouldProcess($artifact, 'write the malformed PATH results')) {
            return 0
        }

        $findings = @()
        $failureMessage = $null
        try {
            $findings = @(Get-MalformedPathEntry -ErrorAction Stop)
        }
        catch {
            $failureMessage = [string]$_.Exception.Message
            $analysisError = $failureMessage
        }

        # Taken after the analysis, so a slow run is not stale on arrival.
        $collectedAtUtc = [DateTime]::UtcNow
        if ($null -ne $failureMessage) {
            $text = ConvertTo-MalformedPathSnapshotText -FailureMessage $failureMessage -CollectedAtUtc $collectedAtUtc
        }
        else {
            $text = ConvertTo-MalformedPathSnapshotText -Finding $findings -CollectedAtUtc $collectedAtUtc
        }

        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            if ($PSCmdlet.ShouldProcess($folder, 'create the Tools\MalformedPathEntries folder')) {
                # -ErrorAction Stop: a folder-create failure is exactly one error and exit 1.
                $null = New-Item -Path $folder -ItemType Directory -ErrorAction Stop
            }
            else {
                # Declining this prompt declines the write: without the folder there is nothing to
                # publish, so report success-by-decline instead of failing on the missing folder.
                return 0
            }
        }

        # R-06: Ignore keeps a sweep failure out of the package's own error reporting. Remove temp
        # files left by a killed run that are older than an hour, so a crash on every run does not
        # grow the folder by one file each time (R-22). -Force so the dot-prefixed temp files are
        # seen on every host (hidden on Unix-like file systems).
        $leftovers = @(Get-ChildItem -LiteralPath $folder -Filter '.malformed-path.*.part' -File -Force -ErrorAction Ignore)
        foreach ($leftover in $leftovers) {
            if (([DateTime]::UtcNow - $leftover.LastWriteTimeUtc).TotalHours -gt 1) {
                # R-06: Ignore, a sweep failure must not fail the run. The write was approved above.
                Remove-Item -LiteralPath $leftover.FullName -Force -ErrorAction Ignore -WhatIf:$false -Confirm:$false
            }
        }

        # UTF-8 with a BOM, through WriteAllText rather than Export-Csv -Encoding UTF8 (a BOM on
        # 5.1, none on 7): the sensor's ReadAllText honors the BOM, so a non-ASCII entry survives.
        [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding $true))

        # Retry the final replace/move when a reader holds the artifact without FILE_SHARE_DELETE
        # (a sharing violation). Only System.IO.IOException is retried; anything else, and the last
        # attempt, rethrows.
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try {
                Move-MalformedPathArtifact -Source $tmp -Destination $artifact
                break
            }
            catch [System.IO.IOException] {
                if ($attempt -eq 5) { throw }
                Start-Sleep -Milliseconds 200
            }
        }
    }
    catch {
        Write-Error "could not write the malformed PATH artifact: $($_.Exception.Message)"
        # Ignore: a cleanup failure must not mask the write failure this package is reporting (R-06).
        Remove-Item -LiteralPath $tmp -Force -ErrorAction Ignore -WhatIf:$false -Confirm:$false
        return 1
    }

    if ($null -ne $analysisError) {
        # The CollectionFailed snapshot is published, so the sensor reports it; the error and
        # exit 1 make the Tanium action show as failed.
        Write-Error "the PATH could not be analyzed: $analysisError"
        return 1
    }
    return 0
}

$exitCode = Export-MalformedPathEntries
exit $exitCode
