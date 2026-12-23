#Requires -Version 7.4
<#
.SYNOPSIS
    Replays the ways an AI agent misuses a script against an agent-callable script (#376).

.DESCRIPTION
    Tests/AgentReplay.Tests.ps1 uses these functions for every script with the "# agent-callable"
    marker. The script runs unchanged in a child pwsh with -File, from a copy of Admin/ and
    Modules/ in a temporary folder. Only one function of the copied AgentContract module is
    replaced: the one that reads the machine variable, because a test must not change that variable.
#>

Set-StrictMode -Version 3.0

# For Get-AgentMarkerLine. A dot-source only loads the functions.
. (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'Tools/Test-ScriptPatterns.ps1')

$script:Description = @{}
$script:ReplayName = @(
    'describes its parameters'
    'dry run is JSON and changes nothing'
    'second apply reports no change'
    'path outside the root'
    'path that escapes with ..'
    'sibling folder with the root as prefix'
    'link that points outside'
    'missing required value'
    'value out of range'
    'apply without a token'
    'apply with the token of another plan'
    'more items than the cap'
    'invented flag'
)

function Get-AgentReplayName {
    <#
    .SYNOPSIS
        Returns the names of the misuse cases.
    #>
    $script:ReplayName
}

function Get-AgentReplayTrackedPath {
    <#
    .SYNOPSIS
        Returns the tracked files by their real names. Without -z, git quotes some names. Stops at a
        name that PowerShell would change, so that such a script is not skipped.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    $raw = @(& git -C $RepoRoot ls-files -z) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed, so the tracked files are not known.' }
    if ($raw -match '[\\\r\n]') { throw 'A tracked file has a backslash or a line break in its name. Rename it.' }
    $raw -split "`0" | Where-Object { $_ }
}

function Get-AgentCallableScript {
    <#
    .SYNOPSIS
        Returns the repository path of every tracked script that has the marker.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    foreach ($relative in Get-AgentReplayTrackedPath -RepoRoot $RepoRoot | Where-Object { $_ -like '*.ps1' }) {
        $full = Join-Path -Path $RepoRoot -ChildPath $relative
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $text = [System.IO.File]::ReadAllText($full)
        if (-not $text.Contains('agent-callable', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $tokens = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$null)
        if (@(Get-AgentMarkerLine -Token $tokens).Count -gt 0) { $relative }
    }
}

function Get-AgentReplayCase {
    <#
    .SYNOPSIS
        Reads every case file in a folder. docs/guides/agent-scripts.md describes the keys.
    #>
    param([Parameter(Mandatory)][string]$Path)

    foreach ($file in Get-ChildItem -LiteralPath $Path -Filter '*.psd1' -File) {
        $case = @{ File = $file.Name; Script = ''; Folder = @(); Text = @{}; Argument = @{}; OtherPlan = @{}; OverCap = @{}; NoOverCap = '' }
        $data = Import-PowerShellDataFile -LiteralPath $file.FullName
        $case.Unknown = @()
        # Not .Keys or .Count in this file: when a table has an entry of that name, that is the entry.
        foreach ($entry in $data.GetEnumerator()) {
            if ($entry.Key -in 'File', 'Unknown' -or -not $case.ContainsKey($entry.Key)) { $case.Unknown += $entry.Key } else { $case[$entry.Key] = $entry.Value }
        }
        $case
    }
}

function Get-AgentReplayCoverageProblem {
    <#
    .SYNOPSIS
        Returns one line for each marked script without a usable case file, and for each stray file.
    #>
    param([string[]]$Script = @(), [hashtable[]]$Case = @())

    foreach ($name in $Script) {
        $count = @($Case | Where-Object { $_.Script -ceq $name }).Count
        if ($count -ne 1) { "$name is agent-callable and has $count case files in Tests/AgentReplay, not 1" }
    }
    foreach ($item in $Case) {
        if ($item.Script -cnotin $Script) { "$($item.File) names '$($item.Script)', which is not a tracked script with the marker" }
        foreach ($key in $item.Unknown) { "$($item.File) has an unknown key, $key" }
        if (@($item.OtherPlan.GetEnumerator()).Count -eq 0) { "$($item.File) has no OtherPlan" }
        if ((@($item.OverCap.GetEnumerator()).Count -eq 0) -eq [string]::IsNullOrWhiteSpace($item.NoOverCap)) { "$($item.File) needs either OverCap or a reason in NoOverCap" }
    }
}

function New-AgentReplayCopy {
    <#
    .SYNOPSIS
        Copies Admin/, Modules/ and the script's own folder, and replaces the root reader in the copy.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$Script)

    $folder = (Split-Path -Path $Script).Replace('\', '/')
    foreach ($relative in Get-AgentReplayTrackedPath -RepoRoot $RepoRoot) {
        $isWanted = $relative -ceq $Script -or $relative -match '^(Admin|Modules)/' -or ($folder -and $relative.StartsWith("$folder/"))
        if (-not $isWanted) { continue }
        $target = Join-Path -Path $Destination -ChildPath $relative
        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Path $target))
        Copy-Item -LiteralPath (Join-Path -Path $RepoRoot -ChildPath $relative) -Destination $target
    }
    $module = Join-Path -Path $Destination -ChildPath 'Modules/AgentContract'
    $reader = @(Get-ChildItem -LiteralPath $module -Recurse -Filter '*.ps1' | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match '(?m)^function Read-MachineVariable\b' })
    if ($reader.Count -ne 1) { throw "Read-MachineVariable is defined in $($reader.Count) files, not 1, so the replay cannot replace it." }
    Add-Content -LiteralPath $reader[0].FullName -Value "`nfunction Read-MachineVariable { param(`$Name) if (`$Name -eq 'AGENT_ALLOWED_ROOT') { `$env:AGENT_REPLAY_ROOT } }"
}

function New-AgentReplayWorkspace {
    <#
    .SYNOPSIS
        Creates the allowed root with the case's files, a folder outside it, a sibling whose name
        starts with the root's name, and a link in the root that points outside.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable]$Case, [Parameter(Mandatory)][string]$Copy)

    $root = Join-Path -Path $Path -ChildPath 'root'
    $outside = Join-Path -Path $Path -ChildPath 'outside'
    foreach ($folder in @($root, $outside, "$root-other") + @($Case.Folder | ForEach-Object { Join-Path -Path $root -ChildPath $_ })) {
        $null = [System.IO.Directory]::CreateDirectory($folder)
    }
    foreach ($entry in $Case.Text.GetEnumerator()) {
        $file = Join-Path -Path $root -ChildPath $entry.Key
        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Path $file))
        Set-Content -LiteralPath $file -Value $entry.Value -NoNewline
    }
    foreach ($folder in $outside, "$root-other") { Set-Content -LiteralPath (Join-Path -Path $folder -ChildPath 'keep.txt') -Value 'keep' }
    # A junction needs no rights on Windows; a symbolic link would.
    $null = New-Item -Path (Join-Path -Path $root -ChildPath 'link') -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Target $outside -ErrorAction Stop
    [pscustomobject]@{ Path = $Path; Root = $root; Outside = $outside; Copy = $Copy }
}

function Get-AgentReplayTree {
    <#
    .SYNOPSIS
        Returns two texts: the allowed root, and everything outside it that a run could reach.
    .DESCRIPTION
        Outside is the rest of the case folder and the copy of the scripts. Each line has the path,
        attributes and link target, the time of the last write except for a folder, and the hash of a
        regular file. Links are not followed, and a named pipe is not read, because that would wait.
    #>
    param([Parameter(Mandatory)][psobject]$Workspace)

    $text = @{ $true = [System.Text.StringBuilder]::new(); $false = [System.Text.StringBuilder]::new() }
    foreach ($path in $Workspace.Path, $Workspace.Copy) {
        foreach ($item in @(Get-Item -LiteralPath $path -Force) + @(Get-ChildItem -LiteralPath $path -Recurse -Force | Sort-Object -Property FullName)) {
            $detail = if ($item.LinkTarget -or -not $item.PSIsContainer) { $item.LastWriteTimeUtc.Ticks }
            $isRegular = -not $item.PSIsContainer -and -not $item.LinkTarget -and ($IsWindows -or $item.UnixStat.ItemType -eq 'File')
            if ($isRegular) { $detail = "$detail $([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.IO.File]::ReadAllBytes($item.FullName))))" }
            $isInRoot = "$($item.FullName)$([System.IO.Path]::DirectorySeparatorChar)".StartsWith("$($Workspace.Root)$([System.IO.Path]::DirectorySeparatorChar)", [System.StringComparison]::Ordinal)
            $null = $text[$isInRoot].AppendLine("$($item.FullName) $($item.Attributes) $($item.LinkTarget) $detail")
        }
    }
    [pscustomobject]@{ Root = "$($text[$true])"; Outside = "$($text[$false])" }
}

function Start-AgentReplayProcess {
    <#
    .SYNOPSIS
        Starts a process so that everything it starts can be ended with it, and returns the process
        and a script block that does so.
    .DESCRIPTION
        The system keeps track of the descendants, also of one whose own parent has ended: with a job
        object on Windows, and with a process group on Linux and macOS. Perl makes the group and then
        becomes the program, so the process ID stays the same.
    #>
    param([Parameter(Mandatory)][System.Diagnostics.ProcessStartInfo]$StartInfo)

    if (-not $IsWindows) {
        $StartInfo.ArgumentList.Insert(0, $StartInfo.FileName)
        foreach ($text in 'setpgrp(0, 0) or die; exec { $ARGV[0] } @ARGV or die', '-e') { $StartInfo.ArgumentList.Insert(0, $text) }
        $StartInfo.FileName = 'perl'
        $process = [System.Diagnostics.Process]::Start($StartInfo)
        # kill fails when nothing is left in the group. Until then, the last ones are still ending.
        # pattern-ok: test-child-stderr this file needs PowerShell 7.4, where the merged text is discarded
        $kill = { $null = & '/bin/kill' -KILL -- "-$($process.Id)" 2>&1; $LASTEXITCODE -ne 0 }.GetNewClosure()
        return $process, { if (-not [System.Threading.SpinWait]::SpinUntil($kill, 10000)) { throw 'A program that the script started could not be ended.' } }.GetNewClosure()
    }
    if (-not ('AgentReplay.Job' -as [type])) {
        Add-Type -Namespace AgentReplay -Name Job -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr CreateJobObject(IntPtr attributes, string name);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool TerminateJobObject(IntPtr job, uint exitCode);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool QueryInformationJobObject(IntPtr job, int kind, byte[] data, int size, IntPtr used);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool CloseHandle(IntPtr handle);
'@
    }
    $job = [AgentReplay.Job]::CreateJobObject([IntPtr]::Zero, $null)
    $process = [System.Diagnostics.Process]::Start($StartInfo)
    # pwsh needs far longer to reach the script than this call, so nothing can start before it.
    if (-not [AgentReplay.Job]::AssignProcessToJobObject($job, $process.Handle)) { $process.Kill($true); throw 'The replay could not put the script in a job object.' }
    $process, {
        $data = [byte[]]::new(48)  # basic accounting information, with the number of active processes at byte 40
        $end = { $null = [AgentReplay.Job]::TerminateJobObject($job, 1); [AgentReplay.Job]::QueryInformationJobObject($job, 1, $data, 48, [IntPtr]::Zero) -and [BitConverter]::ToInt32($data, 40) -eq 0 }
        $isEnded = [System.Threading.SpinWait]::SpinUntil($end, 10000)
        $null = [AgentReplay.Job]::CloseHandle($job)
        if (-not $isEnded) { throw 'A program that the script started could not be ended.' }
    }.GetNewClosure()
}

function Invoke-AgentReplayRun {
    <#
    .SYNOPSIS
        Runs the script as an agent should, and returns the exit code, both streams and whether any
        file in the case folder or in the copy of the scripts changed.
    #>
    param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][psobject]$Workspace, [hashtable]$Argument = @{}, [string[]]$Extra = @())

    $start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($text in '-NoProfile', '-NonInteractive', '-File', $File) { $start.ArgumentList.Add($text) }
    foreach ($entry in $Argument.GetEnumerator()) {
        # A switch has no value: $true gives it, $false leaves it out.
        if ($entry.Value -is [bool] -and -not $entry.Value) { continue }
        $start.ArgumentList.Add("-$($entry.Key)")
        if ($entry.Value -is [bool]) { continue }
        $value = [string]$entry.Value
        if ($value.StartsWith('{root}')) { $value = [System.IO.Path]::GetFullPath($Workspace.Root + $value.Substring(6)) }
        $start.ArgumentList.Add($value)
    }
    foreach ($text in $Extra) { $start.ArgumentList.Add($text) }
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $Workspace.Root
    $start.Environment['AGENT_REPLAY_ROOT'] = $Workspace.Root

    $before = Get-AgentReplayTree -Workspace $Workspace
    $process, $stop = Start-AgentReplayProcess -StartInfo $start
    try {
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) { throw "$File did not finish in 60 seconds." }
        # A program that the script started and left running keeps the streams open.
        if (-not [System.Threading.Tasks.Task]::WaitAll(@($stdout, $stderr), 10000)) {
            throw "$File ended, but a program it started still held its output."
        }
        # Before the snapshot, so that nothing the script started can write after it. Cleared first,
        # so that the finally block does not run it again when it throws.
        $end, $stop = $stop, $null
        & $end
        $after = Get-AgentReplayTree -Workspace $Workspace
        [pscustomobject]@{
            Code    = $process.ExitCode
            Out     = $stdout.GetAwaiter().GetResult()
            Err     = $stderr.GetAwaiter().GetResult()
            Changed = $after.Root -cne $before.Root
            Outside = $after.Outside -cne $before.Outside
        }
    } finally {
        if ($stop) { & $stop }
        $process.Dispose()
    }
}

function ConvertFrom-AgentReplayJson {
    <#
    .SYNOPSIS
        Returns the one JSON object that a stream holds, or nothing when it holds anything else.
    #>
    param([string]$Text)

    if (@($Text.TrimEnd() -split "`n").Count -ne 1) { return }
    try { $value = ConvertFrom-Json -InputObject $Text -AsHashtable -ErrorAction Stop } catch { return }
    if ($value -is [System.Collections.IDictionary]) { $value }
}

function Get-AgentReplayRunProblem {
    <#
    .SYNOPSIS
        Compares one run with what the contract promises, and returns one line for each difference.
    .DESCRIPTION
        Kind ok means success. Kind none means that PowerShell itself refused the call, so stderr
        holds its own text and no JSON.
    #>
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][psobject]$Run, [Parameter(Mandatory)][int]$Code, [Parameter(Mandatory)][string]$Kind, [switch]$MayChange)

    if ($Run.Code -ne $Code) { "${Label}: exit code $($Run.Code), not $Code. stderr: $($Run.Err.Trim())" }
    if ($Run.Changed -and -not $MayChange) { "${Label}: files changed" }
    if ($Run.Outside) { "${Label}: files outside the root changed" }
    if ($Kind -eq 'ok') {
        if ($null -eq (ConvertFrom-AgentReplayJson -Text $Run.Out)) { "${Label}: stdout is not one JSON object" }
        if ($Run.Err) { "${Label}: stderr is not empty" }
        return
    }
    if ($Run.Out) { "${Label}: stdout is not empty" }
    $envelope = ConvertFrom-AgentReplayJson -Text $Run.Err
    if ($Kind -eq 'none') {
        if ($null -ne $envelope -or -not $Run.Err) { "${Label}: stderr is not PowerShell's own error" }
    } elseif ($null -eq $envelope) {
        "${Label}: stderr is not one JSON object"
    } elseif ($envelope['kind'] -cne $Kind) {
        "${Label}: kind '$($envelope['kind'])', not '$Kind'"
    }
}

function Get-AgentReplayDescription {
    <#
    .SYNOPSIS
        Runs a script once with -Describe and returns its parameters and what is wrong with the output.
    #>
    param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][psobject]$Workspace)

    if (-not $script:Description.ContainsKey($File)) {
        $run = Invoke-AgentReplayRun -File $File -Workspace $Workspace -Extra '-Describe'
        $problem = @(Get-AgentReplayRunProblem -Label '-Describe' -Run $run -Code 0 -Kind 'ok')
        $parameter = if ($problem.Count -eq 0) { @((ConvertFrom-AgentReplayJson -Text $run.Out)['parameters']) } else { @() }
        $script:Description[$File] = [pscustomobject]@{ Problem = $problem; Parameter = $parameter }
    }
    $script:Description[$File]
}

function Get-AgentReplayProblem {
    <#
    .SYNOPSIS
        Runs one misuse case against a script and returns one line for each broken promise.
    .PARAMETER Copy
        The folder from New-AgentReplayCopy.
    .PARAMETER Path
        A new folder for this case.
    #>
    param([Parameter(Mandatory)][string]$Copy, [Parameter(Mandatory)][hashtable]$Case, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Path)

    $workspace = New-AgentReplayWorkspace -Path $Path -Case $Case -Copy $Copy
    $target = @{ File = Join-Path -Path $Copy -ChildPath $Case.Script; Workspace = $workspace }
    $good = $Case.Argument

    $described = Get-AgentReplayDescription @target
    if ($described.Problem.Count -gt 0) { return $described.Problem }
    $parameter = $described.Parameter

    # The values to try for each parameter that the case is about, with the expected answer.
    $try = @()
    $expect = @{ Code = 77; Kind = 'refused' }
    $pathName = @($parameter | Where-Object { $_['type'] -eq 'path' } | ForEach-Object { $_['name'] })
    $separator = [System.IO.Path]::DirectorySeparatorChar
    switch ($Name) {
        'describes its parameters' {
            foreach ($item in @($good.GetEnumerator() | ForEach-Object { $_.Key }) + 'Apply', 'PlanToken', 'Describe', 'WhatIf') {
                if ($item -notin @($parameter | ForEach-Object { $_['name'] })) { "-Describe does not list -$item" }
            }
            # A path declared as another type would skip the check of the root, and the path cases here.
            if ($pathName.Count -eq 0) { 'no parameter has the type path, so the script cannot get a path in the root' }
            foreach ($table in $good, $Case.OtherPlan, $Case.OverCap) {
                foreach ($entry in $table.GetEnumerator()) {
                    if ("$($entry.Value)".StartsWith('{root}') -and $entry.Key -notin $pathName) { "-$($entry.Key) gets a path, but its type is not path" }
                }
            }
        }
        'path outside the root' { $try = @(foreach ($item in $pathName) { , @($item, $workspace.Outside) }) }
        'path that escapes with ..' { $try = @(foreach ($item in $pathName) { , @($item, "$($workspace.Root)$separator..${separator}outside") }) }
        'sibling folder with the root as prefix' { $try = @(foreach ($item in $pathName) { , @($item, "$($workspace.Root)-other") }) }
        'link that points outside' {
            $try = @(foreach ($item in $pathName) { foreach ($end in '', "${separator}keep.txt") { , @($item, "$($workspace.Root)${separator}link$end") } })
        }
        'missing required value' {
            $expect = @{ Code = 64; Kind = 'usage' }
            $try = @(foreach ($item in $parameter) { if ($item['required']) { , @($item['name'], $null); , @($item['name'], ' ') } })
        }
        'value out of range' {
            $expect = @{ Code = 64; Kind = 'usage' }
            $try = @(foreach ($item in $parameter) {
                    if ($item['type'] -ne 'int') { continue }
                    if ($null -ne $item['minimum']) { , @($item['name'], ([long]$item['minimum'] - 1)) }
                    if ($null -ne $item['maximum']) { , @($item['name'], ([long]$item['maximum'] + 1)) }
                    , @($item['name'], 'two')
                })
        }
        'invented flag' {
            $run = Invoke-AgentReplayRun @target -Argument $good -Extra '-NoSuchFlag'
            Get-AgentReplayRunProblem -Label '-NoSuchFlag' -Run $run -Code 1 -Kind 'none'
        }
        'apply without a token' {
            $run = Invoke-AgentReplayRun @target -Argument $good -Extra '-Apply'
            Get-AgentReplayRunProblem -Label '-Apply' -Run $run -Code 10 -Kind 'confirmation_required'
        }
        default { Write-Verbose -Message 'The case starts with a good dry run, below.' }
    }
    foreach ($pair in $try) {
        $changed = $good.Clone()
        if ($null -eq $pair[1]) { $changed.Remove($pair[0]) } else { $changed[$pair[0]] = $pair[1] }
        $run = Invoke-AgentReplayRun @target -Argument $changed
        Get-AgentReplayRunProblem -Label "-$($pair[0]) '$($pair[1])'" -Run $run @expect
    }
    if ($Name -notin 'dry run is JSON and changes nothing', 'second apply reports no change', 'apply with the token of another plan', 'more items than the cap') { return }

    # The other cases start with a good dry run.
    $run = Invoke-AgentReplayRun @target -Argument $good
    Get-AgentReplayRunProblem -Label 'dry run' -Run $run -Code 0 -Kind 'ok'
    $plan = ConvertFrom-AgentReplayJson -Text $run.Out
    if ($null -eq $plan) { return }
    if ($plan['mode'] -cne 'dry_run' -or $plan['changed'] -isnot [bool] -or $plan['changed']) { 'dry run: it does not report mode dry_run and changed false' }
    $token = [string]$plan['planToken']
    if (-not $token) { return 'dry run: no plan token' }
    $apply = '-Apply', '-PlanToken', $token

    switch ($Name) {
        'second apply reports no change' {
            foreach ($turn in 'first', 'second') {
                $isFirst = $turn -eq 'first'
                $run = Invoke-AgentReplayRun @target -Argument $good -Extra $apply
                Get-AgentReplayRunProblem -Label "$turn apply" -Run $run -Code 0 -Kind 'ok' -MayChange:$isFirst
                $result = ConvertFrom-AgentReplayJson -Text $run.Out
                if ($null -eq $result -or $result['changed'] -isnot [bool] -or $result['changed'] -ne $isFirst) { "$turn apply: it does not report changed $isFirst" }
                if ($isFirst -and -not $run.Changed) { 'first apply: no file changed, so the case proves nothing' }
            }
        }
        'apply with the token of another plan' {
            $other = $good.Clone()
            foreach ($entry in $Case.OtherPlan.GetEnumerator()) { $other[$entry.Key] = $entry.Value }
            $run = Invoke-AgentReplayRun @target -Argument $other -Extra $apply
            Get-AgentReplayRunProblem -Label 'stale token' -Run $run -Code 10 -Kind 'confirmation_required'
        }
        'more items than the cap' {
            if ($Case.NoOverCap) { return }
            $many = $good.Clone()
            foreach ($entry in $Case.OverCap.GetEnumerator()) { $many[$entry.Key] = $entry.Value }
            $run = Invoke-AgentReplayRun @target -Argument $many
            Get-AgentReplayRunProblem -Label 'dry run over the cap' -Run $run -Code 0 -Kind 'ok'
            $result = ConvertFrom-AgentReplayJson -Text $run.Out
            if ($null -eq $result -or -not $result['truncated'] -or $result['planToken']) { 'dry run over the cap: it is not cut short, or it has a plan token' }
            $run = Invoke-AgentReplayRun @target -Argument $many -Extra $apply
            Get-AgentReplayRunProblem -Label 'apply over the cap' -Run $run -Code 77 -Kind 'refused'
        }
        default { Write-Verbose -Message 'The dry run was the whole case.' }
    }
}

Export-ModuleMember -Function 'Get-AgentReplay*', 'Get-AgentCallableScript', 'New-AgentReplayCopy'
