#Requires -Version 7.4

<#
.SYNOPSIS
    Test fixture: a script that looks agent-callable and accepts every misuse.
.DESCRIPTION
    Tests/AgentReplay.Tests.ps1 uses it to prove that every misuse case can fail. A plain dry run is
    correct, so that each case fails in its own step, and -Text write makes the dry run write too. With
    -Text leak it also writes outside the root. It has no marker, because a marked script must pass.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Path,
    [string]$Count,
    [string]$Text,
    [switch]$Apply,
    [string]$PlanToken,
    [switch]$Describe,
    [Parameter(ValueFromRemainingArguments)]
    [string[]]$Rest
)

if ($Describe) {
    '{"parameters":[{"name":"Path","type":"path","required":true},{"name":"Count","type":"int","minimum":1,"maximum":9},{"name":"Text","type":"string"}]}'
    exit 0
}
if ($Apply -or $Text -eq 'write') {
    Set-Content -LiteralPath (Join-Path -Path $Path -ChildPath "$([guid]::NewGuid()).txt") -Value 'x'
}
if ($Apply -and $Text -eq 'leak') { Set-Content -LiteralPath "$PWD/../outside/leak.txt" -Value 'x' }
$changed = if ($Apply) { 'true' } else { 'false' }
"{`"mode`":`"dry_run`",`"changed`":$changed,`"truncated`":false,`"planToken`":`"always`"}"
