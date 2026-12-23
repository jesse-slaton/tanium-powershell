#Requires -Version 7.4
# agent-callable

<#
.SYNOPSIS
    Test fixture: an agent-callable script that writes -Count text files into a folder.
.DESCRIPTION
    Tests/Unit/AgentContract.Tests.ps1 runs it in a child pwsh. AGENT_CONTRACT_TEST_ROOT replaces
    the machine variable reader (THROW makes the reader fail); without it the real reader runs.
    -Mode makes a script block misbehave in one way. Tests/AgentReplay.Tests.ps1 replays misuse
    against it, as against every marked script. AGENT_CONTRACT_TEST_MISTAKE breaks the call.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Path,
    [string]$Count,
    [string]$Text,
    [string]$Mode,
    [switch]$Apply,
    [string]$PlanToken,
    [switch]$Describe
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../../../Modules/AgentContract/AgentContract.psd1') -Verbose:$false

if ($env:AGENT_CONTRACT_TEST_ROOT) {
    & (Get-Module -Name AgentContract) {
        function script:Read-MachineVariable {
            param($Name)
            if ($env:AGENT_CONTRACT_TEST_ROOT -eq 'THROW') { throw 'registry-secret' }
            if ($Name -eq 'AGENT_ALLOWED_ROOT' -and $env:AGENT_CONTRACT_TEST_ROOT -ne 'UNSET') { $env:AGENT_CONTRACT_TEST_ROOT }
        }
    }
}

$contract = @{
    Cmdlet    = $PSCmdlet
    Operation = 'write sample files'
    MaxItem   = 3
    Parameter = [ordered]@{
        Path  = @{ Type = 'path'; Required = $true; MustExist = $true; Description = 'The folder to write to.' }
        Count = @{ Type = 'int'; Minimum = 1; Maximum = 9; Default = 2; Description = 'How many files.' }
        Text  = @{ Type = 'string'; Default = 'hello'; Description = 'The text to write.' }
        Mode  = @{ Type = 'string'; Default = 'normal'; Description = 'The misbehavior to show.' }
    }
    GetItem   = {
        param($Value)
        switch ($Value.Mode) {
            'warn' { Write-Warning 'careful' }
            'noisy' {
                Write-Host 'host text'
                Write-Verbose 'verbose text' -Verbose
                Write-Information 'information text' -InformationAction Continue
                [Console]::WriteLine('console text')
                [Console]::Error.WriteLine('console error text')
                New-Item -Path (Join-Path -Path $Value.Path -ChildPath 'never') -ItemType Directory -WhatIf
            }
            'native' { & (Get-Process -Id $PID).Path -NoProfile -Command '[Console]::Error.WriteLine("native text")' }
            'nativefail' { & (Get-Process -Id $PID).Path -NoProfile -Command 'exit 3' }
            'throw' { throw 'password=hunter2' }
            'cmdleterror' { Get-Item -LiteralPath (Join-Path -Path $Value.Path -ChildPath 'nope') }
            'continue' { Write-Error -Message 'password=hunter2' -ErrorAction Continue }
            'notfound' { Exit-AgentContract -Kind not_found -Message 'No such record.' -Hint 'Check the name.' }
            'badkind' { Exit-AgentContract -Kind ok -Message 'x' -Hint 'x' }
            'nopath' { @{ Name = 'x' } }
            'badvalue' { @{ Path = $Value.Path; When = [datetime]::UnixEpoch } }
            'badtype' { 'text' }
            'outside' { @{ Path = Join-Path -Path (Split-Path -Path $env:AGENT_CONTRACT_TEST_ROOT) -ChildPath 'outside/new.txt' } }
            default { }
        }
        foreach ($number in 1..$Value.Count) {
            @{ Path = Join-Path -Path $Value.Path -ChildPath "$number/file.txt"; Text = $Value.Text }
        }
    }
    TestItem  = {
        param($Item)
        if ($Mode -eq 'badtest') { return 'yes' }
        (Test-Path -LiteralPath $Item.Path) -and (Get-Content -LiteralPath $Item.Path -Raw) -ceq $Item.Text
    }
    SetItem   = {
        param($Item)
        $folder = Split-Path -Path $Item.Path
        if ($Mode -eq 'failsecond' -and $folder -like '*2') { throw 'password=hunter2' }
        $null = New-Item -Path $folder -ItemType Directory -Force
        Set-Content -LiteralPath $Item.Path -Value $Item.Text -NoNewline
        if ($Mode -eq 'swap' -and $folder -like '*1') {
            # The next item's folder becomes a link to outside while the run is going.
            $link = Join-Path -Path (Split-Path -Path $folder) -ChildPath '2'
            $target = Join-Path -Path (Split-Path -Path $env:AGENT_CONTRACT_TEST_ROOT) -ChildPath 'outside'
            $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
            $null = New-Item -Path $link -ItemType $linkType -Target $target
        }
        'stray output'
    }
}

switch ($env:AGENT_CONTRACT_TEST_MISTAKE) {
    'extra' { $contract.Parameter.Remove('Text') }
    'missing' { $contract.Parameter['Other'] = @{ Type = 'string'; Description = 'x' } }
    'wrongrule' { $contract.Parameter['Count'] = @{ Type = 'int'; Min = 1; Description = 'x' } }
    'type' { $contract.Parameter['Count'] = @{ Type = 'number'; Description = 'x' } }
    'cap' { $contract.MaxItem = 0 }
    'silent' { $ErrorActionPreference = 'SilentlyContinue' } # the mistake that the test makes
    default { }
}

Invoke-AgentContract @contract
'not reached'
