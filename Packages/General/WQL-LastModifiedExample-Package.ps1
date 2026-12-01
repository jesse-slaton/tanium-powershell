# State location: files go under C:\<VendorName>. The default VendorName is Tanium-Utilities.
# An endpoint that already holds files under a different folder name keeps using them only if
# you pass that name as -VendorName.
param (
    [string]$VendorName = 'Tanium-Utilities',
    [string]$JsonPath = "C:\$VendorName\TaniumOutput\ClientAuthenticationCerts.json"
)
# A WQL string literal is single quoted, so a backslash is doubled and a single quote is
# escaped with a backslash; a caller-supplied path may contain either.
function ConvertTo-WqlLiteral {
    param ([string]$Value)
    return $Value.Replace('\', '\\').Replace("'", "\'")
}

$wqlName = ConvertTo-WqlLiteral -Value $JsonPath
$data = Get-WmiObject -computername . -query "select LastModified from cim_datafile where name = '$wqlName' "