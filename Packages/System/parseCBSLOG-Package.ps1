#Requires -Version 5.1

<#
.SYNOPSIS
    Parses CBS.log for SFC repair and corruption lines and exports them to parsedcbs.csv.

.DESCRIPTION
    Reads C:\Windows\Logs\CBS\CBS.log, keeps the [SR] lines that report Repairing, Corrupted,
    Cannot Repair or Repaired, and writes DateTime, LogLevel, Source and ResultString columns to
    parsedcbs.csv, overwriting any earlier file. When no line matches, the file holds one
    'No SFC Repairs or Corruption Found' row. The line 'Repairing 0 components', which every SFC
    scan logs on a healthy machine, is not counted as a repair.

    The folder for parsedcbs.csv (R-24) is the first of: the -OutputPath parameter; the machine
    environment variable SUPPORT_LOGS_PATH (read with [Environment]::GetEnvironmentVariable(name,
    'Machine'), because the Tanium client service keeps the environment it started with); the
    user's TEMP folder, or the machine TEMP folder when the script runs as SYSTEM. A missing
    folder is created. The script never writes to the current directory. Earlier versions wrote
    to C:\support\logs; pass -OutputPath C:\support\logs to keep that location.

.PARAMETER OutputPath
    The folder that receives parsedcbs.csv. Default: SUPPORT_LOGS_PATH, else TEMP.

.EXAMPLE
    .\parseCBSLOG-Package.ps1

    Writes parsedcbs.csv to SUPPORT_LOGS_PATH, or to TEMP when it is not set.

.EXAMPLE
    .\parseCBSLOG-Package.ps1 -OutputPath C:\support\logs -WhatIf

    Reports that it would write C:\support\logs\parsedcbs.csv and writes nothing.

.NOTES
    Windows only. Needs read access to CBS.log. Supports -WhatIf and -Confirm (R-23). Compatible
    with Windows PowerShell 5.1. The folder lookup is inlined so the package stays self-contained.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$OutputPath
)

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

function Invoke-CbsLogParse {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$OutputPath,
        [string]$CbsLogPath = 'C:\Windows\Logs\CBS\CBS.log'
    )

    # Every SFC scan logs "Repairing 0 components", even on a healthy machine, so it is not a repair.
    $linePattern = "\[SR\].*(Repairing(?! 0 components)|Corrupted|Cannot Repair|Repaired)"
    $parsingPattern = "^([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]|[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]), (\w+)\s+(\w+)\s+(.*)"

    $outputDirectory = $PSCmdlet.GetUnresolvedProviderPathFromPSPath((Resolve-SupportFolder -Path $OutputPath -VariableName 'SUPPORT_LOGS_PATH'))
    $outputFilePath = [System.IO.Path]::Combine($outputDirectory, 'parsedcbs.csv')

    $matchingLines = Get-Content -LiteralPath $CbsLogPath | Where-Object { $_ -match $linePattern }

    $results = @()
    $matchingLines | ForEach-Object {
        if ($_ -match $parsingPattern) {
            $dateTime = Get-Date -Date $Matches[1]
            $results += [PSCustomObject]@{
                DateTime = $dateTime.ToString("ddd, dd MMM yyyy HH:mm:ss zzz")
                LogLevel = $Matches[2]
                Source = $Matches[3]
                ResultString = $Matches[4]
            }
        }
    }

    if ($results.Count -eq 0) {
        $results += [PSCustomObject]@{
            DateTime = (Get-Date).ToString("ddd, dd MMM yyyy HH:mm:ss zzz")
            LogLevel = 'Information'
            Source = 'Tanium Package'
            ResultString = 'No SFC Repairs or Corruption Found'
        }
    }

    try {
        $confirmed = $PSCmdlet.ShouldProcess($outputFilePath, 'Write the parsed CBS results as CSV')
    }
    catch {
        # A non-interactive -Confirm throws. End the run with a nonzero exit so automation
        # never reports success without the CSV.
        throw "Could not confirm writing ${outputFilePath}: $($_.Exception.Message)"
    }
    if ($confirmed) {
        $null = [System.IO.Directory]::CreateDirectory($outputDirectory)
        $results | Export-Csv -LiteralPath $outputFilePath -NoTypeInformation -Force -WhatIf:$false -Confirm:$false
    }
}

Invoke-CbsLogParse -OutputPath $OutputPath
