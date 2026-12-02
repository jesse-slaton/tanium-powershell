#Requires -Version 5.1

<#
.SYNOPSIS
    Outputs the shadow storage maximum size of the system drive as a percentage and in GB.

.DESCRIPTION
    Kept at this path and name for the deployment package that runs it. Reads the Win32_Volume
    for the system drive ($env:SystemDrive) and the Win32_ShadowStorage association whose volume is
    that drive, and writes one two-column pipe-delimited row:

        <MaxSpacePercent>|<MaxSpaceGB>

    MaxSpacePercent is the maximum shadow storage space as a percentage of the volume capacity and
    MaxSpaceGB is the same space in GB; both are rounded to two decimals. Read-only.

    When the size cannot be determined (the CIM query fails, or no shadow storage association
    matches the system volume), it writes one row with the same two columns and exits 0:

        Error|Could not determine the Shadow Storage MaxSpace

    When the script itself cannot run (the SystemDrive environment variable is empty, or the CIM
    commands it needs are not available), it writes that same error row and exits 1. Nothing else
    is written to the success stream. The exception detail of a failure goes to the verbose
    stream only (-Verbose).

    Win32_ShadowStorage cannot be read from 32-bit PowerShell on 64-bit Windows ("Initialization
    failure"). From such a process the query asks WMI for the 64-bit provider through CIM session
    options, so the script answers from either bitness without relaunching powershell.exe.

    Windows-only: it reads the Win32_Volume and Win32_ShadowStorage CIM classes, so it does not
    run on Linux or macOS.

.EXAMPLE
    .\GetSystemDriveShadowStorageMaxSize-Package.ps1

    10|47.62

.EXAMPLE
    .\GetSystemDriveShadowStorageMaxSize-Package.ps1 -Verbose

    Writes the same row and, when the size cannot be determined, the reason on the verbose stream.

.NOTES
    Windows only. Normally needs administrator rights to read Win32_ShadowStorage. Runs on Windows
    PowerShell 5.1 and PowerShell 7, from a 32-bit or a 64-bit process.

    Written as a deployment package that an existing package runs by this file name. It is
    read-only and changes nothing, so R-23 (SupportsShouldProcess) does not apply, and as a
    package it is not bound by R-18.

    Output and exit codes: one row on the success stream, always. Exit 0 for a result or a handled
    lookup failure, exit 1 only when the script cannot run. R-22: reading twice gives the same row.

    Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/FileSystem/GetSystemDriveShadowStorageMaxSize-Package.ps1, Modules/StorageHealth/Public/Get-ShadowStorageMaxSize.ps1, Modules/StorageHealth/Private/ShadowCim.ps1.
    Inlined Get-ShadowStorageMaxSize, Get-ShadowCimInstance, Invoke-Wow64CimQuery and
    Test-Wow64Process with the StorageHealth module import removed. This copy is frozen at the
    pinned SHA and does not track later fixes made in powershell-utilities.
    Declared differences from the pinned source: the inlined function bodies are unchanged and
    only their help is shortened. A handled lookup failure writes the row
    'Error|Could not determine the Shadow Storage MaxSpace' to the success stream where the
    source wrote that text to the error stream, and the exception detail goes to the verbose
    stream. A script that cannot run (empty SystemDrive, or the CIM commands unavailable) writes
    the same row and exits 1, where the source threw from the missing module import or the
    function. The module import block is gone. The script body is one call plus the output and
    the exit, with the logic in Get-ShadowStorageMaxSizeResult. The script declares
    [CmdletBinding()] so -Verbose reaches that function, and sets strict mode 3.0.
    [CmdletBinding()] also makes the script reject unexpected arguments (exit 1, no row), where the
    source ignored them; the Tanium package passes none. The row is built by string
    interpolation, which is culture-invariant in PowerShell, as in the source, so an endpoint with a
    comma-decimal culture still writes 6.67|19.05. An unlimited shadow storage maximum (UINT64 max)
    prints as a very large number, as in the source.
#>

[CmdletBinding()]
param()

Set-StrictMode -Version 3.0

function Test-Wow64Process {
    <#
    .SYNOPSIS
        Returns $true when PowerShell runs as a 32-bit process on 64-bit Windows.

    .DESCRIPTION
        Compares the operating system and process bitness. A 32-bit process on 64-bit Windows
        runs under WOW64.

    .EXAMPLE
        Test-Wow64Process

        Returns $true in the 32-bit Windows PowerShell on 64-bit Windows, and $false in 64-bit
        PowerShell.

    .NOTES
        Runs on Windows PowerShell 5.1 and PowerShell 7.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    [Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess
}

function Invoke-Wow64CimQuery {
    <#
    .SYNOPSIS
        Queries a root/cimv2 class through its 64-bit WMI provider from a 32-bit process.

    .DESCRIPTION
        Runs SELECT * FROM <ClassName> with the __ProviderArchitecture=64 and
        __RequiredArchitecture WMI context options, so WMI loads the 64-bit provider even
        though the caller is 32-bit. The Volume Shadow Copy provider needs this: queried from
        a WOW64 process without it, Win32_ShadowStorage fails with "Initialization failure".

    .PARAMETER ClassName
        The root/cimv2 class to query.

    .EXAMPLE
        Invoke-Wow64CimQuery -ClassName Win32_ShadowStorage

        Returns every shadow storage association, from 32-bit PowerShell on 64-bit Windows.

    .NOTES
        Windows only. Runs on Windows PowerShell 5.1 and PowerShell 7.
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Management.Infrastructure.CimInstance])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClassName
    )

    $options = New-Object -TypeName Microsoft.Management.Infrastructure.Options.CimOperationOptions
    $options.SetCustomOption('__ProviderArchitecture', 64, $false)
    $options.SetCustomOption('__RequiredArchitecture', $true, $false)
    $session = New-CimSession -ErrorAction Stop
    try {
        # Enumerate before the session is closed.
        @($session.QueryInstances('root/cimv2', 'WQL', "SELECT * FROM $ClassName", $options))
    }
    finally {
        # SilentlyContinue: a failure to close the session must not replace the query result or
        # the query error this function is reporting (R-06).
        Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue
    }
}

function Get-ShadowCimInstance {
    <#
    .SYNOPSIS
        Returns the instances of a Volume Shadow Copy CIM class, from either process bitness.

    .DESCRIPTION
        Queries Win32_ShadowCopy or Win32_ShadowStorage with Get-CimInstance. From 32-bit
        PowerShell on 64-bit Windows, where the shadow copy provider fails with
        "Initialization failure", it queries through the 64-bit provider instead
        (Invoke-Wow64CimQuery). A query error is a terminating error.

    .PARAMETER ClassName
        Win32_ShadowCopy or Win32_ShadowStorage.

    .EXAMPLE
        Get-ShadowCimInstance -ClassName Win32_ShadowStorage

        Returns every shadow storage association on the computer.

    .NOTES
        Windows only. Reading these classes normally requires administrator rights. Runs on
        Windows PowerShell 5.1 and PowerShell 7.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Win32_ShadowCopy', 'Win32_ShadowStorage')]
        [string]$ClassName
    )

    if (Test-Wow64Process) {
        Invoke-Wow64CimQuery -ClassName $ClassName -ErrorAction Stop
    }
    else {
        Get-CimInstance -ClassName $ClassName -ErrorAction Stop
    }
}

function Get-ShadowStorageMaxSize {
    <#
    .SYNOPSIS
        Returns the shadow storage maximum size of the system drive as a percentage and in GB.

    .DESCRIPTION
        Reads the Win32_Volume for the system drive ($env:SystemDrive) and the
        Win32_ShadowStorage association whose volume is that drive, and returns one object
        with Drive, MaxSpacePercent (MaxSpace as a percentage of the volume capacity) and
        MaxSpaceGB. Both numbers are rounded to two decimals. Read-only.

        A missing volume or shadow storage association, or a failed CIM query, is a
        terminating error.

    .EXAMPLE
        Get-ShadowStorageMaxSize

        Drive MaxSpacePercent MaxSpaceGB
        ----- --------------- ----------
        C:                 10      47.62

    .NOTES
        Windows only. Reading Win32_ShadowStorage normally requires administrator rights.
        Runs on Windows PowerShell 5.1 and PowerShell 7.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $drive = "$env:SystemDrive".TrimEnd('\')
    if (-not $drive) {
        throw 'The SystemDrive environment variable is not set.'
    }

    $volume = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='$drive'" -ErrorAction Stop | Select-Object -First 1
    if (-not $volume -or "$($volume.DeviceID)" -notmatch '\{([0-9A-Fa-f-]+)\}') {
        throw "Could not determine the shadow storage maximum size: no volume found for $drive."
    }
    $volumeGuid = $Matches[1]

    $storage = @(Get-ShadowCimInstance -ClassName Win32_ShadowStorage |
            Where-Object { "$($_.Volume.DeviceID)" -match [regex]::Escape($volumeGuid) }) | Select-Object -First 1
    if (-not $storage -or -not $volume.Capacity) {
        throw "Could not determine the shadow storage maximum size: no shadow storage association for $drive."
    }

    [pscustomobject]@{
        Drive           = $drive
        MaxSpacePercent = [math]::Round($storage.MaxSpace / $volume.Capacity * 100, 2)
        MaxSpaceGB      = [math]::Round($storage.MaxSpace / 1GB, 2)
    }
}

function Test-ShadowCimCommandAvailable {
    <#
    .SYNOPSIS
        Returns whether the CIM commands the shadow storage read needs exist on this host.

    .DESCRIPTION
        Get-CimInstance is always needed. New-CimSession and Remove-CimSession are also needed
        from a 32-bit process on 64-bit Windows, which queries through a CIM session.

    .EXAMPLE
        Test-ShadowCimCommandAvailable

        Returns $true on a host with the CIM cmdlets.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $required = @('Get-CimInstance')
    if (Test-Wow64Process) {
        $required += 'New-CimSession', 'Remove-CimSession'
    }
    foreach ($name in $required) {
        # Ignore: a missing command is the answer this function returns, not an error (R-06).
        if (-not (Get-Command -Name $name -ErrorAction Ignore)) {
            Write-Verbose "The required command $name is not available."
            return $false
        }
    }
    return $true
}

function Get-ShadowStorageMaxSizeResult {
    <#
    .SYNOPSIS
        Reads the system drive shadow storage size and returns the output row and the exit code.

    .DESCRIPTION
        Returns one object with Row (the string the script writes) and ExitCode. A result is
        '<MaxSpacePercent>|<MaxSpaceGB>' with exit code 0. A failed query, or no association for
        the system volume, is 'Error|Could not determine the Shadow Storage MaxSpace' with exit
        code 0. An empty SystemDrive, or missing CIM commands, is the same error row with exit
        code 1. The exception detail goes to the verbose stream only.

    .EXAMPLE
        Get-ShadowStorageMaxSizeResult

        Row           ExitCode
        ---           --------
        10|47.62      0
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $errorRow = 'Error|Could not determine the Shadow Storage MaxSpace'

    if (-not "$env:SystemDrive".TrimEnd('\')) {
        Write-Verbose 'The SystemDrive environment variable is not set.'
        return [pscustomobject]@{ Row = $errorRow; ExitCode = 1 }
    }
    if (-not (Test-ShadowCimCommandAvailable)) {
        return [pscustomobject]@{ Row = $errorRow; ExitCode = 1 }
    }

    try {
        $size = Get-ShadowStorageMaxSize -ErrorAction Stop
        return [pscustomobject]@{ Row = "$($size.MaxSpacePercent)|$($size.MaxSpaceGB)"; ExitCode = 0 }
    }
    catch {
        Write-Verbose "Could not determine the shadow storage maximum size: $($_.Exception.Message)"
        return [pscustomobject]@{ Row = $errorRow; ExitCode = 0 }
    }
}

$result = Get-ShadowStorageMaxSizeResult
Write-Output $result.Row
exit $result.ExitCode
