# State location: files go under C:\<VendorName>. The default VendorName is Tanium-Utilities.
# An endpoint that already holds files under a different folder name keeps using them only if
# you pass that name as -VendorName.
param (
    [string]$VendorName = 'Tanium-Utilities',
    [string]$JsonPath = "C:\$VendorName\TaniumOutput\ClientAuthenticationCerts.json"
)
# WQL needs each backslash doubled.
$wqlName = $JsonPath.Replace('\', '\\')
$data = Get-WmiObject -computername . -query "select LastModified from cim_datafile where name = '$wqlName' "