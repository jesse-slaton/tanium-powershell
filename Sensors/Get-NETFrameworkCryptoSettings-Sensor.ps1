#Requires -Version 5.1

<#
.SYNOPSIS
    Reports the .NET Framework SystemDefaultTlsVersions and SchUseStrongCrypto registry settings.

.DESCRIPTION
    Reads SystemDefaultTlsVersions and SchUseStrongCrypto from these keys, in order:

        HKLM:\SOFTWARE\Microsoft\.NETFramework\v2.0.50727
        HKLM:\SOFTWARE\Wow6432node\Microsoft\.NETFramework\v2.0.50727
        HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319
        HKLM:\SOFTWARE\Wow6432node\Microsoft\.NETFramework\v4.0.30319

    For each key it emits True when the value equals 1 and False otherwise, including when
    the value or key is missing. A value with two or more elements, such as a REG_MULTI_SZ
    or REG_BINARY array, reads False; a single-element REG_MULTI_SZ or REG_BINARY unrolls
    to its scalar and is judged like one. Outputs one line of eight pipe-delimited values:
    for each key in the order above, SystemDefaultTlsVersions|SchUseStrongCrypto. Read-only.

    Windows-only: it reads the registry directly, so it does not run on Linux or macOS.
    It reads the 64-bit registry view directly ([Microsoft.Win32.RegistryView]::Registry64),
    so a 32-bit host on 64-bit Windows reports the same values as a 64-bit host without
    relaunching itself in another PowerShell. Runs in-process on Windows PowerShell 5.1 and
    PowerShell 7.

    If reading the registry throws, it returns the fixed eight-field error row
    Error|Error|Error|Error|Error|Error|Error|Error and still exits 0, so the sensor always
    returns one eight-column line and Tanium's column parsing keeps working. The exception
    cause is written to the verbose stream. The script takes no -Verbose switch, so to see
    it in a manual run set $VerbosePreference = 'Continue' first; Tanium does not collect it.

.EXAMPLE
    .\Get-NETFrameworkCryptoSettings-Sensor.ps1

    True|True|False|False|True|True|True|True

    Example shape only; the values depend on the computer's registry.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows only. No admin rights needed to read
    these keys. Shaped as an endpoint-management sensor (single delimited line of eight
    values): SystemDefaultTlsVersions|SchUseStrongCrypto for each of the four keys, in the
    order listed above. A failure returns Error|Error|Error|Error|Error|Error|Error|Error.
    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/System/Get-NETFrameworkCryptoSettings-Sensor.ps1.
#>
Set-StrictMode -Version 3.0

function Get-LocalMachineRegistryValue {
    <#
    .SYNOPSIS
        Returns one HKLM value from the 64-bit registry view, or $null when the key or value is missing.

    .DESCRIPTION
        Opens HKEY_LOCAL_MACHINE with RegistryView.Registry64, so a 32-bit PowerShell host
        on 64-bit Windows is not redirected to Wow6432Node. On 32-bit Windows the view
        falls back to the only registry there is.

    .PARAMETER SubKey
        Key path under HKEY_LOCAL_MACHINE, such as SOFTWARE\Microsoft\.NETFramework\v4.0.30319.

    .PARAMETER Name
        Value name to read.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$SubKey,

        [Parameter(Mandatory)]
        [string]$Name
    )

    $BaseKey = $null
    $Key = $null
    try {
        $BaseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $Key = $BaseKey.OpenSubKey($SubKey)
        if ($null -eq $Key) { return $null }
        $Key.GetValue($Name)
    }
    finally {
        if ($null -ne $Key) { $Key.Dispose() }
        if ($null -ne $BaseKey) { $BaseKey.Dispose() }
    }
}

function Get-NetFrameworkCryptoSetting {
    <#
    .SYNOPSIS
        Builds the sensor line: SystemDefaultTlsVersions|SchUseStrongCrypto for each .NET Framework key.

    .DESCRIPTION
        Reads both values under each key from the 64-bit registry view and writes one
        string of eight pipe-delimited True/False values, in the key order listed in the
        script help. A scalar value is True only when it equals 1; an array with two or
        more elements (REG_MULTI_SZ or REG_BINARY) reads False, and a single-element
        REG_MULTI_SZ or REG_BINARY unrolls to its scalar and is judged like one. If reading
        the registry throws, returns Error|Error|Error|Error|Error|Error|Error|Error.
    #>
    $SubKeys = @(
        'SOFTWARE\Microsoft\.NETFramework\v2.0.50727'
        'SOFTWARE\Wow6432node\Microsoft\.NETFramework\v2.0.50727'
        'SOFTWARE\Microsoft\.NETFramework\v4.0.30319'
        'SOFTWARE\Wow6432node\Microsoft\.NETFramework\v4.0.30319'
    )
    try {
        $Results = foreach ($SubKey in $SubKeys) {
            foreach ($Name in 'SystemDefaultTlsVersions', 'SchUseStrongCrypto') {
                $Value = Get-LocalMachineRegistryValue -SubKey $SubKey -Name $Name
                if ($Value -is [System.Array]) {
                    $false.ToString()
                }
                else {
                    ([bool]($Value -eq 1)).ToString()
                }
            }
        }
        $Results -join '|'
    }
    catch {
        Write-Verbose "Registry read failed: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        'Error|Error|Error|Error|Error|Error|Error|Error'
    }
}

Write-Output (Get-NetFrameworkCryptoSetting)
exit 0
