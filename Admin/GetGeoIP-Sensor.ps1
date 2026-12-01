#Requires -Version 5.1

<#
.SYNOPSIS
    Defines Get-GeoIP, which resolves the geographic location of IPv4 addresses.

.DESCRIPTION
    This file only defines the Get-GeoIP function; it makes no request and returns nothing
    when it is dot-sourced or run. Dot-source it, then call Get-GeoIP with one or more IPv4
    addresses to get one object per address with the country, region, city, coordinates, ISP
    and other location fields. See the function's own help for its parameters, output and
    error handling.

.OUTPUTS
    None at the script level. The Get-GeoIP function returns one object per address with the
    location fields (IPAddress, Country, CountryCode, Region, RegionName, City, 'Postal
    Code', Org, ISP, as, Query, Lat, Lon and TimeZone); a failed or refused address returns
    one error row object with IPAddress and Error properties instead.

.NOTES
    This is a reusable function library, not an endpoint sensor: it has no Tanium entrypoint
    and sets no exit code. Dot-source the file, then call Get-GeoIP. Read-only: the function
    only reads a remote web service and never changes endpoint state. Requires outbound
    network access to the ip-api.com JSON geolocation service (http://ip-api.com/json/<IP>),
    an external third-party service, over plain HTTP. No API key is used. Needs
    Invoke-RestMethod (Windows PowerShell 5.1 or later, or PowerShell 7). No admin rights
    needed.

    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/Network/GetGeoIP-Sensor.ps1.
#>

Set-StrictMode -Version 3.0

function Get-GeoIP {
    <#
    .SYNOPSIS
    Resolves the geographic location of one or more IPv4 addresses.

    .DESCRIPTION
    Queries the ip-api.com JSON geolocation web service with the supplied IPv4
    address(es) and returns one object per address with the country, region, city,
    coordinates, ISP and other location fields. Each address is looked up once, with
    no retry and no sleep between addresses. The request carries a finite
    -TimeoutSec, but on Windows PowerShell 5.1 that timeout does not bound DNS
    resolution or the response read, so a run of N addresses can still take up to N
    attempts and a slow address can block.

    A failed or refused lookup writes a warning naming the address and the reason, and
    returns one error row for that address: an object with an IPAddress property naming
    the address and an Error property naming the reason. The lookup fails when the
    request errors (no network, an HTTP error, or a timeout), when the response is
    empty, when it is not the expected JSON object, or when its status field is not the
    string 'success' (the service reports a refusal, such as a private or reserved
    address, with status 'fail' and a message). A run is therefore never an empty
    result.

    .PARAMETER IPAddress
    One or more whole dotted IPv4 addresses. Each octet is a whole number 0 to 255 with
    no leading zero, so '0' and '255' are accepted but '010' is not. Any other string,
    including an IPv6 address or a non-ASCII digit, is rejected before any lookup.

    .EXAMPLE
    Get-GeoIP -IPAddress 203.0.113.24

    .EXAMPLE
    Get-GeoIP -IPAddress 8.8.8.8, 1.1.1.1

    .EXAMPLE
    $IP = (Get-NetTCPConnection).remoteaddress | Where-Object { $_ -notmatch '0\.0\.0\.0|:' }
    Get-GeoIP -IPAddress $IP

    .NOTES
    Dot-source this file before calling Get-GeoIP. The function never changes endpoint
    state, so it is a read-only lookup.

    Requires outbound network access to the ip-api.com JSON geolocation web service
    (http://ip-api.com/json/<IP>), an external third-party service: every address
    looked up is sent to it, over plain HTTP. No API key is used. Needs
    Invoke-RestMethod (Windows PowerShell 5.1 or later, or PowerShell 7). No admin
    rights needed.

    Each address must be a whole dotted IPv4 address with no leading zeros (see
    .PARAMETER IPAddress); any other string is rejected before any lookup. A failed or
    refused lookup writes a warning ('<IP> : <reason>') and returns one error row for
    that address, then the next address is looked up. The error row is an object with an
    IPAddress property and an Error property, so a run that fails every lookup still
    returns rows, never nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $false)]
        # Anchored (\A ... \z) so the whole string must be the address; each octet is
        # [0-9] (not \d) so non-ASCII digits are rejected, with no leading zero.
        [ValidatePattern('\A(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[0-9])\z')]
        [string[]]$IPAddress
    )
    begin {
        $CurrentIP = 0
    }
    process {
        foreach ($IP in $IPAddress) {
            $CurrentIP++
            Write-Progress -Activity 'Resolving IP addresses' -Status "$IP ($CurrentIP of $($IPAddress.Count))" -PercentComplete (($CurrentIP / $IPAddress.Count) * 100)
            try {
                Write-Verbose 'Sending Request to http://ip-api.com/json/'
                # -ErrorAction Stop so every failure, terminating or not, reaches the catch.
                # -TimeoutSec bounds the request itself; there is no retry and no sleep. On
                # Windows PowerShell 5.1 it does not bound DNS resolution or the response read.
                $response = Invoke-RestMethod -Method Get -Uri "http://ip-api.com/json/$IP" -TimeoutSec 10 -ErrorAction Stop

                # A malformed or refused response is a defined error row, never a blank row.
                if ($null -eq $response) {
                    throw 'empty response body'
                }
                if ($response -isnot [pscustomobject]) {
                    throw "unexpected response type '$($response.GetType().Name)'"
                }
                if (-not ($response.status -is [string] -and $response.status -eq 'success')) {
                    $message = if ($response.PSObject.Properties.Name -contains 'message') { $response.message } else { $null }
                    if ([string]::IsNullOrWhiteSpace($message)) {
                        $message = if ($response.status -is [string]) { "status '$($response.status)'" } else { 'status is not a string' }
                    }
                    throw $message
                }

                [pscustomobject]@{
                    IPAddress     = $IP
                    Country       = $response.Country
                    CountryCode   = $response.CountryCode
                    Region        = $response.Region
                    RegionName    = $response.RegionName
                    City          = $response.City
                    'Postal Code' = $response.Zip
                    Org           = $response.Org
                    ISP           = $response.ISP
                    as            = $response.as
                    Query         = $response.Query
                    Lat           = $response.Lat
                    Lon           = $response.Lon
                    TimeZone      = $response.TimeZone
                }
            }
            catch {
                Write-Warning -Message "$IP : $_"
                # Defined error row (R-21): a failed or malformed lookup emits a diagnostic
                # object, never nothing.
                [pscustomobject]@{
                    IPAddress = $IP
                    Error     = $_.Exception.Message
                }
            }
        }
    }
    end {
        Write-Progress -Activity 'Resolving IP addresses' -Completed
    }
}
