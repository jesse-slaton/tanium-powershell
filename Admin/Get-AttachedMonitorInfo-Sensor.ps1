#Requires -Version 5.1

<#
.SYNOPSIS
    Reports the monitors attached to one or more computers, from the EDID data in WMI.

.DESCRIPTION
    For each computer, reads the WmiMonitorID, WmiMonitorBasicDisplayParams,
    WmiMonitorConnectionParams and WmiMonitorListedSupportedSourceModes classes in the
    root\WMI namespace, and reports each monitor's manufacturer, model, serial number,
    week and year of manufacture, connection type, diagonal size in inches, and maximum
    resolution. Three-letter EDID manufacturer codes are translated with a built-in
    table; if a CSV is named with -ManufacturerCsvPath (or -VendorName) and exists, its
    entries are added to (and override) the built-in table.

    Two output formats:
    - Object (default): one object per monitor. A Computer property is added when more
      than one computer is passed to -ComputerName, or when the names are piped in.
    - Delimited: one pipe-delimited line per monitor, written to the success stream, the
      row shape to start from when adapting this script into a sensor:
      Manufacturer|Model|SerialNumber|Week|Year|Connection|Size|MaxResolution|InstanceName

    This is a Windows-only reference script for administrators to run directly or to
    adapt. It is not a Tanium endpoint sensor and sets no exit code: a deployed sensor
    must be a self-contained inline adaptation of this script, because Tanium sensors
    cannot dot-source files.

.PARAMETER ComputerName
    Computers to query. Defaults to the local computer.

.PARAMETER OutputFormat
    Object (default) returns objects. Delimited writes one pipe-delimited line per
    monitor.

.PARAMETER ManufacturerCsvPath
    Optional CSV of EDID manufacturer codes with '#Fields:ID' and 'Manufacturer'
    columns. Used only when the file exists. When neither this nor -VendorName is passed, no
    CSV is read and only the built-in table is used. When only -VendorName is passed, the
    path is C:\<VendorName>\Dictionaries\edid_manufacturers.csv.

.PARAMETER VendorName
    Optional folder name, under the root of the C drive, for the manufacturer dictionary. No
    default; ignored when -ManufacturerCsvPath is passed.

.EXAMPLE
    .\Get-AttachedMonitorInfo-Sensor.ps1

    Manufacturer  : HP
    Model         : HP E243i
    SerialNumber  : CNK7290KPM
    Week          : 29
    Year          : 2017
    Connection    : Displayport
    Size          : 24
    MaxResolution : 1920x1200

.EXAMPLE
    .\Get-AttachedMonitorInfo-Sensor.ps1 -OutputFormat Delimited

    HP|HP E243i|CNK7290KPM|29|2017|Displayport|24|1920x1200|DISPLAY\HPN3401\5&2d0c1b1&0&UID4352_0

.EXAMPLE
    .\Get-AttachedMonitorInfo-Sensor.ps1 -ComputerName PC01, PC02

    Returns one object per monitor on each computer, with a Computer property.

.NOTES
    Requires Windows and the root\WMI monitor classes (present on Windows 7 and later).
    Uses the CIM cmdlets; runs on Windows PowerShell 5.1 and PowerShell 7. The local
    computer is queried without -ComputerName, so it needs no WinRM. A remote computer
    is queried with Get-CimInstance -ComputerName, which uses WinRM (WS-Management), so
    WinRM must be enabled on it and reachable.

    A remote query needs an account that WinRM and WMI accept on the remote
    computer (by default, an administrator on that computer).

    The blank line after #Requires is required: without it PowerShell does not
    recognize this block as the script's help.

    Computer names can be passed with -ComputerName or piped in; every name is
    queried. When a computer cannot be queried (unreachable, access denied, or another
    WMI failure), the script writes a non-terminating error naming that computer and
    goes on with the next one. A computer where WMI reports the monitor classes as not
    supported (a NotSupported error, common on virtual machines and servers with no
    display) has no monitors: it produces no output and no error, only a -Verbose
    note. A monitor whose size, connection or
    resolution class cannot be read is still reported, with those fields empty.
    With -Verbose, the PowerShell version is written once per computer.

    Every Get-CimInstance call passes -OperationTimeoutSec, which bounds the WMI
    operation itself but not the WinRM connection setup to a remote computer.

    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/Network/Get-AttachedMonitorInfo-Sensor.ps1.
#>

# Set-StrictMode is omitted on purpose: -Version 3.0 makes the dot-notation fallback lookups
# below ($ManufacturerHash.$Mon_Manufacturer and $InputTypeHash.$OutputType) and the $null CIM
# results for a monitor whose size, connection or resolution class cannot be read throw, which
# breaks the documented fallbacks.

[CmdletBinding()]
param (
    [Parameter(ValueFromPipeline = $True, ValueFromPipelineByPropertyName = $True)]
    [Alias('Name', 'DNSHostName')]
    [String[]]$ComputerName = $env:ComputerName,

    [ValidateSet('Object', 'Delimited')]
    [string]$OutputFormat = 'Object',

    [string]$VendorName,

    [string]$ManufacturerCsvPath
)

begin {
    function Get-MonitorInfo {
        <#
        .SYNOPSIS
            Reports the monitors attached to one computer, in the script's Object or Delimited format.
        #>
        [CmdletBinding()]
        param (
            [Alias('Computer')]
            [string]$ComputerName,

            [ValidateSet('Object', 'Delimited')]
            [string]$OutputFormat = 'Object',

            [hashtable]$ManufacturerHash = @{},

            #Adds a Computer property to each object.
            [switch]$IncludeComputer
        )

        Write-Verbose "Running PowerShell $($PSVersionTable.PSVersion)."

        #Bounds each WMI operation (not the WinRM connection setup to a remote computer).
        $OperationTimeoutSec = 30

        #List of friendly names for display input types.
        $InputTypeHash = @{
            "-2" = "Uninitialized";
            "-1" = "Other";
            "0" = "VGA";
            "1" = "SVideo";
            "2" = "Composite";
            "3" = "Component";
            "4" = "DVI";
            "5" = "HDMI";
            "6" = "Internal";
            "8" = "D-Jpn";
            "9" = "SDI";
            "10" = "Displayport";
            "11" = "Internal";
            "12" = "UDI";
            "13" = "Internal";
            "14" = "SDTV_Dongle";
            "15" = "Wireless";
            "2147483648" = "Internal";
        }

        #Query the local computer directly; pass -ComputerName (WinRM) only for a remote computer.
        $CimTarget = @{}
        if ($ComputerName -notin @($env:ComputerName, '.', 'localhost')) {
            $CimTarget.ComputerName = $ComputerName
        }

        #Grabs the Monitor objects from WMI
        #-ErrorAction Stop so a failed query reaches the catch and is reported, not suppressed.
        try {
            $Monitors = Get-CimInstance -Namespace root\WMI -ClassName "WMIMonitorID" `
                @CimTarget -OperationTimeoutSec $OperationTimeoutSec -ErrorAction Stop
        }
        catch {
            #WMI reports the monitor classes as not supported on a computer with no monitor
            #data (common on virtual machines and servers): that means no monitors, not a failure.
            $NativeErrorCode = $_.Exception.PSObject.Properties['NativeErrorCode']
            if ($NativeErrorCode -and "$($NativeErrorCode.Value)" -eq 'NotSupported') {
                Write-Verbose "No monitor data on ${ComputerName}: WMI reports the monitor classes as not supported."
                return
            }
            #Non-terminating, so the other computers are still queried; a caller's -ErrorAction Stop
            #makes it terminating and ends the run at this computer, as usual in PowerShell.
            Write-Error -Message "Cannot read monitor data from ${ComputerName}: $($_.Exception.Message)" `
                -Exception $_.Exception -Category ReadError -TargetObject $ComputerName
            return
        }

        #Creates an empty array to hold the data
        $Monitor_Array = @()

        #Takes each monitor object found and runs the following code:
        ForEach ($Monitor in $Monitors) {

            $filter = ("InstanceName = '$($monitor.InstanceName)'").Replace("`\", "`\`\")
            #Get Horizontal and Vertical screen measurements, and calculate the diagonal size.
            $BasicDisplayParameters = Get-CimInstance -Namespace root\WMI `
                -ClassName WmiMonitorBasicDisplayParams @CimTarget -OperationTimeoutSec $OperationTimeoutSec `
                -Filter $filter -ErrorAction SilentlyContinue
            #An unreadable size class leaves Size empty; the math would turn $null into 0.
            [string]$Mon_Size = ''
            if ($BasicDisplayParameters) {
                $a = [System.Math]::Pow($BasicDisplayParameters.MaxHorizontalImageSize / 2.54, 2)
                $b = [System.Math]::Pow($BasicDisplayParameters.MaxVerticalImageSize / 2.54, 2)
                $Mon_Size = [System.Math]::Round([System.Math]::Sqrt($a + $b))
            }

            #Get monitor output ID and lookup friendly name (eg: DisplayPort)
            $ConnectionParameters = Get-CimInstance -Namespace root\WMI `
                -ClassName WmiMonitorConnectionParams @CimTarget -OperationTimeoutSec $OperationTimeoutSec `
                -Filter $filter -ErrorAction SilentlyContinue
            [string]$OutputType = $ConnectionParameters.VideoOutputTechnology
            $Mon_Output_Type = $InputTypeHash.$OutputType

            #Find the maximum screen resolution supported by the display
            $maxres = Get-CimInstance -Namespace root\wmi `
                -ClassName WmiMonitorListedSupportedSourceModes @CimTarget -OperationTimeoutSec $OperationTimeoutSec `
                -Filter $filter -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty MonitorSourceModes |
                Sort-Object -Property { $_.HorizontalActivePixels * $_.VerticalActivePixels } -Descending |
                Select-Object -First 1
            #An unreadable resolution class leaves MaxResolution empty rather than 'x'.
            $Mon_Max_Resolution = ''
            if ($maxres) {
                $Mon_Max_Resolution = "$($maxres.HorizontalActivePixels)x$($maxres.VerticalActivePixels)"
            }

            #Grabs respective data and converts it from ASCII encoding and removes any trailing ASCII null values
            If ($Monitor.UserFriendlyNameLength -gt 0) {
                $Mon_Model = ([System.Text.Encoding]::ASCII.GetString($Monitor.UserFriendlyName)).Replace("$([char]0x0000)", "")
            }
            else {
                $Mon_Model = 'NA'
            }
            #If the display is internal to the device, ignore the serial number field
            If ($InputTypeHash.$OutputType -ne 'Internal') {
                $Mon_Serial_Number = ([System.Text.Encoding]::ASCII.GetString($Monitor.SerialNumberID)).Replace("$([char]0x0000)", "")
            }
            else {
                $Mon_Serial_Number = 'NA'
            }

            $Mon_Manufacturer = ([System.Text.Encoding]::ASCII.GetString($Monitor.ManufacturerName)).Replace("$([char]0x0000)", "")
            $Mon_WeekOfManufacture = ($Monitor.WeekOfManufacture)
            $Mon_YearOfManufacture = ($Monitor.YearOfManufacture)

            #Sets a friendly name based on the table above. If no entry found sets it to
            #the original three character code
            $Mon_Manufacturer_Friendly = $ManufacturerHash.$Mon_Manufacturer
            If (-not $Mon_Manufacturer_Friendly) {
                $Mon_Manufacturer_Friendly = $Mon_Manufacturer
            }

            if ($OutputFormat -eq 'Delimited') {
                [String]$retVal = $Mon_Manufacturer_Friendly + "|" + $Mon_Model + "|" + $Mon_Serial_Number + "|" + $Mon_WeekOfManufacture + "|" +
                $Mon_YearOfManufacture + "|" + $Mon_Output_Type + "|" + $Mon_Size + "|" + $Mon_Max_Resolution + "|" + $Monitor.InstanceName
                Write-Output $retVal
                continue
            }

            #Creates a custom monitor object, with a Computer property when -IncludeComputer is set.
            If ($IncludeComputer) {
                $Monitor_Obj = [PSCustomObject]@{
                    Computer = $ComputerName
                    Manufacturer = $Mon_Manufacturer_Friendly
                    Model = $Mon_Model
                    SerialNumber = $Mon_Serial_Number
                    Week = $Mon_WeekOfManufacture
                    Year = $Mon_YearOfManufacture
                    Connection = $Mon_Output_Type
                    Size = $Mon_Size
                    MaxResolution = $Mon_Max_Resolution
                }
            }
            else {
                $Monitor_Obj = [PSCustomObject]@{
                    Manufacturer = $Mon_Manufacturer_Friendly
                    Model = $Mon_Model
                    SerialNumber = $Mon_Serial_Number
                    Week = $Mon_WeekOfManufacture
                    Year = $Mon_YearOfManufacture
                    Connection = $Mon_Output_Type
                    Size = $Mon_Size
                    MaxResolution = $Mon_Max_Resolution
                }
            }

            #Appends the object to the array
            $Monitor_Array += $Monitor_Obj

        } #End ForEach Monitor

        #Outputs the Array
        $Monitor_Array
    }

    function Import-ManufacturerCsv {
        <#
        .SYNOPSIS
            Adds the entries of an optional EDID manufacturer CSV to a code table, overriding built-in entries.
        #>
        [CmdletBinding()]
        param (
            [string]$Path,
            [hashtable]$ManufacturerHash
        )

        #A missing CSV is the normal case and keeps the built-in table silently.
        if (-not $Path -or -not (Test-Path -LiteralPath $Path)) {
            return $ManufacturerHash
        }

        #Stage the entries and merge only after the whole file loads, so a failure part-way
        #through leaves the built-in table untouched, as the warning says.
        $csvEntries = @{}
        try {
            Import-Csv -LiteralPath $Path -ErrorAction Stop | ForEach-Object { $csvEntries[$_."#Fields:ID"] = $_.Manufacturer }
            foreach ($code in $csvEntries.Keys) { $ManufacturerHash[$code] = $csvEntries[$code] }
        }
        catch {
            Write-Warning "Cannot read the manufacturer CSV '$Path'; using the built-in table only. $($_.Exception.Message)"
        }

        $ManufacturerHash
    }

    #List of Manufacture Codes that could be pulled from WMI and their respective full names.
    $ManufacturerHash = @{
        "ACI" = "Asus";
        "ACR" = "Acer";
        "APP" = "Apple Computer";
        "AUO" = "Asus";
        "BOE" = "BOE";
        "BBY" = "Insignia";
        "BJK" = "DisplayLink";
        "CEI" = "Crestron";
        "CHE" = "Acer";
        "CMN" = "Chimei Innolux";
        "CMO" = "Acer";
        "DEL" = "Dell";
        "DLL" = "Dell";
        "ELE" = "Element";
        "GSM" = "LG";
        "GWY" = "Gateway 2000";
        "HEC" = "Hisense Electric";
        "HJW" = "Tendak";
        "HPC" = "HP";
        "HPD" = "HP";
        "HPN" = "HP";
        "HPQ" = "HP";
        "HWP" = "HP";
        "HSG" = "HANNspree";
        "KYK" = "Samsung";
        "LEN" = "Lenovo";
        "LGD" = "LG";
        "LGS" = "LG";
        "LIN" = "Lenovo";
        "LNV" = "Lenovo";
        "MCT" = "Microtec";
        "NCT" = "NEC";
        "NEC" = "NEC";
        "NMV" = "NEC";
        "NVD" = "Nvidia";
        "PRT" = "Princeton";
        "SAM" = "Samsung";
        "SAN" = "Samsung";
        "SEC" = "HP";
        "SEM" = "Samsung";
        "SKT" = "Samsung";
        "SNY" = "Sony";
        "SSE" = "Samsung";
        "STN" = "Samsung";
        "SYN" = "Synaptics";
        "VIZ" = "Vizio";
        "VSC" = "ViewSonic";
    }

    #Entries from the optional CSV add to, and override, the built-in table.
    #With neither dictionary parameter passed, only the built-in table is used.
    if ($PSBoundParameters.ContainsKey('ManufacturerCsvPath')) {
        $ManufacturerHash = Import-ManufacturerCsv -Path $ManufacturerCsvPath -ManufacturerHash $ManufacturerHash
    }
    elseif ($PSBoundParameters.ContainsKey('VendorName')) {
        $vendorCsvPath = "C:\$VendorName\Dictionaries\edid_manufacturers.csv"
        $ManufacturerHash = Import-ManufacturerCsv -Path $vendorCsvPath -ManufacturerHash $ManufacturerHash
    }
}

process {
    #Pipeline input runs this block once per piped name; -ComputerName runs it once for all names.
    $IncludeComputer = $MyInvocation.ExpectingInput -or @($ComputerName).Count -gt 1

    #Takes each computer specified and runs the following code:
    ForEach ($Computer in $ComputerName) {
        Get-MonitorInfo -ComputerName $Computer -OutputFormat $OutputFormat -ManufacturerHash $ManufacturerHash -IncludeComputer:$IncludeComputer
    } #End ForEach Computer
}
