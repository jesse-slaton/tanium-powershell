function Get-SupportLogFolderBlock {
    <#
    .SYNOPSIS
        Returns the script text that picks the log folder at run time, for the generated scripts.

    .DESCRIPTION
        STANDARDS.md R-24: the machine SUPPORT_LOGS_PATH when it holds a non-blank value, else
        the user's TEMP (the machine TEMP when the script runs as SYSTEM). The machine scope is
        read directly because the Tanium client service keeps the environment it started with.
        The text is a literal, so nothing in it expands here; it expands in the generated script
        when that script runs. It is Windows PowerShell 5.1 compatible and self-contained. A
        folder that cannot be created falls back to TEMP with a warning, so a bad
        SUPPORT_LOGS_PATH never stops an install or removal.

    .OUTPUTS
        String of PowerShell statements that leaves the folder in $LogFolder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    @'
# Log folder: the machine SUPPORT_LOGS_PATH, else the user's TEMP (the machine TEMP as SYSTEM)
function Get-EnvironmentValue {
    param([string]$Name, [string]$Target)
    [Environment]::GetEnvironmentVariable($Name, $Target)
}

function Test-RunningAsSystem {
    [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
}

function Resolve-SupportFolder {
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

function Get-LogFolder {
    # A log folder that cannot be created must not stop the install or removal: warn and
    # log to TEMP instead, as these scripts did before SUPPORT_LOGS_PATH was honored.
    $folder = Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH'
    try {
        $null = [System.IO.Directory]::CreateDirectory($folder)
        return $folder
    }
    catch {
        $target = if (Test-RunningAsSystem) { 'Machine' } else { 'Process' }
        $fallback = Get-EnvironmentValue -Name 'TEMP' -Target $target
        Write-Warning "Could not create the log folder ${folder}: $($_.Exception.Message) Logging to $fallback instead."
        return $fallback
    }
}

$LogFolder = Get-LogFolder
'@
}
