#Requires -Version 5.1

<#
.SYNOPSIS
    Reports malformed entries in the PATH environment variable, one pipe-delimited row each.

.DESCRIPTION
    Splits the current process PATH (the merged Machine and User PATH) on semicolons
    outside double quotes (on every semicolon when the quotes are unbalanced) and checks
    each entry for:
    - Unbalanced double quotes
    - A semicolon after a drive root that splits one entry in two: a bare drive root
      followed by a relative entry, such as C:\;Program Files\Foo, reported as one entry
      when the joined path (C:\Program Files\Foo) is an existing directory and holds no
      %VAR% reference (see NOTES)
    - An empty or blank entry
    - A duplicate of an earlier entry (case-insensitive)
    - A directory that does not exist (a bare drive root such as C:\ is never reported)
    - A quoted entry holding semicolons that is not a directory (stray quotes around entries)
    - A %VAR% reference that this process can expand but Windows did not: the process
      PATH is already expanded, so it came from a REG_SZ PATH, where Windows does not
      expand %VAR%. Reported with SuggestedEntry the entry unchanged, since the fix is
      to make that PATH REG_EXPAND_SZ, even when a folder with the literal %VAR% name
      exists (it is never checked for existence). An entry whose variable is not set
      is checked as written, like any other

    Writes one row per malformed entry, in the order found:

        <Entry>|<Issue>|<SuggestedEntry>

    Writes nothing when PATH has no malformed entries. When PATH cannot be analyzed (for
    example it is empty), writes the single row

        PATH could not be analyzed|Sensor error|<message>

    and still exits 0, so the sensor always returns a documented row and Tanium's column
    parsing keeps working; the process exits non-zero only when the sensor itself cannot
    run. Carriage return, line feed and pipe runs inside a field value are replaced with
    one space, so a row always has exactly three columns. Read-only: reads PATH and
    directory existence, changes nothing.

    Windows-only: Tanium runs PowerShell sensors on Windows, and this reports the Windows
    PATH. Runs in-process on Windows PowerShell 5.1 and PowerShell 7.

    Runtime: each PATH entry is checked with [System.IO.Directory]::Exists, which has no
    timeout. On the Windows 11 validation VM a local PATH of five entries took about
    40 ms in total, while one unreachable UNC entry took about 21 s and three took about
    42 s. A PATH holding an unreachable network entry can therefore exceed the 1000 ms
    sensor budget (rule R-18) until that entry is removed or rule R-30 work moves the check
    into a package. The entry is still checked; no network entry is skipped, because
    skipping changes which findings are reported.

.EXAMPLE
    .\Get-MalformedPathEntries-Sensor.ps1

    C:\;Program Files\Foo|Incorrect semicolon after drive letter, suggest joining|C:\Program Files\Foo

    Example shape only; the rows depend on the computer's PATH.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows only. No admin rights needed.
    Published as an endpoint sensor with three columns: Entry, Issue, SuggestedEntry.
    Imported from jesse-slaton/powershell-utilities at
    759837f06d42a6d10c38da2dfbaf247572b1e033, from
    Scripts/System/Get-MalformedPathEntries-Sensor.ps1,
    Modules/PathRepair/Public/Get-MalformedPathEntry.ps1 and
    Modules/PathRepair/Private/PathHelpers.ps1.
#>
[CmdletBinding()]
param ()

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

# An empty PATH is reported as an error with no entries, which would also read as healthy.
try {
    $entries = @(Get-MalformedPathEntry -ErrorAction Stop)
} catch {
    'PATH could not be analyzed|Sensor error|{0}' -f ($_.Exception.Message -replace '[\r\n|]+', ' ')
    exit 0
}
$entries | ForEach-Object {
    Format-PathSensorRow -Entry $_.Entry -Issue $_.Issue -SuggestedEntry $_.SuggestedEntry
}
exit 0
