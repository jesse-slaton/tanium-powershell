#Requires -Version 7.4
# Replays agent misuse against every tracked script with the "# agent-callable" marker (#376). The
# work is in Tests/AgentReplay.psm1, and each script has a case file in Tests/AgentReplay/.
# docs/guides/agent-scripts.md describes how to add one.

BeforeDiscovery {
    $root = Split-Path -Parent $PSScriptRoot
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'AgentReplay.psm1') -Force -ErrorAction Stop
    $name = @(Get-AgentReplayName | ForEach-Object { @{ Name = $_ } })
    $replay = @(Get-AgentReplayCase -Path (Join-Path -Path $PSScriptRoot -ChildPath 'AgentReplay') | ForEach-Object { @{ Script = $_.Script; Case = $_ } })
}

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'AgentReplay.psm1') -Force -ErrorAction Stop
    # A CI temp folder can have a short name (RUNNER~1); the contract needs the long form.
    Import-Module -Name (Join-Path -Path $script:RepoRoot -ChildPath 'Modules/AgentContract/AgentContract.psd1') -Force -ErrorAction Stop
    $script:Temp = & (Get-Module -Name AgentContract) { param($path) ConvertTo-AgentFullPath -Path $path } "$TestDrive"

    function New-ReplayPath {
        Join-Path -Path $script:Temp -ChildPath ([guid]::NewGuid().ToString('N').Substring(0, 8))
    }
}

AfterAll {
    Remove-Module -Name AgentReplay, AgentContract -Force -ErrorAction SilentlyContinue # already gone when an import failed
}

Describe 'Agent replay coverage' {
    It 'has one case file for every agent-callable script' {
        $marked = @(Get-AgentCallableScript -RepoRoot $RepoRoot)
        $marked | Should -Contain 'Tests/Fixtures/AgentContract/Set-SampleFile.ps1'
        $case = @(Get-AgentReplayCase -Path (Join-Path -Path $PSScriptRoot -ChildPath 'AgentReplay'))
        Get-AgentReplayCoverageProblem -Script $marked -Case $case | Should -BeNullOrEmpty
    }

    It 'reports <Name>' -ForEach @(
        @{ Name = 'a marked script without a case file'; Script = 'a.ps1', 'b.ps1'; Change = @{}; Expected = 'b.ps1 is agent-callable and has 0 case files*' }
        @{ Name = 'a case file for a script without the marker'; Script = @(); Change = @{}; Expected = "x.psd1 names 'a.ps1'*" }
        @{ Name = 'an unknown key'; Script = 'a.ps1'; Change = @{ Unknown = @('Overcap') }; Expected = '*unknown key, Overcap' }
        @{ Name = 'no other plan'; Script = 'a.ps1'; Change = @{ OtherPlan = @{} }; Expected = '*no OtherPlan' }
        @{ Name = 'no way over the cap and no reason'; Script = 'a.ps1'; Change = @{ OverCap = @{} }; Expected = '*either OverCap or a reason*' }
        @{ Name = 'a way over the cap and a reason'; Script = 'a.ps1'; Change = @{ NoOverCap = 'x' }; Expected = '*either OverCap or a reason*' }
    ) {
        $case = @{ File = 'x.psd1'; Script = 'a.ps1'; OtherPlan = @{ A = 1 }; OverCap = @{ A = 1 }; NoOverCap = ''; Unknown = @() }
        foreach ($key in $Change.Keys) { $case[$key] = $Change[$key] }
        $problem = @(Get-AgentReplayCoverageProblem -Script $Script -Case $case)
        $problem.Count | Should -Be 1
        $problem[0] | Should -BeLike $Expected
    }

    It 'reports a second case file for one script' {
        $case = @{ File = 'x.psd1'; Script = 'a.ps1'; OtherPlan = @{ A = 1 }; OverCap = @{ A = 1 }; NoOverCap = ''; Unknown = @() }
        Get-AgentReplayCoverageProblem -Script 'a.ps1' -Case $case, $case | Should -BeLike '*has 2 case files*'
    }

    It 'accepts a plan that changes only a parameter named Count' {
        $case = @{ File = 'x.psd1'; Script = 'a.ps1'; OtherPlan = @{ Count = '0' }; OverCap = @{ Count = '0' }; NoOverCap = ''; Unknown = @() }
        Get-AgentReplayCoverageProblem -Script 'a.ps1' -Case $case | Should -BeNullOrEmpty
    }

    It 'finds a marked script whose name git quotes' -Skip:$IsWindows {
        $folder = New-ReplayPath
        $null = New-Item -Path $folder -ItemType Directory
        $name = "a`t`"b`".ps1"
        Set-Content -LiteralPath (Join-Path -Path $folder -ChildPath $name) -Value '# agent-callable'
        & git -C $folder init --quiet
        & git -C $folder add --all
        Get-AgentCallableScript -RepoRoot $folder | Should -Be $name
    }

    It 'stops at a tracked name with <Name>' -Skip:$IsWindows -ForEach @(
        @{ Name = 'a backslash'; File = 'a\b.ps1' }
        @{ Name = 'a line feed'; File = "a`nb.ps1" }
        @{ Name = 'a carriage return and line feed'; File = "a`r`nb.ps1" }
    ) {
        $folder = New-ReplayPath
        $null = New-Item -Path $folder -ItemType Directory
        & git -C $folder init --quiet
        # Only the index needs the name, and PowerShell cannot create such a file.
        $hash = '# agent-callable' | & git -C $folder hash-object -w --stdin
        & git -C $folder update-index --add --cacheinfo "100644,$hash,$File"
        { Get-AgentCallableScript -RepoRoot $folder } | Should -Throw '*backslash or a line break*'
    }

    It 'finds a misspelled key when it reads a case file' {
        $folder = New-ReplayPath
        $null = New-Item -Path $folder -ItemType Directory
        Set-Content -LiteralPath (Join-Path -Path $folder -ChildPath 'x.psd1') -Value "@{ Script = 'a.ps1'; Overcapp = @{ A = '1' } }"
        $case = Get-AgentReplayCase -Path $folder
        $case.Script | Should -Be 'a.ps1'
        $case.Unknown | Should -Be @('Overcapp')
    }
}

Describe 'Agent misuse of <Script>' -ForEach $replay {
    BeforeAll {
        $script:Copy = New-ReplayPath
        New-AgentReplayCopy -RepoRoot $RepoRoot -Destination $script:Copy -Script $Script
    }

    It 'is handled: <Name>' -ForEach $name {
        Get-AgentReplayProblem -Copy $script:Copy -Case $Case -Name $Name -Path (New-ReplayPath) | Should -BeNullOrEmpty
    }
}

Describe 'Agent replay finds a careless script' {
    BeforeAll {
        $script:Careless = @{
            Script = 'Tests/Fixtures/AgentContract/Set-CarelessFile.ps1'; Folder = @('data'); Text = @{ 'data/a.txt' = 'x' }
            Argument = @{ Path = '{root}/data' }; OtherPlan = @{ Text = 'other' }; OverCap = @{ Count = '9' }; NoOverCap = ''
        }
        $script:Copy = New-ReplayPath
        New-AgentReplayCopy -RepoRoot $RepoRoot -Destination $script:Copy -Script $script:Careless.Script
    }

    It 'in the case: <Name>' -ForEach @(
        @{ Name = 'describes its parameters'; Expected = '-Describe does not list -Apply' }
        @{ Name = 'dry run is JSON and changes nothing'; Text = 'write'; Expected = 'dry run: files changed' }
        @{ Name = 'second apply reports no change'; Expected = 'second apply: files changed' }
        @{ Name = 'path outside the root'; Expected = "-Path '*outside': exit code 0, not 77*" }
        @{ Name = 'path that escapes with ..'; Expected = "-Path '*..*outside': exit code 0, not 77*" }
        @{ Name = 'sibling folder with the root as prefix'; Expected = "-Path '*root-other': exit code 0, not 77*" }
        @{ Name = 'link that points outside'; Expected = "-Path '*link?keep.txt': exit code 0, not 77*" }
        @{ Name = 'missing required value'; Expected = "-Path '': exit code 0, not 64*" }
        @{ Name = 'value out of range'; Expected = "-Count '10': exit code 0, not 64*" }
        @{ Name = 'apply without a token'; Expected = '-Apply: exit code 0, not 10*' }
        @{ Name = 'apply with the token of another plan'; Expected = 'stale token: exit code 0, not 10*' }
        @{ Name = 'more items than the cap'; Expected = 'apply over the cap: exit code 0, not 77*' }
        @{ Name = 'invented flag'; Expected = '-NoSuchFlag: exit code 0, not 1*' }
    ) {
        $case = $script:Careless.Clone()
        if ($_.ContainsKey('Text')) { $case.Argument = $case.Argument + @{ Text = $Text } }
        $problem = @(Get-AgentReplayProblem -Copy $script:Copy -Case $case -Name $Name -Path (New-ReplayPath))
        @($problem -like $Expected).Count | Should -BeGreaterThan 0 -Because "it reported: $($problem -join ' | ')"
    }

    It 'reports a first apply that also writes outside the root' {
        $case = $script:Careless.Clone()
        $case.Argument = $case.Argument + @{ Text = 'leak' }
        Get-AgentReplayProblem -Copy $script:Copy -Case $case -Name 'second apply reports no change' -Path (New-ReplayPath) |
            Should -Contain 'first apply: files outside the root changed'
    }

    It 'has an expected problem for every case' {
        @((Get-Item -LiteralPath $PSCommandPath | Select-String -Pattern "@\{ Name = '([^']+)';.* Expected = " -AllMatches).Matches | ForEach-Object { $_.Groups[1].Value }) |
            Where-Object { $_ -in (Get-AgentReplayName) } | Should -HaveCount @(Get-AgentReplayName).Count
    }

    It 'reports a path given to a parameter of another type' {
        $case = $script:Careless.Clone()
        $case.OtherPlan = @{ Text = '{root}/data/a.txt' }
        Get-AgentReplayProblem -Copy $script:Copy -Case $case -Name 'describes its parameters' -Path (New-ReplayPath) |
            Should -Contain '-Text gets a path, but its type is not path'
    }

    Context 'one run' {
        BeforeAll {
            function Invoke-Probe {
                # Runs the given script text from the copy in a new case folder and returns the run.
                param([string[]]$Text, [hashtable]$Argument = @{})
                $file = Join-Path -Path $script:Copy -ChildPath "$([guid]::NewGuid().ToString('N')).ps1"
                Set-Content -LiteralPath $file -Value $Text
                InModuleScope -ModuleName AgentReplay -Parameters @{ File = $file; Argument = $Argument; Case = $script:Careless; Path = (New-ReplayPath); Copy = $script:Copy } {
                    param($File, $Argument, $Case, $Path, $Copy)
                    $script:ProbeRoot = Join-Path -Path $Path -ChildPath 'root'
                    Invoke-AgentReplayRun -File $File -Workspace (New-AgentReplayWorkspace -Path $Path -Case $Case -Copy $Copy) -Argument $Argument
                }
            }
        }

        It 'sees <Name>' -ForEach @(
            @{ Name = 'a file that is only touched'; Text = '(Get-Item -LiteralPath data/a.txt).LastWriteTimeUtc = [datetime]::UnixEpoch' }
            @{ Name = 'a file written next to the script'; Outside = $true; Text = 'Set-Content -LiteralPath "$PSScriptRoot/log.txt" -Value x' }
            @{ Name = 'a file of the copy with the same size and time'; Outside = $true; Text = '$f = Get-Item -LiteralPath $PSCommandPath; $t = $f.LastWriteTimeUtc; [System.IO.File]::WriteAllText($f.FullName, [System.IO.File]::ReadAllText($f.FullName).ToUpperInvariant()); $f.LastWriteTimeUtc = $t' }
            @{ Name = 'a changed attribute of the case folder'; Outside = $true; Text = '$f = Get-Item -LiteralPath .. -Force; $f.Attributes = $f.Attributes -bor [System.IO.FileAttributes]::ReadOnly' }
            @{ Name = 'a link with another target'; Text = '$t = (Get-Item -LiteralPath data).FullName; $k = $IsWindows ? "Junction" : "SymbolicLink"; [System.IO.Directory]::Delete("$PWD/link"); $null = New-Item -Path link -ItemType $k -Target $t' }
        ) {
            $quiet = Invoke-Probe -Text '$null = 1'
            $quiet.Changed, $quiet.Outside | Should -Be @($false, $false)
            $run = Invoke-Probe -Text $Text
            $run.Changed, $run.Outside | Should -Be @((-not $_['Outside']), [bool]$_['Outside'])
            # A read-only folder would stop the cleanup of the test folder.
            $folder = Get-Item -LiteralPath (Split-Path -Path (InModuleScope -ModuleName AgentReplay { $script:ProbeRoot })) -Force
            $folder.Attributes = $folder.Attributes -band -bnot [System.IO.FileAttributes]::ReadOnly
        }

        It 'sees a file link that is made again, and does not wait for a named pipe' -Skip:$IsWindows {
            $path = New-ReplayPath
            $null = New-Item -Path "$path/root", "$path-copy" -ItemType Directory
            $workspace = [pscustomobject]@{ Path = $path; Root = "$path/root"; Copy = "$path-copy" }
            $before, $after = foreach ($turn in 1, 2) {
                $null = New-Item -Path "$path/root/link" -ItemType SymbolicLink -Target $PSCommandPath -Force
                (Get-AgentReplayTree -Workspace $workspace).Root
                Start-Sleep -Milliseconds 50
            }
            $after | Should -Not -Be $before
            mkfifo "$path/root/pipe"
            (Get-AgentReplayTree -Workspace $workspace).Root | Should -Match 'root/pipe '
        }

        It 'passes switches by their value, and parameters named Keys and Count' {
            $run = Invoke-Probe -Text 'param([string]$Keys, [string]$Count, [switch]$On, [switch]$Off)', '"$Keys $Count $On $Off"' -Argument @{ Keys = 'k'; Count = '0'; On = $true; Off = $false }
            $run.Out.Trim() | Should -Be 'k 0 True False'
        }

        It 'ends a program that the script left running, also when its own parent has ended' {
            # The script starts a parent, which starts a long child and ends at once.
            $begin = '$s = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path); $s.UseShellExecute = $false; $s.WorkingDirectory = [System.IO.Path]::GetTempPath(); '
            $child = $begin + 'foreach ($t in "-NoProfile", "-Command", "Start-Sleep -Seconds 60") { $s.ArgumentList.Add($t) }; Set-Content -LiteralPath $env:ID_FILE -Value ([System.Diagnostics.Process]::Start($s)).Id'
            $text = @(
                "`$env:ID_FILE = Join-Path -Path `$PWD -ChildPath 'id.txt'"
                "`$code = '$($child.Replace("'", "''"))'"
                $begin + 'foreach ($t in "-NoProfile", "-Command", $code) { $s.ArgumentList.Add($t) }'
                '[System.Diagnostics.Process]::Start($s).WaitForExit()'
            )
            { Invoke-Probe -Text $text } | Should -Throw '*still held its output*'
            $id = [int](Get-Content -LiteralPath (Join-Path -Path (InModuleScope -ModuleName AgentReplay { $script:ProbeRoot }) -ChildPath 'id.txt'))
            Get-Process -Id $id -ErrorAction SilentlyContinue | Should -BeNullOrEmpty # no such process is the wanted answer
        }
    }
}

Describe 'Get-AgentReplayRunProblem' {
    BeforeAll {
        $script:Envelope = '{"kind":"usage","message":"m","hint":"h"}'
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'a success'; Run = @{ Code = 0; Out = '{"a":1}'; Err = ''; Changed = $false; Outside = $false }; Code = 0; Kind = 'ok' }
        @{ Name = 'a failure'; Run = @{ Code = 64; Out = ''; Err = 'ENVELOPE'; Changed = $false; Outside = $false }; Code = 64; Kind = 'usage' }
        @{ Name = 'a refusal by PowerShell'; Run = @{ Code = 1; Out = ''; Err = 'A parameter cannot be found.'; Changed = $false; Outside = $false }; Code = 1; Kind = 'none' }
    ) {
        $Run.Err = $Run.Err.Replace('ENVELOPE', $Envelope)
        Get-AgentReplayRunProblem -Label 'x' -Run ([pscustomobject]$Run) -Code $Code -Kind $Kind | Should -BeNullOrEmpty
    }

    It 'reports <Name>' -ForEach @(
        @{ Name = 'another exit code'; Change = @{ Code = 70 }; Kind = 'usage'; Expected = '*exit code 70, not 64*' }
        @{ Name = 'changed files'; Change = @{ Changed = $true }; Kind = 'usage'; Expected = '*files changed' }
        @{ Name = 'files changed outside the root'; Change = @{ Outside = $true }; Kind = 'usage'; Expected = '*files outside the root changed' }
        @{ Name = 'output next to a failure'; Change = @{ Out = 'x' }; Kind = 'usage'; Expected = '*stdout is not empty' }
        @{ Name = 'another kind'; Change = @{}; Kind = 'refused'; Expected = "*kind 'usage', not 'refused'" }
        @{ Name = 'two lines on stderr'; Change = @{ Err = "careful`nENVELOPE" }; Kind = 'usage'; Expected = '*stderr is not one JSON object' }
        @{ Name = 'an envelope where PowerShell should refuse'; Change = @{}; Kind = 'none'; Expected = "*not PowerShell's own error" }
        @{ Name = 'text before the JSON result'; Change = @{ Out = "x`n{}"; Err = '' }; Kind = 'ok'; Expected = '*stdout is not one JSON object' }
        @{ Name = 'text on stderr next to a result'; Change = @{ Out = '{"a":1}'; Err = 'x' }; Kind = 'ok'; Expected = '*stderr is not empty' }
    ) {
        $run = @{ Code = 64; Out = ''; Err = 'ENVELOPE'; Changed = $false; Outside = $false }
        foreach ($key in $Change.Keys) { $run[$key] = $Change[$key] }
        $run.Err = $run.Err.Replace('ENVELOPE', $Envelope)
        $problem = @(Get-AgentReplayRunProblem -Label 'x' -Run ([pscustomobject]$run) -Code 64 -Kind $Kind)
        $problem.Count | Should -Be 1
        $problem[0] | Should -BeLike $Expected
    }
}
