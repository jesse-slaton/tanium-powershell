# AgentContract loader. Standard layout (see README.md, "Modules"): dot-source Private/*.ps1
# then Public/*.ps1, and export the Public functions. The manifest's FunctionsToExport
# and AliasesToExport are the authoritative export lists.

Set-StrictMode -Version 3.0

# pwsh -File runs a script in the global scope, so its -Verbose and -Debug switches would reach this
# module too, and that text goes to stdout. The module's own messages stay off. Set-Variable itself
# obeys the script's -WhatIf and -Confirm, so both are off here.
Set-Variable -Name VerbosePreference -Value 'SilentlyContinue' -WhatIf:$false -Confirm:$false # stdout holds one JSON document
Set-Variable -Name DebugPreference -Value 'SilentlyContinue' -WhatIf:$false -Confirm:$false # stdout holds one JSON document

$private = @(Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Private') -Filter '*.ps1' -File -ErrorAction SilentlyContinue) # a module without helpers is allowed
$public = @(Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Public') -Filter '*.ps1' -File -ErrorAction SilentlyContinue) # a module without commands is allowed

foreach ($file in @($private + $public)) {
    . $file.FullName
}

if ($public.Count -gt 0) {
    Export-ModuleMember -Function @($public | ForEach-Object { $_.BaseName }) -Verbose:$false
}
