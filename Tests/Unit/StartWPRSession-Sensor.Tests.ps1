#Requires -Version 5.1
# Pester tests for Packages/System/StartWPRSession-Sensor.ps1

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path -Name 'Get-WprLogDirectory')

    # A stand-in for the process object Start-Process -PassThru returns. -NotExited models a
    # wpr.exe that has not exited (so its outcome is unknown); WaitForExit reports HasExited.
    # -ExitsAfterWaits n models a slow start: the process has not exited until WaitForExit has
    # been called n times, and then exits with -FinalExitCode. -WaitThrows makes WaitForExit
    # throw. Kill counts into $global:WprFakeKillCalls, which every test expects to stay 0: the
    # start process is never killed.
    function New-FakeWprProcess {
        param(
            [int]$ExitCode = 0,
            [switch]$NotExited,
            [int]$ExitsAfterWaits = 0,
            [int]$FinalExitCode = 0,
            [switch]$WaitThrows
        )
        $pending = $NotExited -or ($ExitsAfterWaits -gt 0)
        $process = [pscustomobject]@{
            Id = 42
            Handle = [IntPtr]::Zero
            HasExited = (-not $pending)
            ExitCode = $(if ($pending) { $null } else { $ExitCode })
            WaitCalls = 0
            ExitsAfterWaits = $ExitsAfterWaits
            FinalExitCode = $FinalExitCode
            WaitThrows = [bool]$WaitThrows
        }
        $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
            param($Milliseconds)
            $this.WaitCalls++
            if ($this.WaitThrows) { throw 'wait failed' }
            if (-not $this.HasExited -and $this.ExitsAfterWaits -gt 0 -and $this.WaitCalls -ge $this.ExitsAfterWaits) {
                $this.HasExited = $true
                $this.ExitCode = $this.FinalExitCode
            }
            $this.HasExited
        }
        $process | Add-Member -MemberType ScriptMethod -Name Kill -Value { $global:WprFakeKillCalls++ }
        $process
    }

    # Redefines InvokeWPRSession with every $PSCmdlet.ShouldProcess call routed to a gate object
    # that declines the listed actions. A -Confirm prompt cannot be answered in a non-interactive
    # test, and a declined prompt (unlike -WhatIf) leaves $WhatIfPreference false. Dot-source the
    # result in the It block. The body of the function is otherwise the script's own text.
    function Get-DecliningInvokeWPRSession {
        param([string[]]$Decline)
        $script:ShouldProcessGate = [pscustomobject]@{ Declined = $Decline }
        $script:ShouldProcessGate | Add-Member -MemberType ScriptMethod -Name ShouldProcess -Value {
            param($Target, $Action)
            $this.Declined -notcontains $Action
        }
        $body = (Get-Command InvokeWPRSession -CommandType Function).Definition
        $text = "function InvokeWPRSession {`n$body`n}"
        [scriptblock]::Create($text.Replace('$PSCmdlet.ShouldProcess(', '$script:ShouldProcessGate.ShouldProcess('))
    }
}

Describe 'StartWPRSession-Sensor.ps1' {
    It 'is an advanced script, so -Verbose is a real parameter' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        $attributes = @($ast.ParamBlock.Attributes | ForEach-Object { $_.TypeName.Name })
        $attributes | Should -Contain 'CmdletBinding'
    }

    It 'declares SupportsShouldProcess, so -WhatIf and -Confirm work' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        $binding = @($ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
        $binding.Count | Should -Be 1
        $supports = @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'SupportsShouldProcess' })
        $supports.Count | Should -Be 1
        $supports[0].Argument.Extent.Text | Should -Be '$true'
    }

    It 'gates the wpr start, stop and cancel actions, and the error log, with ShouldProcess' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        $actions = foreach ($call in $ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                    $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                    $node.Member.Value -eq 'ShouldProcess'
                }, $true)) {
            $actionArg = $call.Arguments[1]
            if ($actionArg -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                $actionArg.Value
            }
        }
        $actions | Should -Contain 'Start WPR recording'
        $actions | Should -Contain 'Stop WPR recording'
        $actions | Should -Contain 'Cancel WPR recording'
        $actions | Should -Contain 'Write error log'
    }

    It 'exits 1 when the run failed and 0 otherwise, initializing the flag false at the top level' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        $top = @($ast.EndBlock.Statements)

        # The failure flag is initialized false at the top level, before the body runs.
        $flagInit = @($top | Where-Object {
                $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $_.Left.Extent.Text -eq '$script:WprSessionFailed' -and
                $_.Right.Extent.Text -eq '$false'
            })
        $flagInit.Count | Should -Be 1

        # A failed run (flag set) reaches exit 1.
        $failedBranch = @($top | Where-Object {
                $_ -is [System.Management.Automation.Language.IfStatementAst] -and
                $_.Clauses[0].Item1.Extent.Text -eq '$script:WprSessionFailed'
            })
        $failedBranch.Count | Should -Be 1
        $failedExit = @($failedBranch[0].Clauses[0].Item2.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.ExitStatementAst] -and $_.Extent.Text -eq 'exit 1'
            })
        $failedExit.Count | Should -Be 1

        # A successful run falls through to exit 0.
        $successExit = @($top | Where-Object {
                $_ -is [System.Management.Automation.Language.ExitStatementAst] -and $_.Extent.Text -eq 'exit 0'
            })
        $successExit.Count | Should -Be 1
    }
}

Describe 'ConvertTo-Seconds' {
    It 'converts <Duration> to <Expected> seconds' -ForEach @(
        @{ Duration = '5m'; Expected = 300 }
        @{ Duration = '300s'; Expected = 300 }
        @{ Duration = '2h'; Expected = 7200 }
        @{ Duration = '1h30m'; Expected = 5400 }
        @{ Duration = '1h30m15s'; Expected = 5415 }
        @{ Duration = '10m30s'; Expected = 630 }
        @{ Duration = '1H 5M'; Expected = 3900 }
        @{ Duration = '5min'; Expected = 300 }
        @{ Duration = '5mins'; Expected = 300 }
        @{ Duration = '10minutes'; Expected = 600 }
        @{ Duration = '1minute'; Expected = 60 }
        @{ Duration = '30sec'; Expected = 30 }
        @{ Duration = '30secs'; Expected = 30 }
        @{ Duration = '45seconds'; Expected = 45 }
        @{ Duration = '1hr'; Expected = 3600 }
        @{ Duration = '2hrs'; Expected = 7200 }
        @{ Duration = '1hour'; Expected = 3600 }
        @{ Duration = '2hours'; Expected = 7200 }
        @{ Duration = '1 hour 30 min'; Expected = 5400 }
        @{ Duration = '1HR30MIN15SEC'; Expected = 5415 }
    ) {
        ConvertTo-Seconds -InputDuration $Duration | Should -Be $Expected
    }

    It 'rejects <Duration>' -ForEach @(
        @{ Duration = 'soon' }
        @{ Duration = '90' }
        @{ Duration = 'x5m' }
        @{ Duration = '' }
        @{ Duration = '1.5h' }
        @{ Duration = '-5m' }
        @{ Duration = '5' }
        @{ Duration = '1h30' }
        @{ Duration = '5ms' }
        @{ Duration = '5mx' }
        @{ Duration = '5 minutesx' }
        @{ Duration = 'PT5M' }
    ) {
        { ConvertTo-Seconds -InputDuration $Duration } | Should -Throw '*Invalid duration format*'
    }

    It 'rejects a duration longer than Start-Sleep supports: <Duration>' -ForEach @(
        @{ Duration = '2147484s' }
        @{ Duration = '597h' }
    ) {
        { ConvertTo-Seconds -InputDuration $Duration } | Should -Throw '*too long*'
    }
}

Describe 'InvokeWPRSession' {
    BeforeEach {
        $global:WprFakeKillCalls = 0
        Mock New-WprInstanceName { 'TaniumWprTest' }
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        Mock Wait-Process { } -RemoveParameterType InputObject
        # Invoke-Wpr returns the wpr.exe exit code.
        Mock Invoke-Wpr { 0 }
    }

    AfterEach {
        # The start process is never killed.
        $global:WprFakeKillCalls | Should -Be 0
    }

    It 'starts the profile at Light level and stops into the output file' {
        Mock Start-Sleep { }
        $output = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5
        $output | Should -Contain 'ETL file saved to C:\ETLs\pc.etl.'
        # The "stopped" message reports the wpr -stop exit code, not the wpr -start exit code.
        $output | Should -Contain 'WPR recording has stopped (wpr -stop exit code 0).'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -eq '-start CPU.light -filemode -instancename TaniumWprTest' -and $PassThru -and -not $Wait }
        Should -Invoke Wait-Process -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList[0] -eq '-stop' -and $ArgumentList[1] -eq 'C:\ETLs\pc.etl' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
    }

    It 'records at Verbose level when verbose output is on' {
        Mock Start-Sleep { }
        $VerbosePreference = 'Continue'
        $null = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 4>$null
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -eq '-start CPU.verbose -filemode -instancename TaniumWprTest' }
    }

    It 'cancels the trace when stopped during the recording' {
        # A throw from Start-Sleep stands in for Ctrl+C or a stopped pipeline mid-sleep.
        Mock Start-Sleep { throw 'stopped' }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
    }

    It 'leaves the trace alone when wpr -start fails' {
        # A nonzero start exit (for example, not elevated, or another trace blocking the start).
        # No HRESULT meaning is relied on: the script reads only zero versus nonzero.
        Mock Start-Process { New-FakeWprProcess -ExitCode -984076287 }
        Mock Start-Sleep { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*-start CPU.light -filemode -instancename TaniumWprTest failed with exit code -984076287*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'never cancels an unrelated trace when wpr -start fails, and does not warn' {
        Mock Start-Process { New-FakeWprProcess -ExitCode -984076287 }
        Mock Start-Sleep { }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*failed with exit code*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'cancels only its own named instance when interrupted during wpr -start and wpr -start exited 0' {
        # wpr.exe exits 0 (it started the trace) after the stop landed: the named trace exists.
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
        Should -Invoke Start-Sleep -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'settles a slow wpr -start inside the bounded wait with one named cancel and no warning' {
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitsAfterWaits 1 -FinalExitCode 0 }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'issues no wpr command and no warning when stopped while wpr -start was running and wpr -start failed' {
        # A failed start with an existing trace: the nonzero exit proves no trace of ours exists.
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitCode -984076287 }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'makes one named cancel attempt and warns with the recovery commands when no process was returned and the cancel fails' {
        Mock Start-Sleep { }
        Mock Start-Process { throw 'stopped' }
        Mock Invoke-Wpr { 1 } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Wait-Process -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 1 -Exactly
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter {
            $Message -like '*could not be confirmed*' -and
            $Message -like '*TaniumWprTest*' -and
            $Message -like '*wpr -status -instancename TaniumWprTest*' -and
            $Message -like '*wpr -cancel -instancename TaniumWprTest*'
        }
    }

    It 'warns nothing when no process was returned and the named cancel succeeds' {
        Mock Start-Sleep { }
        Mock Start-Process { throw 'stopped' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'makes three named cancel attempts, never kills the process, and warns when wpr -start never exits' {
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -NotExited }
        Mock Invoke-Wpr { 1 } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 3 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Invoke-Wpr -Times 3 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*could not be confirmed*not confirmed cancelled*wpr -status -instancename TaniumWprTest*' }
        $global:WprFakeKillCalls | Should -Be 0
    }

    It 'keeps the original error when the caller sets WarningPreference to Stop' {
        # A warning that escalates inside finally would replace the real error, so the cleanup
        # warnings pass -WarningAction Continue.
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -NotExited }
        Mock Invoke-Wpr { 1 } -ParameterFilter { $ArgumentList -contains '-cancel' }
        $savedPreference = $WarningPreference
        $thrown = $null
        try {
            $WarningPreference = 'Stop'
            try { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 }
            catch { $thrown = $_ }
        }
        finally {
            $WarningPreference = $savedPreference
        }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -BeExactly 'stopped'
    }

    It 'closes the slow-start race: a failed first cancel is followed by a second once wpr -start exits 0' {
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitsAfterWaits 2 -FinalExitCode 0 }
        $script:CancelAttempt = 0
        Mock Invoke-Wpr { $script:CancelAttempt++; if ($script:CancelAttempt -eq 1) { 1 } else { 0 } } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 2 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'ends clean without a warning when a failed cancel is followed by a wpr -start that exited nonzero' {
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitsAfterWaits 2 -FinalExitCode 5 }
        Mock Invoke-Wpr { 1 } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'treats a throwing WaitForExit as unknown, attempts a named cancel and lets no error escape the cleanup' {
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -WaitThrows }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'keeps the original error and warns once when the cleanup cancel itself throws' {
        Mock Start-Sleep { throw 'stopped' }
        Mock Invoke-Wpr { throw 'no wpr' } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like 'wpr -cancel -instancename TaniumWprTest failed with an error*' }
    }

    It 'issues no cancel and warns with the named recovery command when the cancel prompt is declined in the indeterminate path' {
        Mock Start-Sleep { }
        Mock Start-Process { throw 'stopped' }
        Mock Write-Warning { }
        . (Get-DecliningInvokeWPRSession -Decline 'Cancel WPR recording')
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like 'wpr -cancel was not confirmed*wpr -cancel -instancename TaniumWprTest*' }
    }

    It 'cancels the trace and claims no ETL file when wpr -stop fails' {
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 3 } -ParameterFilter { $ArgumentList -contains '-stop' }
        $script:output = @()
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 | ForEach-Object { $script:output += $_ } } |
            Should -Throw '*wpr -stop C:\ETLs\pc.etl failed with exit code 3*'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        $script:output | Should -Not -BeLike 'ETL file saved*'
        $script:output | Should -Not -BeLike 'WPR recording has stopped*'
    }

    It 'warns when wpr -cancel fails' {
        Mock Start-Sleep { throw 'stopped' }
        Mock Invoke-Wpr { 1 } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like 'wpr -cancel -instancename TaniumWprTest failed with exit code 1.*' }
    }

    It 'does not warn when wpr -cancel succeeds' {
        Mock Start-Sleep { throw 'stopped' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'throws and starts nothing when the start prompt is declined (not -WhatIf)' {
        Mock Start-Sleep { }
        . (Get-DecliningInvokeWPRSession -Decline 'Start WPR recording')
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*recording was not started*declined*'
        Should -Invoke Start-Process -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'fails the run, cancels its own trace and claims no ETL file when the stop prompt is declined' {
        Mock Start-Sleep { }
        . (Get-DecliningInvokeWPRSession -Decline 'Stop WPR recording')
        $script:output = @()
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 | ForEach-Object { $script:output += $_ } } |
            Should -Throw '*wpr -stop was not confirmed*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
        $script:output | Should -Not -BeLike 'ETL file saved*'
    }

    It 'warns that a trace may still be running when both the stop and the cancel prompts are declined' {
        Mock Start-Sleep { }
        Mock Write-Warning { }
        . (Get-DecliningInvokeWPRSession -Decline 'Stop WPR recording', 'Cancel WPR recording')
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*wpr -stop was not confirmed*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like 'wpr -cancel was not confirmed*' }
    }

    It 'stays quiet and cancels nothing under -WhatIf, unlike a declined prompt' {
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 -WhatIf } | Should -Not -Throw
        Should -Invoke Write-Warning -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'performs nothing under -WhatIf: no recording, no sleep, no stop, no cancel, no progress' {
        Mock Start-Sleep { }
        $output = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 -WhatIf
        @($output).Count | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'prints the instance name before the launch, and not under -WhatIf' {
        Mock Start-Sleep { }
        $output = @(InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5)
        $nameIndex = [array]::IndexOf($output, 'WPR instance name: TaniumWprTest.')
        $nameIndex | Should -BeGreaterOrEqual 0
        $nameIndex | Should -BeLessThan ([array]::IndexOf($output, 'WPR recording has stopped (wpr -stop exit code 0).'))
        $preview = @(InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 -WhatIf)
        $preview.Count | Should -Be 0
    }

    It 'gives the start, the stop and the cancel the same instance name, last, in a successful run and in a failed stop' {
        Mock Start-Sleep { }
        $script:StartArguments = $null
        $script:SeenInstanceNames = @()
        Mock Start-Process { $script:StartArguments = $ArgumentList; New-FakeWprProcess -ExitCode 0 }
        Mock Invoke-Wpr { $script:SeenInstanceNames += $InstanceName; 0 }

        $null = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5
        $script:StartArguments | Should -BeLike '*-instancename TaniumWprTest'
        @($script:SeenInstanceNames) | Should -Be @('TaniumWprTest')

        $script:SeenInstanceNames = @()
        Mock Invoke-Wpr { $script:SeenInstanceNames += $InstanceName; if ($ArgumentList -contains '-stop') { 3 } else { 0 } }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*wpr -stop*failed*'
        @($script:SeenInstanceNames) | Should -Be @('TaniumWprTest', 'TaniumWprTest')
    }

    It 'does not run the cleanup cancel after a successful stop' {
        # $stopped is set as soon as the stop returns 0: a later failure must not cancel a trace
        # that has already ended. Output of the final messages throws here to simulate that.
        Mock Start-Sleep { }
        Mock Write-Output { if ("$InputObject" -like 'WPR recording has stopped*') { throw 'interrupted after stop' } }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'interrupted after stop'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
    }
}

Describe 'New-WprInstanceName' {
    It 'returns TaniumWpr plus 16 lowercase hex characters' {
        New-WprInstanceName | Should -MatchExactly '^TaniumWpr[0-9a-f]{16}$'
    }

    It 'returns a different name on every call' {
        $names = 1..50 | ForEach-Object { New-WprInstanceName }
        @($names | Select-Object -Unique).Count | Should -Be 50
    }

    It 'does not depend on the leading GUID bits, which are a timestamp in a version 7 GUID' {
        # PowerShell 7.5+ New-Guid returns time-ordered GUIDs: two made in the same millisecond share
        # their first 48 bits and differ only in the random tail.
        $script:Guids = [System.Collections.Generic.Queue[string]]::new()
        $script:Guids.Enqueue('01a22d83-14f4-733c-bb38-3fe04d866ca9')
        $script:Guids.Enqueue('01a22d83-14f4-7a11-8c02-52d1e0f7b345')
        Mock New-Guid { [guid]$script:Guids.Dequeue() }
        $first = New-WprInstanceName
        $second = New-WprInstanceName
        $first | Should -Be 'TaniumWprbb383fe04d866ca9'
        $second | Should -Be 'TaniumWpr8c0252d1e0f7b345'
    }
}

Describe 'Get-WprStartOutcome' {
    It 'is Unknown without a process object' {
        Get-WprStartOutcome -Process $null -WaitMilliseconds 10 | Should -Be 'Unknown'
    }

    It 'is Started when the process exited 0' {
        Get-WprStartOutcome -Process (New-FakeWprProcess -ExitCode 0) -WaitMilliseconds 10 | Should -Be 'Started'
    }

    It 'is Failed when the process exited nonzero' {
        Get-WprStartOutcome -Process (New-FakeWprProcess -ExitCode 5) -WaitMilliseconds 10 | Should -Be 'Failed'
    }

    It 'is Unknown when the process has not exited' {
        Get-WprStartOutcome -Process (New-FakeWprProcess -NotExited) -WaitMilliseconds 10 | Should -Be 'Unknown'
    }

    It 'is Unknown when the process exited but its exit code is unreadable' {
        $process = New-FakeWprProcess -ExitCode 0
        $process.ExitCode = $null
        Get-WprStartOutcome -Process $process -WaitMilliseconds 10 | Should -Be 'Unknown'
    }

    It 'is Unknown when WaitForExit throws' {
        Get-WprStartOutcome -Process (New-FakeWprProcess -WaitThrows) -WaitMilliseconds 10 | Should -Be 'Unknown'
    }
}

Describe 'Invoke-Wpr' {
    AfterEach {
        Remove-Item -LiteralPath Function:\global:wpr.exe -ErrorAction SilentlyContinue
    }

    It 'appends -instancename <name> as the last arguments and returns the exit code' {
        # A function shadows the native wpr.exe, so this runs on any platform and never starts WPR.
        $global:WprFakeArgs = $null
        function global:wpr.exe { $global:WprFakeArgs = $args; $global:LASTEXITCODE = 7 }
        $code = Invoke-Wpr -ArgumentList '-stop', 'C:\ETLs\pc.etl' -InstanceName 'TaniumWprTest'
        $code | Should -Be 7
        @($global:WprFakeArgs) | Should -Be @('-stop', 'C:\ETLs\pc.etl', '-instancename', 'TaniumWprTest')
    }

    It 'requires an instance name' {
        (Get-Command Invoke-Wpr).Parameters['InstanceName'].Attributes |
            Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] } |
            ForEach-Object { $_.Mandatory } | Should -Contain $true
    }
}

Describe 'StartWPRSession-Sensor.ps1 instance identity' {
    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:IdentityAst = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        function Get-EnclosingFunctionName {
            param($Node)
            while ($null -ne $Node -and $Node -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $Node = $Node.Parent }
            if ($null -eq $Node) { $null } else { $Node.Name }
        }
    }

    It 'calls wpr.exe from exactly one place, Invoke-Wpr, and always with -instancename' {
        $calls = @($script:IdentityAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.CommandElements[0].Extent.Text -eq 'wpr.exe'
                }, $true))
        $calls.Count | Should -Be 1
        Get-EnclosingFunctionName -Node $calls[0] | Should -Be 'Invoke-Wpr'
        $calls[0].Extent.Text | Should -BeLike '*-instancename $InstanceName'
    }

    It 'binds -InstanceName on every Invoke-Wpr call' {
        $calls = @($script:IdentityAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-Wpr'
                }, $true))
        $calls.Count | Should -BeGreaterOrEqual 2
        foreach ($call in $calls) {
            @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'InstanceName' }).Count |
                Should -Be 1
        }
    }

    It 'ends the Start-Process argument string with -instancename' {
        $assignments = @($script:IdentityAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$wprArguments'
                }, $true))
        $assignments.Count | Should -Be 1
        $assignments[0].Right.Extent.Text | Should -BeLike '*-instancename $instanceName"'
    }
}

Describe 'Invoke-WPRSensor' {
    BeforeAll {
        $script:SavedComputerName = $env:COMPUTERNAME
        $script:SavedProgramData = $env:ProgramData
        $env:COMPUTERNAME = 'TESTPC'
    }

    AfterAll {
        $env:COMPUTERNAME = $script:SavedComputerName
        $env:ProgramData = $script:SavedProgramData
    }

    BeforeEach {
        $global:WprFakeKillCalls = 0
        Mock New-WprInstanceName { 'TaniumWprTest' }
        Mock Wait-Process { } -RemoveParameterType InputObject
        $env:ProgramData = $TestDrive
        $script:WprTestLogDirectory = Join-Path $TestDrive 'Tanium/Logs/StartWPRSession'
        if (Test-Path -LiteralPath $script:WprTestLogDirectory) {
            Remove-Item -LiteralPath $script:WprTestLogDirectory -Recurse -Force
        }
        $null = New-Item -ItemType Directory -Path $script:WprTestLogDirectory -Force -ErrorAction Stop
        Mock Get-WprLogDirectory { $script:WprTestLogDirectory }
    }

    It 'names the error log COMPUTERNAME_timestamp.log in the fixed directory, even when duration is invalid' {
        $folder = Join-Path $TestDrive 'invalid-duration'
        $null = New-Item -ItemType Directory -Path $folder
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction SilentlyContinue
        $logs = @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log')
        $logs.Count | Should -Be 1
        $logs[0].Name | Should -Match '^TESTPC_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.log$'
        Get-Content -LiteralPath $logs[0].FullName | Should -BeLike 'Error: Invalid duration format*'
    }

    It 'creates the fixed log path literally when ProgramData contains brackets' {
        $literalProgramData = Join-Path $TestDrive 'Program[Data]'
        $wildcardMatch = Join-Path $TestDrive 'ProgramD'
        $null = [System.IO.Directory]::CreateDirectory($literalProgramData)
        $null = [System.IO.Directory]::CreateDirectory($wildcardMatch)
        $env:ProgramData = $literalProgramData
        $script:WprTestLogDirectory = Join-Path $literalProgramData 'Tanium/Logs/StartWPRSession'
        $wildcardLogDirectory = Join-Path $wildcardMatch 'Tanium/Logs/StartWPRSession'

        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $TestDrive -ErrorAction SilentlyContinue

        (Test-Path -LiteralPath $script:WprTestLogDirectory -PathType Container) | Should -BeTrue
        (Test-Path -LiteralPath $wildcardLogDirectory -PathType Container) | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').Count | Should -Be 1
    }

    It 'writes the error to the error stream' {
        $folder = Join-Path $TestDrive 'error-stream'
        $null = New-Item -ItemType Directory -Path $folder
        # -ErrorAction Continue: the CI shell runs with $ErrorActionPreference = 'stop'.
        $output = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Continue 2>&1
        $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $errors.Count | Should -Be 1
        "$($errors[0])" | Should -BeLike 'An error occurred: Invalid duration format*'
    }

    It 'records a terminating Start-Process launch failure and exits through the failure path' {
        $script:WprSessionFailed = $false
        Mock Start-Process { throw 'wpr launch denied' }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $TestDrive -ErrorAction Continue 2>&1
        $script:WprSessionFailed | Should -Be $true
        @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 1
        "$($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })" | Should -BeLike '*An error occurred: wpr launch denied*'
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').FullName | Should -Be 'Error: wpr launch denied'
        Should -Invoke Start-Sleep -Times 0 -Exactly
        # No process was returned, so the cleanup makes one named cancel attempt (the mock returns 0).
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
    }

    It 'reports a fixed log-write failure as a warning while preserving the original error' {
        $script:WprSessionFailed = $false
        Mock Start-Process { throw 'wpr launch denied' }
        Mock Add-Content { throw 'log denied' }
        Mock Write-Warning { }
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $TestDrive -ErrorAction Continue 2>&1
        $script:WprSessionFailed | Should -Be $true
        @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 1
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Could not write the WPR error log: log denied*' }
        "$($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })" | Should -BeLike '*An error occurred: wpr launch denied*'
        Should -Invoke Add-Content -Times 1 -Exactly -ParameterFilter { $LiteralPath -like '*Tanium*Logs*StartWPRSession*' }
    }

    It 'writes and logs a failed wpr -start' {
        Mock Start-Process { New-FakeWprProcess -ExitCode 5 }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        $folder = Join-Path $TestDrive 'start-failed'
        $null = New-Item -ItemType Directory -Path $folder
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Continue 2>&1
        $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $errors.Count | Should -Be 1
        "$($errors[0])" | Should -BeLike 'An error occurred: wpr -start CPU.light -filemode -instancename TaniumWprTest failed with exit code 5.'
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').FullName | Should -Be 'Error: wpr -start CPU.light -filemode -instancename TaniumWprTest failed with exit code 5.'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'writes, logs and claims no ETL file for a failed wpr -stop' {
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        Mock Invoke-Wpr { 3 } -ParameterFilter { $ArgumentList -contains '-stop' }
        $folder = Join-Path $TestDrive 'stop-failed'
        $null = New-Item -ItemType Directory -Path $folder
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Continue 2>&1
        $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $errors.Count | Should -Be 1
        "$($errors[0])" | Should -BeLike 'An error occurred: wpr -stop * failed with exit code 3.'
        @($output | Where-Object { $_ -is [string] -and $_ -like 'ETL file saved*' }).Count | Should -Be 0
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').FullName | Should -BeLike 'Error: wpr -stop * failed with exit code 3.'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' -and $InstanceName -eq 'TaniumWprTest' }
    }

    It 'logs the error before a caller Stop preference terminates it' {
        $folder = Join-Path $TestDrive 'stop-preference'
        $null = New-Item -ItemType Directory -Path $folder
        { Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Stop } |
            Should -Throw 'An error occurred: Invalid duration format*'
        $logs = @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log')
        $logs.Count | Should -Be 1
        Get-Content -LiteralPath $logs[0].FullName | Should -BeLike 'Error: Invalid duration format*'
    }

    It 'records for the parsed duration into COMPUTERNAME_timestamp.etl' {
        Mock InvokeWPRSession { }
        $null = Invoke-WPRSensor -Duration '1h30m' -WprProfile 'DiskIO' -OutputPath $TestDrive
        Should -Invoke InvokeWPRSession -Times 1 -Exactly -ParameterFilter {
            $Seconds -eq 5400 -and $WprProfile -eq 'DiskIO' -and (Split-Path -Leaf $OutputFile) -match '^TESTPC_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.etl$'
        }
    }

    It 'writes no error log under -WhatIf' {
        $folder = Join-Path $TestDrive 'whatif-log'
        $null = New-Item -ItemType Directory -Path $folder
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction SilentlyContinue -WhatIf
        @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').Count | Should -Be 0
    }

    It 'sets the failure flag when the recording fails' {
        $script:WprSessionFailed = $false
        Mock Start-Process { New-FakeWprProcess -ExitCode 5 }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        $folder = Join-Path $TestDrive 'flag-fail'
        $null = New-Item -ItemType Directory -Path $folder
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $folder -ErrorAction SilentlyContinue
        $script:WprSessionFailed | Should -Be $true
    }

    It 'leaves the failure flag false after a successful recording' {
        $script:WprSessionFailed = $false
        Mock InvokeWPRSession { }
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $TestDrive
        $script:WprSessionFailed | Should -Be $false
    }

    It 'rejects an empty output path and flags the failure' {
        $script:WprSessionFailed = $false
        Mock InvokeWPRSession { }
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath '' -ErrorAction SilentlyContinue
        $script:WprSessionFailed | Should -Be $true
        Should -Invoke InvokeWPRSession -Times 0 -Exactly
    }

    It 'rejects a non-directory output path before recording' {
        $script:WprSessionFailed = $false
        Mock InvokeWPRSession { }
        $file = Join-Path $TestDrive 'not-a-dir'
        $null = New-Item -ItemType File -Path $file
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $file -ErrorAction SilentlyContinue
        $script:WprSessionFailed | Should -Be $true
        Should -Invoke InvokeWPRSession -Times 0 -Exactly
    }

    It 'treats brackets in the output path literally' {
        $script:WprSessionFailed = $false
        Mock InvokeWPRSession { }
        $bracket = Join-Path $TestDrive 'we[1]'
        $null = New-Item -ItemType Directory -Path $bracket
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $bracket -ErrorAction SilentlyContinue
        Should -Invoke InvokeWPRSession -Times 1 -Exactly
        $script:WprSessionFailed | Should -Be $false
    }

    It 'writes the error log to a fixed Tanium directory rather than OutputPath' {
        $folder = Join-Path $TestDrive 'caller-output'
        $null = New-Item -ItemType Directory -Path $folder
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction SilentlyContinue
        @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').Count | Should -Be 1
        Get-ChildItem -LiteralPath $folder -Filter '*.log' | Should -BeNullOrEmpty
    }

    It 'writes the error log to the fixed log directory when an OutputPath contains brackets literally' {
        $bracket = Join-Path $TestDrive 'we[2]'
        $null = New-Item -ItemType Directory -Path $bracket
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $bracket -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $bracket -Filter '*.log' | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').Count | Should -Be 1
    }

    It 'performs no recording and prints no progress under -WhatIf with a valid duration' {
        Mock Start-Process { }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $TestDrive -WhatIf
        @($output).Count | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'sends a native path to wpr -stop for a temporary PowerShell drive' {
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        Mock Wait-Process { } -RemoveParameterType InputObject
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        $dir = Join-Path $TestDrive 'stop-drive'
        $null = New-Item -ItemType Directory -Path $dir
        $null = New-PSDrive -Name WprTestDrive -PSProvider FileSystem -Root $dir
        try { $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath 'WprTestDrive:\' } finally { Remove-PSDrive -Name WprTestDrive }
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq '-stop' -and $ArgumentList[1] -notlike 'WprTestDrive:*' -and [System.IO.Path]::IsPathRooted($ArgumentList[1])
        }
    }

    It 'does not run wpr and exits through the failure flag when a declined start prompt reaches the script body' {
        $script:WprSessionFailed = $false
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        . (Get-DecliningInvokeWPRSession -Decline 'Start WPR recording')
        $folder = Join-Path $TestDrive 'declined-start'
        $null = New-Item -ItemType Directory -Path $folder
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Continue 2>&1
        $script:WprSessionFailed | Should -Be $true
        @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 1
        @($output | Where-Object { $_ -is [string] -and $_ -like 'Script execution completed*' }).Count | Should -Be 0
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').FullName | Should -BeLike 'Error: WPR recording was not started*'
        Should -Invoke Start-Process -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'treats -WhatIf as a preview: no failure flag, no error, nothing started' {
        $script:WprSessionFailed = $false
        Mock Start-Process { }
        Mock Invoke-Wpr { 0 }
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $TestDrive -ErrorAction Continue -WhatIf 2>&1
        $script:WprSessionFailed | Should -Be $false
        @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
    }
}

Describe 'Get-WprLogDirectory and the default output folder (R-24)' {
    BeforeEach {
        $script:Machine = @{}
        Mock Get-EnvironmentValue { if ($Target -eq 'Machine') { $script:Machine[$Name] } elseif ($Name -eq 'TEMP') { 'C:\Profile\Temp' } }
        Mock Test-RunningAsSystem { $false }
    }

    It 'prefers the LogPath parameter over SUPPORT_LOGS_PATH' {
        $script:Machine['SUPPORT_LOGS_PATH'] = 'C:\Support\Logs'
        Get-WprLogDirectory -LogPath 'C:\Mine' | Should -Be 'C:\Mine'
    }

    It 'reads SUPPORT_LOGS_PATH from Machine scope when no parameter is given' {
        $script:Machine['SUPPORT_LOGS_PATH'] = 'C:\Support\Logs'
        Get-WprLogDirectory | Should -Be 'C:\Support\Logs'
        Should -Invoke Get-EnvironmentValue -ParameterFilter { $Name -eq 'SUPPORT_LOGS_PATH' -and $Target -eq 'Machine' }
    }

    It 'falls back to the user TEMP, or the machine TEMP as SYSTEM' {
        Get-WprLogDirectory | Should -Be 'C:\Profile\Temp'
        Mock Test-RunningAsSystem { $true }
        $script:Machine['TEMP'] = 'C:\Windows\Temp'
        Get-WprLogDirectory | Should -Be 'C:\Windows\Temp'
    }

    Context 'Invoke-WPRSensor without -OutputPath' {
        BeforeEach {
            $script:Captured = $null
            Mock InvokeWPRSession { $script:Captured = $OutputFile }
        }

        It 'records into SUPPORT_PATH, reading it from Machine scope' {
            $dir = Join-Path $TestDrive 'support'
            $null = New-Item -ItemType Directory -Path $dir
            $script:Machine['SUPPORT_PATH'] = $dir
            $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU'
            Split-Path -Parent $script:Captured | Should -Be $dir
        }

        It 'creates a missing SUPPORT_PATH folder, but not under -WhatIf' {
            $dir = Join-Path $TestDrive 'support-new'
            $script:Machine['SUPPORT_PATH'] = $dir
            $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -WhatIf
            Test-Path -LiteralPath $dir | Should -BeFalse
            $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU'
            Test-Path -LiteralPath $dir -PathType Container | Should -BeTrue
        }

        It 'creates a relative SUPPORT_PATH under the PowerShell location, not the process directory' {
            $location = Join-Path $TestDrive 'ps-location'
            $processDirectory = Join-Path $TestDrive 'process-directory'
            $null = New-Item -ItemType Directory -Path $location
            $null = New-Item -ItemType Directory -Path $processDirectory
            $script:Machine['SUPPORT_PATH'] = 'support-relative'
            $savedDirectory = [System.Environment]::CurrentDirectory
            Push-Location -LiteralPath $location
            try {
                [System.Environment]::CurrentDirectory = $processDirectory
                # SilentlyContinue: an unfixed run fails here; the assertions below report it.
                $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -LogPath (Join-Path $TestDrive 'logs') -ErrorAction SilentlyContinue
            }
            finally {
                [System.Environment]::CurrentDirectory = $savedDirectory
                Pop-Location
            }
            $expected = Join-Path $location 'support-relative'
            Test-Path -LiteralPath $expected -PathType Container | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $processDirectory 'support-relative') | Should -BeFalse
            Split-Path -Parent $script:Captured | Should -Be $expected
        }

        It 'uses the user TEMP when SUPPORT_PATH is unset, and the machine TEMP as SYSTEM' {
            $user = Join-Path $TestDrive 'user-temp'
            $machine = Join-Path $TestDrive 'machine-temp'
            Mock Get-EnvironmentValue { if ($Name -eq 'TEMP') { if ($Target -eq 'Machine') { $machine } else { $user } } }
            $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU'
            Split-Path -Parent $script:Captured | Should -Be $user
            Mock Test-RunningAsSystem { $true }
            $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU'
            Split-Path -Parent $script:Captured | Should -Be $machine
        }

        It 'still rejects an explicit empty OutputPath' {
            $script:WprSessionFailed = $false
            $script:Machine['SUPPORT_PATH'] = $TestDrive
            # SilentlyContinue: the failure is the point; the test checks the flag, not the error stream.
            $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath '' -LogPath $TestDrive -ErrorAction SilentlyContinue
            $script:WprSessionFailed | Should -BeTrue
            Should -Invoke InvokeWPRSession -Times 0 -Exactly
        }
    }

    It 'writes the error log to the LogPath parameter' {
        $log = Join-Path $TestDrive 'logs-param'
        # SilentlyContinue: the bad duration is the point; the test checks the log, not the error stream.
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $TestDrive -LogPath $log -ErrorAction SilentlyContinue
        @(Get-ChildItem -LiteralPath $log -Filter '*.log').Count | Should -Be 1
    }
}

Describe 'Get-NativeDirectoryPath' {
    It 'returns $null for <Case>' -ForEach @(
        @{ Case = 'an empty path'; Path = '' }
        @{ Case = 'whitespace'; Path = '   ' }
        @{ Case = 'a missing directory'; Path = 'no-such-wpr-directory-xyz' }
        @{ Case = 'a non-FileSystem container'; Path = 'Env:\' }
    ) {
        Get-NativeDirectoryPath -Path $Path | Should -BeNullOrEmpty
    }

    It 'returns $null for a file' {
        $file = Join-Path $TestDrive 'a-file'
        $null = New-Item -ItemType File -Path $file
        Get-NativeDirectoryPath -Path $file | Should -BeNullOrEmpty
    }

    It 'resolves a relative path against the current PowerShell location' {
        $dir = Join-Path $TestDrive 'rel dir'
        $null = New-Item -ItemType Directory -Path $dir
        Push-Location -LiteralPath $TestDrive
        try { $native = Get-NativeDirectoryPath -Path 'rel dir' } finally { Pop-Location }
        $native | Should -Be (Convert-Path -LiteralPath $dir)
        [System.IO.Path]::IsPathRooted($native) | Should -BeTrue
    }

    It 'resolves a temporary PowerShell drive to the real path' {
        $dir = Join-Path $TestDrive 'psdrive-root'
        $null = New-Item -ItemType Directory -Path $dir
        $null = New-PSDrive -Name WprTestDrive -PSProvider FileSystem -Root $dir
        try { $native = Get-NativeDirectoryPath -Path 'WprTestDrive:\' } finally { Remove-PSDrive -Name WprTestDrive }
        # The drive root keeps a trailing separator; [System.IO.Path]::Combine handles it.
        $native.TrimEnd('/', '\') | Should -Be (Convert-Path -LiteralPath $dir)
        $native | Should -Not -BeLike 'WprTestDrive:*'
    }

    It 'treats [ and ] literally and does not match a wildcard sibling' {
        $null = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'wk1')
        $literal = Join-Path $TestDrive 'wk[1]'
        $null = New-Item -ItemType Directory -Path $literal
        Get-NativeDirectoryPath -Path $literal | Should -Be (Convert-Path -LiteralPath $literal)
        # 'wk[1]' as a wildcard would match 'wk1'; with no 'wk[1]' folder the literal lookup must fail.
        Get-NativeDirectoryPath -Path (Join-Path $TestDrive 'wk[2]') | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-WPRSensor output path' {
    BeforeAll {
        $script:SavedComputerName = $env:COMPUTERNAME
        $env:COMPUTERNAME = 'TESTPC'
    }

    AfterAll {
        $env:COMPUTERNAME = $script:SavedComputerName
    }

    BeforeEach {
        $script:Captured = $null
        $script:WprTestLogDirectory = Join-Path $TestDrive 'Tanium/Logs/StartWPRSession'
        $env:ProgramData = $TestDrive
        if (Test-Path -LiteralPath $script:WprTestLogDirectory) {
            Remove-Item -LiteralPath $script:WprTestLogDirectory -Recurse -Force
        }
        $null = New-Item -ItemType Directory -Path $script:WprTestLogDirectory -Force -ErrorAction Stop
        Mock Get-WprLogDirectory { $script:WprTestLogDirectory }
        Mock InvokeWPRSession { $script:Captured = $OutputFile }
    }

    It 'passes a native path to the recorder for a relative output path' {
        $dir = Join-Path $TestDrive 'relative-out'
        $null = New-Item -ItemType Directory -Path $dir
        Push-Location -LiteralPath $TestDrive
        try { $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath 'relative-out' } finally { Pop-Location }
        Split-Path -Parent $script:Captured | Should -Be (Convert-Path -LiteralPath $dir)
        [System.IO.Path]::IsPathRooted($script:Captured) | Should -BeTrue
    }

    It 'passes a native path to the recorder for a temporary PowerShell drive' {
        $dir = Join-Path $TestDrive 'drive-out'
        $null = New-Item -ItemType Directory -Path $dir
        $null = New-PSDrive -Name WprTestDrive -PSProvider FileSystem -Root $dir
        try { $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath 'WprTestDrive:\' } finally { Remove-PSDrive -Name WprTestDrive }
        Split-Path -Parent $script:Captured | Should -Be (Convert-Path -LiteralPath $dir)
        $script:Captured | Should -Not -BeLike 'WprTestDrive:*'
    }

    It 'passes the literal path to the recorder when it contains brackets' {
        $null = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'out1')
        $dir = Join-Path $TestDrive 'out[1]'
        $null = New-Item -ItemType Directory -Path $dir
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $dir
        Split-Path -Parent $script:Captured | Should -Be (Convert-Path -LiteralPath $dir)
    }

    It 'writes the error log to the fixed log directory for a temporary PowerShell drive' {
        $dir = Join-Path $TestDrive 'log-drive'
        $null = New-Item -ItemType Directory -Path $dir
        $null = New-PSDrive -Name WprTestDrive -PSProvider FileSystem -Root $dir
        try { $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath 'WprTestDrive:\' -ErrorAction SilentlyContinue } finally { Remove-PSDrive -Name WprTestDrive }
        @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter 'TESTPC_*.log').Count | Should -Be 1
    }

    It 'writes the error log to the fixed log directory for a relative output path' {
        $dir = Join-Path $TestDrive 'log-relative'
        $null = New-Item -ItemType Directory -Path $dir
        Push-Location -LiteralPath $TestDrive
        try { $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath 'log-relative' -ErrorAction SilentlyContinue } finally { Pop-Location }
        @(Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter 'TESTPC_*.log').Count | Should -Be 1
    }

    It 'flags a missing output directory, writes no log and records nothing' {
        $script:WprSessionFailed = $false
        $missing = Join-Path $TestDrive 'does-not-exist'
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $missing -ErrorAction SilentlyContinue
        $script:WprSessionFailed | Should -Be $true
        Test-Path -LiteralPath $missing | Should -BeFalse
        Should -Invoke InvokeWPRSession -Times 0 -Exactly
    }

    It 'rejects a non-FileSystem output path and writes no log to that provider' {
        $script:WprSessionFailed = $false
        $null = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath 'Env:\' -ErrorAction SilentlyContinue
        $script:WprSessionFailed | Should -Be $true
        Should -Invoke InvokeWPRSession -Times 0 -Exactly
        @(Get-ChildItem -Path Env: | Where-Object { $_.Name -like 'TESTPC_*' }).Count | Should -Be 0
    }
}
