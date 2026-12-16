#Requires -Version 5.1

<#
.SYNOPSIS
    Saves the Office release feed entries for the installed Office Click-to-Run build as CLIXML.

.DESCRIPTION
    Kept at this path and name for the deployment package that runs it. Reads the installed
    Office Click-to-Run build (VersionToReport) from the registry, looks it up in Microsoft's
    Office Click-to-Run release feed, and writes the matching feed entries to
    FilteredVersions.xml in the support folder with Export-Clixml. Each entry has the
    properties Version ([string]), Channel ([string]), Build ([version]), ReleaseDate
    ([datetime], the UTC date) and EndOfSupportDate ([datetime], the UTC date, or '' when the
    feed has none). Read the file back with Import-Clixml.

    The folder (R-24) is the first of: the -OutputPath parameter; the machine environment variable
    SUPPORT_PATH (read with [Environment]::GetEnvironmentVariable(name, 'Machine'), because the
    Tanium client service keeps the environment it started with); the user's TEMP folder, or the
    machine TEMP folder when the script runs as SYSTEM. A missing folder is created after
    ShouldProcess. The file is never written to the current directory by default. Earlier
    versions wrote to the current directory; pass -OutputPath with the folder the deployment
    package collects from to keep a fixed location.

    The file is written to a temporary file in the same directory and then moved over
    FilteredVersions.xml, so the earlier file is replaced only after a complete export succeeds. When no feed entry matches the installed build
    (the feed lists a rolling window of recent builds, so an older build matches nothing), the
    file is written with no entries and the script exits 0. Writes nothing to the success stream.

    When the installed build cannot be read (Office Click-to-Run is not installed, VersionToReport
    is not a version, or the registry read fails), the feed cannot be downloaded or is not in the
    expected shape, or the file cannot be written, the script writes one error to the error stream and exits 1. Nothing is
    downloaded when the registry read fails, and any existing FilteredVersions.xml is left
    untouched.

    With -WhatIf the script reads no registry value, makes no web request and writes no file.

    Windows only: it reads HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration.

.EXAMPLE
    .\GetOfficeVersion-Package.ps1

    Writes FilteredVersions.xml to SUPPORT_PATH, or to TEMP when it is not set, and exits 0.

.EXAMPLE
    .\GetOfficeVersion-Package.ps1 -OutputPath C:\ProgramData\Collect

    Writes C:\ProgramData\Collect\FilteredVersions.xml and exits 0.

.EXAMPLE
    .\GetOfficeVersion-Package.ps1 -WhatIf

    Reports that it would write FilteredVersions.xml and does nothing else.

.NOTES
    Windows only. Needs Office Click-to-Run installed, internet access over HTTPS to
    clients.config.office.net (Microsoft) with a 30 second timeout on the request,
    and write access to the output folder. Reads HKLM without administrator rights, from a
    32-bit or a 64-bit process (the 64-bit registry view). Runs on Windows PowerShell 5.1 and
    PowerShell 7.

    Written as a platform package that an existing deployment package runs by this file name. It
    changes state (it writes FilteredVersions.xml), so it declares SupportsShouldProcess (R-23).
    R-22: a rerun replaces the file and gives the same result for the same installed build and the
    same feed contents. R-24: it writes no log; its only output is FilteredVersions.xml in the
    folder above. Parameter: -OutputPath; variable: SUPPORT_PATH; artifact: FilteredVersions.xml.
    The folder lookup is inlined (Get-EnvironmentValue, Test-RunningAsSystem and
    Resolve-SupportFolder) so the package stays self-contained.

    Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/Office/GetOfficeVersion-Package.ps1, Modules/OfficeC2R/Public/Get-OfficeC2RVersion.ps1, Modules/OfficeC2R/Private/OfficeC2RRegistry.ps1.
    Inlined Get-OfficeC2RVersion (with its nested ConvertTo-OfficeC2RDate) and
    Get-OfficeC2RConfigurationValue with the OfficeC2R module import removed. This copy is frozen
    at the pinned SHA and does not track later fixes made in powershell-utilities.
    Declared differences from the pinned source: the inlined Get-OfficeC2RConfigurationValue body is
    unchanged and only its help is shortened. In Get-OfficeC2RVersion the registry read and its
    three error paths are unchanged, and the Invoke-WebRequest call passes -TimeoutSec 30 so a
    stalled connection ends the run (the source had no time limit). The feed itself changed
    (#174): the source read a third-party version list site whose host no longer resolves, and this
    copy reads Microsoft's Office Click-to-Run release feed instead, so the lookup, the output
    mapping and ConvertTo-OfficeC2RDate are rewritten for it (see the function help). The feed is
    a JSON array of channel groups, each with an officeVersions list; an entry matches when its
    legacyVersion equals the installed full build; the output keeps the five properties and their
    meaning, with the dates now the UTC calendar date. The feed lists a rolling window of recent
    builds, so an older build gives a valid empty result. A channelId with no known label gets the
    group's own channel code as its label. A response that is not valid JSON, has no groups, has a
    group without channelId or officeVersions, has an entry without legacyVersion, or has a
    matching entry with an unreadable buildVersion or date fails the run. Import-OfficeC2RModule, its
    call and the instructions to bundle the module folder or install the module are gone. The
    script declares [CmdletBinding(SupportsShouldProcess)] and the lookup and the write run only
    after ShouldProcess, so -WhatIf reads nothing and downloads nothing. The write goes to a
    per-run temporary file beside it (FilteredVersions.xml.<32 hex digits>.tmp, so overlapping runs
    in one directory do not share one) that then replaces FilteredVersions.xml with File.Replace (same
    volume, so the earlier file is not removed before the new one is in place, and it is kept if the
    replacement fails) or is moved with File.Move when there is none, where the
    source exported straight to it; the run removes only its own temporary file, on every exit; Export-Clixml has -ErrorAction Stop. Any failure writes one error and exits 1, where the
    source threw (a -File run then also exited 1). Export-Clixml takes -LiteralPath, where the
    source used -Path, so an output folder whose name contains [ or ] is not read as a wildcard
    pattern. The script body is one call plus the exit, with the logic in Invoke-OfficeVersionExport. The script
    sets strict mode 3.0, which the module did not set. A directory
    named FilteredVersions.xml, or -Confirm on a host that cannot
    prompt, also writes one error and exits 1 before the lookup. [CmdletBinding()] also makes the script reject unexpected arguments (exit
    1), where the source ignored them; the Tanium package passes none. The output folder (above)
    replaces the current directory; -OutputPath is optional, so a call without arguments still
    binds. No TLS setting is changed:
    the request uses the protocols the host enables by default.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$OutputPath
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
        Looks up the installed Office Click-to-Run build in Microsoft's Office release feed.

    .DESCRIPTION
        Reads VersionToReport from HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration
        (64-bit registry view), downloads Microsoft's Office Click-to-Run release feed from
        https://clients.config.office.net/releases/v1.0/OfficeReleases, and outputs one object
        per feed entry whose legacyVersion equals the installed version (the full build, such as
        16.0.17928.20114), in feed order. A build that is in two channel groups gives two
        objects. The objects have the properties:

        Version           [string]   the release version (releaseVersion), such as 2408.
        Channel           [string]   the display label for the group's channelId (see below).
        Build             [version]  the build number (buildVersion), such as 17928.20114.
        ReleaseDate       [datetime] the UTC calendar date of availabilityDate, at midnight.
        EndOfSupportDate  [datetime] the UTC calendar date of endOfSupportDate, at midnight, or
                          '' (an empty string) when the feed has no end of support date (a
                          missing, null or empty value, or the year-one placeholder date).

        The feed is a JSON array of channel groups. Each group has channelId, channel,
        alternateNames, latestVersion and officeVersions, and each officeVersions entry has
        legacyVersion, releaseVersion, buildVersion, availabilityDate, endOfSupportDate and
        cdnBaseUrl. A date with a UTC offset is converted to UTC before its calendar date is
        taken; a date with no offset is read as UTC. Both PowerShell editions give the same
        result.

        Channel labels: Current is Current Channel, CurrentPreview is Current Channel
        (Preview), MonthlyEnterprise is Monthly Enterprise Channel, SemiAnnual is Semi-Annual
        Enterprise Channel, SemiAnnualPreview is Semi-Annual Enterprise Channel (Preview),
        BetaChannel is Beta Channel, PerpetualVL2024 is Office LTSC 2024, PerpetualVL2021 is
        Office LTSC 2021 and PerpetualVL2019 is Office 2019. A channelId not in this list gets
        the group's own channel code as its label.

        The feed lists a rolling window of recent builds, not every build ever released. A
        build older than the window is valid input and gives an empty result, not an error.

        When the Configuration key does not exist or VersionToReport is not set, it writes
        a non-terminating error and downloads nothing. When the registry read itself fails
        (such as access denied), it writes that error, not a "not installed" one, and
        downloads nothing. A failed download, a response that is not valid JSON, a feed with no
        groups, a group without channelId or officeVersions, an entry without legacyVersion, or
        a matching entry whose buildVersion or dates cannot be read is a terminating error.
        Read-only on this computer.

    .EXAMPLE
        Get-OfficeC2RVersion

        Outputs the feed entries for the installed build, one per channel group that lists it.

    .NOTES
        Requires internet access to clients.config.office.net (Microsoft) and Office
        Click-to-Run installed. Windows only. Reads HKLM without administrator rights.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    function Get-OfficeC2RFeedValue {
        # Strict mode throws on a missing property; this returns $null instead.
        param($Object, [string]$Name)
        $property = $Object.PSObject.Properties[$Name]
        if ($null -eq $property) {
            return $null
        }
        $property.Value
    }

    function ConvertTo-OfficeC2RDate {
        # The UTC calendar date of a feed date. ConvertFrom-Json on PowerShell 7 already turns
        # ISO 8601 strings into [datetime] (Local when the text has an offset); Windows
        # PowerShell 5.1 leaves them as strings. Both give the same date here. Returns '' for
        # null, empty or the year-one placeholder; throws for text that is not a date.
        param($Value, [string]$Name)
        $utc = [datetime]::MinValue
        if ($null -eq $Value) {
            return ''
        }
        elseif ($Value -is [datetimeoffset]) {
            $utc = $Value.UtcDateTime
        }
        elseif ($Value -is [datetime]) {
            $utc = $Value
            if ($utc.Kind -ne [System.DateTimeKind]::Unspecified) {
                $utc = $utc.ToUniversalTime()
            }
        }
        else {
            $text = ([string]$Value).Trim()
            if ($text.Length -eq 0) {
                return ''
            }
            $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
            if (-not [datetime]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$utc)) {
                throw "The Office release feed has $Name '$text', which is not a date."
            }
        }
        if ($utc.Year -eq 1) {
            return ''
        }
        [datetime]::SpecifyKind($utc.Date, [System.DateTimeKind]::Utc)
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

    $channelLabels = @{
        Current = 'Current Channel'
        CurrentPreview = 'Current Channel (Preview)'
        MonthlyEnterprise = 'Monthly Enterprise Channel'
        SemiAnnual = 'Semi-Annual Enterprise Channel'
        SemiAnnualPreview = 'Semi-Annual Enterprise Channel (Preview)'
        BetaChannel = 'Beta Channel'
        PerpetualVL2024 = 'Office LTSC 2024'
        PerpetualVL2021 = 'Office LTSC 2021'
        PerpetualVL2019 = 'Office 2019'
    }

    $response = Invoke-WebRequest -Uri 'https://clients.config.office.net/releases/v1.0/OfficeReleases' -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    $body = [string]$response.Content
    try {
        $parsed = $body | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "The Office release feed is not valid JSON: $($_.Exception.Message)"
    }
    # The contract is a JSON array. Check the text after parsing succeeded, not the parsed object:
    # a one-group array and a single object are otherwise hard to tell apart once PowerShell has
    # unrolled them.
    if ($body.TrimStart() -notmatch '^\[') {
        throw 'The Office release feed is not a JSON array of channel groups.'
    }
    # Assign first, then wrap: Windows PowerShell 5.1's ConvertFrom-Json writes a top-level JSON
    # array as one object, so @() around the pipeline would give a single element that is the
    # array itself. @($parsed) enumerates it on both editions, and keeps one group a list.
    $groups = @($parsed)
    if ($groups.Count -eq 0) {
        throw 'The Office release feed has no channel groups.'
    }
    foreach ($group in $groups) {
        if ($null -eq $group -or [string]::IsNullOrEmpty([string](Get-OfficeC2RFeedValue -Object $group -Name 'channelId'))) {
            throw 'The Office release feed has a channel group without a channelId.'
        }
        # Inspect the property, not Get-OfficeC2RFeedValue: an empty array comes back as no
        # output from a function, which would look like a missing property. An empty group is
        # valid and is skipped; a non-array officeVersions breaks the contract.
        $versions = $group.PSObject.Properties['officeVersions']
        if ($null -eq $versions -or $null -eq $versions.Value) {
            throw "The Office release feed has the channel group '$($group.channelId)' without officeVersions."
        }
        if ($versions.Value -isnot [System.Collections.IList]) {
            throw "The Office release feed has the channel group '$($group.channelId)' with officeVersions that are not an array."
        }
        foreach ($entry in @($group.officeVersions)) {
            if ($null -eq $entry -or [string]::IsNullOrEmpty([string](Get-OfficeC2RFeedValue -Object $entry -Name 'legacyVersion'))) {
                throw "The Office release feed has an entry without legacyVersion in the channel group '$($group.channelId)'."
            }
        }
    }

    foreach ($group in $groups) {
        $channel = $channelLabels[[string]$group.channelId]
        if ($null -eq $channel) {
            $channel = [string](Get-OfficeC2RFeedValue -Object $group -Name 'channel')
            if ([string]::IsNullOrEmpty($channel)) {
                $channel = [string]$group.channelId
            }
        }
        foreach ($entry in @($group.officeVersions)) {
            if (([string]$entry.legacyVersion -as [version]) -ne $installed) {
                continue
            }
            $build = [string](Get-OfficeC2RFeedValue -Object $entry -Name 'buildVersion') -as [version]
            if ($null -eq $build) {
                throw "The Office release feed has buildVersion '$(Get-OfficeC2RFeedValue -Object $entry -Name 'buildVersion')' for build $($entry.legacyVersion), which is not a version."
            }
            $released = ConvertTo-OfficeC2RDate -Value (Get-OfficeC2RFeedValue -Object $entry -Name 'availabilityDate') -Name "availabilityDate for build $($entry.legacyVersion)"
            if ($released -isnot [datetime]) {
                throw "The Office release feed has no availabilityDate for build $($entry.legacyVersion)."
            }
            $releaseVersion = [string](Get-OfficeC2RFeedValue -Object $entry -Name 'releaseVersion')
            if ([string]::IsNullOrEmpty($releaseVersion)) {
                throw "The Office release feed has no releaseVersion for build $($entry.legacyVersion)."
            }
            [pscustomobject]@{
                Version = $releaseVersion
                Channel = $channel
                Build = $build
                ReleaseDate = $released
                EndOfSupportDate = ConvertTo-OfficeC2RDate -Value (Get-OfficeC2RFeedValue -Object $entry -Name 'endOfSupportDate') -Name "endOfSupportDate for build $($entry.legacyVersion)"
            }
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
        Looks up the installed Office build and writes FilteredVersions.xml to the support folder;
        returns the exit code.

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
    param(
        [string]$OutputPath
    )

    $path = $null
    $tempPath = $null
    try {
        try {
            $folder = $PSCmdlet.GetUnresolvedProviderPathFromPSPath((Resolve-SupportFolder -Path $OutputPath -VariableName 'SUPPORT_PATH'))
        }
        catch {
            Write-Error -Message "Could not choose the output folder: $($_.Exception.Message)" -ErrorAction Continue
            return 1
        }
        $path = [System.IO.Path]::Combine($folder, 'FilteredVersions.xml')
        # Each run writes its own temporary file beside the target (the move stays on one volume), so
        # overlapping runs in one directory never share or move each other's export.
        $tempPath = "$path.$([guid]::NewGuid().ToString('N')).tmp"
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

        # Create the folder only after ShouldProcess, and before the lookup so a folder that
        # cannot be created stops the run before anything is downloaded.
        try {
            $null = [System.IO.Directory]::CreateDirectory($folder)
        }
        catch {
            Write-Error -Message "Could not write ${path}: $($_.Exception.Message)" -ErrorAction Continue
            return 1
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
        # Removes only this run's own temporary file, on every path out. After a successful move
        # there is nothing to remove.
        if ($tempPath) {
            # SilentlyContinue: a leftover file that cannot be removed must not replace the error
            # being reported (R-06).
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false
        }
    }
}

exit (Invoke-OfficeVersionExport -OutputPath $OutputPath)
