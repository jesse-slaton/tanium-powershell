<#
.SYNOPSIS
    Runs the repository Pester suite the way the local gate does.

.DESCRIPTION
    Single source for the pester step of .gates.toml and for the pre-push hook fallback
    (Tools/Hooks/pre-push.ps1), so both run identical code. Installs or imports the pinned
    Pester and PSScriptAnalyzer first (Tests/Install-TestDependencies.ps1), then runs every
    test under Tests/ and exits non-zero when any test fails.
#>
[CmdletBinding()]
param ()

$root = Split-Path -Path $PSScriptRoot -Parent
Push-Location -LiteralPath $root
try {
    . ./Tests/Install-TestDependencies.ps1 *> $null
    $c = New-PesterConfiguration
    $c.Run.Path = './Tests'
    $c.Run.Exit = $true
    $c.Output.Verbosity = 'Normal'
    Invoke-Pester -Configuration $c
}
finally {
    Pop-Location
}
