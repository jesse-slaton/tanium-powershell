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
    # Not Run.Exit: Pester then exits with the number of failed tests, and an exit code is a byte
    # (256 failures would read as 0). Exit 0 or 1 explicitly instead.
    $c.Run.Exit = $false
    $c.Output.Verbosity = 'Normal'
    $result = Invoke-Pester -Configuration $c
    exit ([int]($result.FailedCount -gt 0))
}
finally {
    Pop-Location
}
