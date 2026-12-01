#==============================================================
# Import User Client Authentication Certificates from JSON File
# Get-ClientAuthenticationCertsfromJSON.ps1
#==============================================================

# State location: files go under C:\<VendorName>. The default VendorName is Tanium-Utilities.
# An endpoint that already holds files under a different folder name keeps using them only if
# you pass that name as -VendorName.
param (
    [string]$VendorName = 'Tanium-Utilities',
    [string]$InputDir = "C:\$VendorName\TaniumOutput"
)
$CertJSON = Join-Path $InputDir 'ClientAuthenticationCerts.json'


Try {
    $JSONFile = ConvertFrom-Json (Get-Content -Path $CertJSON -Raw -ErrorAction Stop)
}
Catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
    [Environment]::Exit($_.Exception.HResult)   
}

iF ($JSONFile.Count -lt 1) {
    Write-Error "Invalid JSON File!" -ErrorAction Stop
} Else {
    $CSVOutput = ($JSONFile | ConvertTo-Csv -Delimiter "|" -NoTypeInformation) -replace '"', ''
    $CSVOutput[1..($CSVOutput.Length)] 
 }