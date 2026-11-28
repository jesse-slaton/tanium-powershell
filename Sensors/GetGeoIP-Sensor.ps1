#Requires -Version 5.1

function Get-GeoIP {
    <#
    .SYNOPSIS
    Resolves the geographic location of one or more IPv4 addresses.

    .DESCRIPTION
    Queries the ip-api.com JSON geolocation web service with the supplied IPv4
    address(es) and returns one object per address with the country, region, city,
    coordinates, ISP and other location fields. Each address is looked up once, in a
    bounded attempt (Invoke-RestMethod with -TimeoutSec 10); there is no retry and no
    sleep between addresses.

    A failed lookup (no network, an HTTP error, or a timeout) writes a warning naming
    the address and the error, and returns one error row for that address: an object
    with an IPAddress property naming the address and an Error property naming the
    error. A run is therefore never an empty result.

    .PARAMETER IPAddress
    One or more whole dotted IPv4 addresses (four octets, 0 to 255). Any other string,
    including an IPv6 address, is rejected before any lookup.

    .EXAMPLE
    Get-GeoIP -IPAddress 96.23.36.24

    .EXAMPLE
    Get-GeoIP -IPAddress 8.8.8.8, 1.1.1.1

    .EXAMPLE
    $IP = (Get-NetTCPConnection).remoteaddress | Where-Object { $_ -notmatch '0.0.0.0|:' }
    Get-GeoIP -IPAddress $IP

    .NOTES
    This file only defines the Get-GeoIP function; dot-source it before calling it. The
    function never changes endpoint state, so it is a read-only lookup.

    Requires outbound network access to the ip-api.com JSON geolocation web service
    (http://ip-api.com/json/<IP>), an external third-party service: every address
    looked up is sent to it, over plain HTTP. No API key is used. Needs
    Invoke-RestMethod (Windows PowerShell 5.1 or later, or PowerShell 7). No admin
    rights needed.

    Each address must be a whole dotted IPv4 address (four octets, 0 to 255); any
    other string, including an IPv6 address, is rejected before any lookup. A failed
    lookup (no network, an HTTP error, or a timeout) writes a warning ('<IP> :
    <error>') and returns one error row for that address, then the next address is
    looked up. The error row is an object with an IPAddress property and an Error
    property, so a run that fails every lookup still returns rows, never nothing.

    Known issue (not fixed here): the service's status field is not checked, so a
    lookup it refuses (such as a private or reserved address) still returns an object,
    with empty location fields.

    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/Network/GetGeoIP-Sensor.ps1.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $false)]
        # Anchored (\A ... \z) so the whole string must be the address; each octet is 0-255.
        [ValidatePattern('\A(?:(?:25[0-5]|2[0-4]\d|1\d\d|0?[1-9]\d|0{0,2}\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|0?[1-9]\d|0{0,2}\d)\z')]
        [string[]]$IPAddress
    )
    begin {
        $CurrentIP = 0
    }
    process {
        foreach ($IP in $IPAddress) {
            $CurrentIP++
            Write-Progress -Activity "Resolving IPAddress: $IP" -Status "$CurrentIP of $($IPAddress.Count)" -PercentComplete (($CurrentIP / $IPAddress.Count) * 100)
            try {
                Write-Verbose 'Sending Request to http://ip-api.com/json/'
                # -ErrorAction Stop so every failure, terminating or not, reaches the catch
                # block. -TimeoutSec bounds the single attempt so an unresponsive service
                # cannot hang the run; there is no retry and no sleep.
                Invoke-RestMethod -Method Get -Uri "http://ip-api.com/json/$IP" -TimeoutSec 10 -ErrorAction Stop | ForEach-Object {
                    [pscustomobject]@{
                        IPAddress     = $IP
                        Country       = $_.Country
                        CountryCode   = $_.CountryCode
                        Region        = $_.Region
                        RegionName    = $_.RegionName
                        City          = $_.City
                        'Postal Code' = $_.Zip
                        Org           = $_.Org
                        ISP           = $_.ISP
                        as            = $_.as
                        Query         = $_.Query
                        Lat           = $_.Lat
                        Lon           = $_.Lon
                        TimeZone      = $_.TimeZone
                    }
                }
            }
            catch {
                Write-Warning -Message "$IP : $_"
                # Defined error row (R-21): a failed lookup emits a diagnostic object, never nothing.
                [pscustomobject]@{
                    IPAddress = $IP
                    Error     = $_.Exception.Message
                }
            }
        }
    }
    end { }
}
