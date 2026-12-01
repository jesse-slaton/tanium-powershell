# State location: files go under C:\<VendorName>. The default VendorName is Tanium-Utilities.
# An endpoint that already holds files under a different folder name keeps using them only if
# you pass that name as -VendorName.
param (
    [string]$VendorName = 'Tanium-Utilities',
    [string]$OutputDir = "C:\$VendorName"
)
if (-not (Test-Path -LiteralPath $OutputDir)) { New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null }
$DSNNames = Get-OdbcDsn | Select-Object Name
foreach ($DSNName in $DSNNames) {
    Get-OdbcDsn -Name "$($DSNName.Name)" | ConvertTo-Json -Depth 100 | Out-File (Join-Path $OutputDir "$($DSNName.Name).json")
}