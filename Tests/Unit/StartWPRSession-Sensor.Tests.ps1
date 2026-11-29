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
    function New-FakeWprProcess {
        param([int]$ExitCode = 0, [switch]$NotExited)
        $process = [pscustomobject]@{
            Id = 42
            Handle = [IntPtr]::Zero
            HasExited = (-not $NotExited)
            ExitCode = $(if ($NotExited) { $null } else { $ExitCode })
        }
        $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($Milliseconds) $this.HasExited }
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
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        Mock Wait-Process { } -RemoveParameterType InputObject
        # Invoke-Wpr returns the wpr.exe exit code.
        Mock Invoke-Wpr { 0 }
    }

    It 'starts the profile at Light level and stops into the output file' {
        Mock Start-Sleep { }
        $output = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5
        $output | Should -Contain 'ETL file saved to C:\ETLs\pc.etl.'
        # The "stopped" message reports the wpr -stop exit code, not the wpr -start exit code.
        $output | Should -Contain 'WPR recording has stopped (wpr -stop exit code 0).'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -eq '-start CPU.light -filemode' -and $PassThru -and -not $Wait }
        Should -Invoke Wait-Process -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList[0] -eq '-stop' -and $ArgumentList[1] -eq 'C:\ETLs\pc.etl' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
    }

    It 'records at Verbose level when verbose output is on' {
        Mock Start-Sleep { }
        $VerbosePreference = 'Continue'
        $null = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 4>$null
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -eq '-start CPU.verbose -filemode' }
    }

    It 'cancels the trace when stopped during the recording' {
        # A throw from Start-Sleep stands in for Ctrl+C or a stopped pipeline mid-sleep.
        Mock Start-Sleep { throw 'stopped' }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
    }

    It 'leaves the trace alone when wpr -start fails' {
        # For example, another WPR trace is already running: stopping or cancelling would act on it.
        Mock Start-Process { New-FakeWprProcess -ExitCode -984076288 }
        Mock Start-Sleep { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*-start CPU.light -filemode failed with exit code -984076288*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'never cancels an unrelated trace when wpr -start fails, and does not warn' {
        Mock Start-Process { New-FakeWprProcess -ExitCode -984076288 }
        Mock Start-Sleep { }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*failed with exit code*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'cancels the trace it started when stopped while wpr -start was still running' {
        # wpr.exe exits 0 (it started the trace) after the stop landed: ownership is proven.
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitCode 0 }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
        Should -Invoke Invoke-Wpr -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains '-stop' }
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'leaves the trace alone when stopped while wpr -start was running and wpr -start failed' {
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -ExitCode -984076288 }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 0 -Exactly
    }

    It 'does not cancel, and warns that ownership is unverified, when wpr -start has not exited' {
        # The explicit limitation: the start outcome cannot be read, so a trace that may belong to
        # someone else is not cancelled speculatively.
        Mock Start-Sleep { }
        Mock Wait-Process { throw 'stopped' } -RemoveParameterType InputObject
        Mock Start-Process { New-FakeWprProcess -NotExited }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*could not be confirmed*NOT cancelled*wpr -status*' }
    }

    It 'does not cancel, and warns, when stopped before Start-Process returned a process' {
        Mock Start-Sleep { }
        Mock Start-Process { throw 'stopped' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Wait-Process -Times 0 -Exactly
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*could not be confirmed*' }
    }

    It 'cancels the trace and claims no ETL file when wpr -stop fails' {
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 3 } -ParameterFilter { $ArgumentList -contains '-stop' }
        $script:output = @()
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 | ForEach-Object { $script:output += $_ } } |
            Should -Throw '*wpr -stop C:\ETLs\pc.etl failed with exit code 3*'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
        $script:output | Should -Not -BeLike 'ETL file saved*'
        $script:output | Should -Not -BeLike 'WPR recording has stopped*'
    }

    It 'warns when wpr -cancel fails' {
        Mock Start-Sleep { throw 'stopped' }
        Mock Invoke-Wpr { 1 } -ParameterFilter { $ArgumentList -contains '-cancel' }
        Mock Write-Warning { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw 'stopped'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like 'wpr -cancel failed with exit code 1.*' }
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
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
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
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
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
        "$($errors[0])" | Should -BeLike 'An error occurred: wpr -start CPU.light -filemode failed with exit code 5.'
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:WprTestLogDirectory -Filter '*.log').FullName | Should -Be 'Error: wpr -start CPU.light -filemode failed with exit code 5.'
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
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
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

Describe 'Get-WprLogDirectory' {
    It 'uses the fixed Tanium log root under CommonApplicationData' {
        $expected = [System.IO.Path]::Combine([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData), 'Tanium', 'Logs', 'StartWPRSession')
        Get-WprLogDirectory | Should -Be $expected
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
