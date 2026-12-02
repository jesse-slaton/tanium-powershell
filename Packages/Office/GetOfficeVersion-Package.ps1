#Requires -Version 5.1

<#
.SYNOPSIS
    Saves the online version list entries for the installed Office Click-to-Run build as CLIXML.

.DESCRIPTION
    Kept at this path and name for the deployment package that runs it. Reads the installed
    Office Click-to-Run build (VersionToReport) from the registry, looks it up in the online
    Office version list, and writes the matching list entries to FilteredVersions.xml in the
    current directory with Export-Clixml. Each entry has the properties Version, Channel,
    Build ([version]), ReleaseDate and EndOfSupportDate. Read the file back with
    Import-Clixml -Path .\FilteredVersions.xml.

    The file is written to a temporary file in the same directory and then moved over
    FilteredVersions.xml, so the earlier file is replaced only after a complete export succeeds. When no list entry matches the installed build, the file is written with no
    entries and the script exits 0. Writes nothing to the success stream.

    When the installed build cannot be read (Office Click-to-Run is not installed, VersionToReport
    is not a version, or the registry read fails), the list cannot be downloaded, or the file
    cannot be written, the script writes one error to the error stream and exits 1. Nothing is
    downloaded when the registry read fails, and any existing FilteredVersions.xml is left
    untouched.

    With -WhatIf the script reads no registry value, makes no web request and writes no file.

    Windows only: it reads HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration.

.EXAMPLE
    .\GetOfficeVersion-Package.ps1

    Writes FilteredVersions.xml to the current directory and exits 0.

.EXAMPLE
    .\GetOfficeVersion-Package.ps1 -WhatIf

    Reports that it would write FilteredVersions.xml and does nothing else.

.NOTES
    Windows only. Needs Office Click-to-Run installed, internet access over HTTPS to
    functions.office365versions.com (a third-party site) with a 30 second timeout on the request,
    and write access to the current directory. Reads HKLM without administrator rights, from a
    32-bit or a 64-bit process (the 64-bit registry view). Runs on Windows PowerShell 5.1 and
    PowerShell 7.

    Written as a platform package that an existing deployment package runs by this file name. It
    changes state (it writes FilteredVersions.xml), so it declares SupportsShouldProcess (R-23).
    R-22: a rerun replaces the file and gives the same result for the same installed build and the
    same online list. R-24: it writes no log; its only output is the file it is documented to
    write in the current directory.

    Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/Office/GetOfficeVersion-Package.ps1, Modules/OfficeC2R/Public/Get-OfficeC2RVersion.ps1, Modules/OfficeC2R/Private/OfficeC2RRegistry.ps1.
    Inlined Get-OfficeC2RVersion (with its nested ConvertTo-OfficeC2RDate) and
    Get-OfficeC2RConfigurationValue with the OfficeC2R module import removed. This copy is frozen
    at the pinned SHA and does not track later fixes made in powershell-utilities.
    Declared differences from the pinned source: the inlined function bodies are unchanged, only
    their help is shortened, except that the Invoke-WebRequest call now passes -TimeoutSec 30 so a
    stalled connection ends the run (the source had no time limit). Import-OfficeC2RModule, its
    call and the instructions to bundle the module folder or install the module are gone. The
    script declares [CmdletBinding(SupportsShouldProcess)] and the lookup and the write run only
    after ShouldProcess, so -WhatIf reads nothing and downloads nothing. The write goes to a
    per-run temporary file beside it (FilteredVersions.xml.<32 hex digits>.tmp, so overlapping runs
    in one directory do not share one) that then replaces FilteredVersions.xml with File.Replace (same
    volume, so the earlier file is not removed before the new one is in place, and it is kept if the
    replacement fails) or is moved with File.Move when there is none, where the
    source exported straight to it; the run removes only its own temporary file, on every exit; Export-Clixml has -ErrorAction Stop. Any failure writes one error and exits 1, where the
    source threw (a -File run then also exited 1). Export-Clixml takes -LiteralPath, where the
    source used -Path, so a current directory whose name contains [ or ] is not read as a wildcard
    pattern. The script body is one call plus the exit, with the logic in Invoke-OfficeVersionExport. The script
    sets strict mode 3.0, which the module did not set: a list whose data is missing or null, or an
    entry missing a property the lookup reads (fullBuild, endOfSupportDate and so on), now fails
    the run (exit 1, one error, no file) where the source wrote fewer records or none. A directory
    named FilteredVersions.xml, or -Confirm on a host that cannot
    prompt, also writes one error and exits 1 before the lookup. [CmdletBinding()] also makes the script reject unexpected arguments (exit
    1), where the source ignored them; the Tanium package passes none. No TLS setting is changed:
    the request uses the protocols the host enables by default.

    Known issue: on 2026-12-01 the feed host functions.office365versions.com no longer resolved
    in DNS, so the lookup fails and the package exits 1 without writing the file. The source has
    the same dependency. Replacing the feed is tracked in tanium-powershell #174.
#>

[CmdletBinding(SupportsShouldProcess)]
param()

Set-StrictMode -Version 3.0

function Get-OfficeC2RConfigurationValue {
    <#
    .SYNOPSIS
        Reads values from the Office Click-to-Run Configuration registry key.

    .DESCRIPTION
        Opens HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration in the 64-bit
        registry view and returns a hashtable with one entry per requested value name; a
        value that is not set is $null in the hashtable. Returns $null when the key does
        not exist (Office Click-to-Run is not installed). Any other failure, such as access
        to the key being denied, is a terminating error, so a caller can catch it instead of
        mistaking it for a missing key. Read-only.

    .PARAMETER Name
        One or more value names to read, such as CDNBaseUrl, Platform or VersionToReport.

    .EXAMPLE
        Get-OfficeC2RConfigurationValue -Name Platform, VersionToReport

    .NOTES
        Windows only. Reads HKLM without administrator rights.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [string[]]$Name
    )

    # A .NET exception (such as a SecurityException from OpenSubKey) is only
    # statement-terminating by default: the caller would carry on with $null and report
    # a missing key. Stop makes it terminating so it reaches the caller's catch.
    $ErrorActionPreference = 'Stop'
    $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $baseKey.OpenSubKey('SOFTWARE\Microsoft\Office\ClickToRun\Configuration')
        if ($null -eq $key) {
            return $null
        }
        try {
            $values = @{}
            foreach ($valueName in $Name) {
                $values[$valueName] = $key.GetValue($valueName)
            }
            $values
        }
        finally {
            $key.Close()
        }
    }
    finally {
        $baseKey.Close()
    }
}

function Get-OfficeC2RVersion {
    <#
    .SYNOPSIS
        Looks up the installed Office Click-to-Run build in an online version list.

    .DESCRIPTION
        Reads VersionToReport from HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration
        (64-bit registry view), downloads the full Office version list as JSON from
        https://functions.office365versions.com/api/getjson?name=all, and outputs one object
        per list entry whose fullBuild equals the installed version, with the properties
        Version, Channel, Build ([version]), ReleaseDate and EndOfSupportDate. The two dates
        are [datetime] when the list holds a date in either the 'yyyy MMM dd' form or a
        standard form (such as ISO 8601), whichever PowerShell edition runs it; any other
        text (such as an empty or "N/A" end of support) is output unchanged. Outputs nothing
        when no entry matches.

        When the Configuration key does not exist or VersionToReport is not set, it writes
        a non-terminating error and downloads nothing. When the registry read itself fails
        (such as access denied), it writes that error, not a "not installed" one, and
        downloads nothing. A failed download is a terminating
        error. Read-only on this computer.

    .EXAMPLE
        Get-OfficeC2RVersion

        Outputs the version list entries for the installed build, one per channel.

    .NOTES
        Requires internet access to functions.office365versions.com (a third-party site)
        and Office Click-to-Run installed. Windows only. Reads HKLM without administrator
        rights.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    function ConvertTo-OfficeC2RDate {
        # ConvertFrom-Json on PowerShell 7 already turns ISO 8601 strings into [datetime];
        # Windows PowerShell 5.1 leaves them as strings. Normalize both to [datetime].
        param($Value)
        if ($null -eq $Value -or $Value -is [datetime]) {
            return $Value
        }
        $text = [string]$Value
        $invariant = [System.Globalization.CultureInfo]::InvariantCulture
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParseExact($text, 'yyyy MMM dd', $invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            return $parsed
        }
        if ([datetime]::TryParse($text, $invariant, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
            return $parsed
        }
        $text
    }

    try {
        $config = Get-OfficeC2RConfigurationValue -Name 'VersionToReport' -ErrorAction Stop
    }
    catch {
        $PSCmdlet.WriteError($_)
        return
    }
    if ($null -eq $config) {
        Write-Error -Message 'Office Click-to-Run configuration is not found. Office may not be installed.' -Category ObjectNotFound
        return
    }
    $installed = [string]$config['VersionToReport'] -as [version]
    if ($null -eq $installed) {
        Write-Error -Message "The VersionToReport value is not set or is not a version: '$($config['VersionToReport'])'." -Category InvalidData
        return
    }

    $response = Invoke-WebRequest -Uri 'https://functions.office365versions.com/api/getjson?name=all' -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    foreach ($entry in @(($response.Content | ConvertFrom-Json).data)) {
        if (([string]$entry.fullBuild -as [version]) -ne $installed) {
            continue
        }
        [pscustomobject]@{
            Version          = $entry.version
            Channel          = $entry.channel
            Build            = [string]$entry.build -as [version]
            ReleaseDate      = ConvertTo-OfficeC2RDate -Value $entry.releaseDate
            EndOfSupportDate = ConvertTo-OfficeC2RDate -Value $entry.endOfSupportDate
        }
    }
}

function Move-OfficeVersionFile {
    <#
    .SYNOPSIS
        Moves or replaces the temp file into the target path.

    .DESCRIPTION
        Replaces the existing file with the temp file, or moves the temp file into place when
        there is no existing file. Kept in its own function so tests can mock the final
        replace/move.

    .PARAMETER Source
        The temp file path.

    .PARAMETER Destination
        The target path.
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

function Invoke-OfficeVersionExport {
    <#
    .SYNOPSIS
        Looks up the installed Office build and writes FilteredVersions.xml; returns the exit code.

    .DESCRIPTION
        Returns 0 when the file was written (or under -WhatIf, when nothing is done) and 1 when
        the lookup or the write failed, after writing one error. The lookup and the write run
        only after ShouldProcess. The file is exported to a per-run temporary file beside it and then
        put in place of FilteredVersions.xml (File.Replace, or File.Move when there is none), so a
        failure leaves no partial file and keeps any earlier file.

    .EXAMPLE
        Invoke-OfficeVersionExport -WhatIf

        Reports the file it would write and returns 0.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param()

    $path = Join-Path (Get-Location).ProviderPath 'FilteredVersions.xml'
    # Each run writes its own temporary file beside the target (the move stays on one volume), so
    # overlapping runs in one directory never share or move each other's export.
    $tempPath = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        # A host that cannot prompt (-NonInteractive) throws from ShouldProcess when -Confirm is
        # used. That exception is only statement-terminating, so without the catch the run would
        # carry on to the lookup. It becomes one error and exit 1 before anything is read or
        # downloaded.
        try {
            $proceed = $PSCmdlet.ShouldProcess($path, 'Look up the installed Office build online and write the matching versions as CLIXML')
        }
        catch {
            Write-Error -Message "Could not confirm writing ${path}: $($_.Exception.Message)" -ErrorAction Continue
            return 1
        }
        if (-not $proceed) {
            return 0
        }

        # A directory in the way fails the move, and removing a non-empty one would prompt, so
        # stop before the lookup.
        if (Test-Path -LiteralPath $path -PathType Container) {
            Write-Error -Message "Could not write ${path}: '$path' is a directory." -ErrorAction Continue
            return 1
        }

        try {
            $records = @(Get-OfficeC2RVersion -ErrorAction Stop)
        }
        catch {
            Write-Error -Message "Could not look up the installed Office build: $($_.Exception.Message)" -ErrorAction Continue
            return 1
        }

        # -WhatIf:$false -Confirm:$false: the one confirmation was ShouldProcess above; the
        # temporary file is part of that write, so it must not prompt or report a second time.
        # The move uses .NET calls, which never prompt.
        try {
            $records | Export-Clixml -LiteralPath $tempPath -ErrorAction Stop -WhatIf:$false -Confirm:$false
            Move-OfficeVersionFile -Source $tempPath -Destination $path -ErrorAction Stop
        }
        catch {
            Write-Error -Message "Could not write ${path}: $($_.Exception.Message)" -ErrorAction Continue
            return 1
        }
        return 0
    }
    finally {
        # Removes only this run's own temporary file, on every path out. SilentlyContinue: a
        # leftover file that cannot be removed must not replace the error being reported (R-06).
        # After a successful move there is nothing to remove.
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false
    }
}

exit (Invoke-OfficeVersionExport)
