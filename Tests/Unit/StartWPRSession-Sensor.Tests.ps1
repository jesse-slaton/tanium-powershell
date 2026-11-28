#Requires -Version 5.1
# Pester tests for Packages/System/StartWPRSession-Sensor.ps1

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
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
        Mock Start-Process { [pscustomobject]@{ Id = 42; HasExited = $true; ExitCode = 0 } }
        # Invoke-Wpr returns the wpr.exe exit code.
        Mock Invoke-Wpr { 0 }
    }

    It 'starts the profile at Light level and stops into the output file' {
        Mock Start-Sleep { }
        $output = InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5
        $output | Should -Contain 'ETL file saved to C:\ETLs\pc.etl.'
        # The "stopped" message reports the wpr -stop exit code, not the wpr -start exit code.
        $output | Should -Contain 'WPR recording has stopped (wpr -stop exit code 0).'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -eq '-start CPU.light -filemode' -and $Wait }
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
        Mock Start-Process { [pscustomobject]@{ Id = 42; HasExited = $true; ExitCode = -984076288 } }
        Mock Start-Sleep { }
        { InvokeWPRSession -WprProfile 'CPU' -OutputFile 'C:\ETLs\pc.etl' -Seconds 5 } | Should -Throw '*-start CPU.light -filemode failed with exit code -984076288*'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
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
        $env:COMPUTERNAME = 'TESTPC'
    }

    AfterAll {
        $env:COMPUTERNAME = $script:SavedComputerName
    }

    It 'names the error log COMPUTERNAME_timestamp.log, even when the duration is invalid' {
        $folder = Join-Path $TestDrive 'invalid-duration'
        $null = New-Item -ItemType Directory -Path $folder
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction SilentlyContinue
        $logs = @(Get-ChildItem -LiteralPath $folder -Filter '*.log')
        $logs.Count | Should -Be 1
        $logs[0].Name | Should -Match '^TESTPC_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.log$'
        Get-Content -LiteralPath $logs[0].FullName | Should -BeLike 'Error: Invalid duration format*'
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

    It 'writes and logs a failed wpr -start' {
        Mock Start-Process { [pscustomobject]@{ Id = 42; HasExited = $true; ExitCode = 5 } }
        Mock Start-Sleep { }
        Mock Invoke-Wpr { 0 }
        $folder = Join-Path $TestDrive 'start-failed'
        $null = New-Item -ItemType Directory -Path $folder
        $output = Invoke-WPRSensor -Duration '5m' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Continue 2>&1
        $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $errors.Count | Should -Be 1
        "$($errors[0])" | Should -BeLike 'An error occurred: wpr -start CPU.light -filemode failed with exit code 5.'
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $folder -Filter '*.log').FullName | Should -Be 'Error: wpr -start CPU.light -filemode failed with exit code 5.'
        Should -Invoke Invoke-Wpr -Times 0 -Exactly
    }

    It 'writes, logs and claims no ETL file for a failed wpr -stop' {
        Mock Start-Process { [pscustomobject]@{ Id = 42; HasExited = $true; ExitCode = 0 } }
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
        Get-Content -LiteralPath (Get-ChildItem -LiteralPath $folder -Filter '*.log').FullName | Should -BeLike 'Error: wpr -stop * failed with exit code 3.'
        Should -Invoke Invoke-Wpr -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '-cancel' }
    }

    It 'logs the error before a caller Stop preference terminates it' {
        $folder = Join-Path $TestDrive 'stop-preference'
        $null = New-Item -ItemType Directory -Path $folder
        { Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $folder -ErrorAction Stop } |
            Should -Throw 'An error occurred: Invalid duration format*'
        $logs = @(Get-ChildItem -LiteralPath $folder -Filter '*.log')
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
        @(Get-ChildItem -LiteralPath $folder -Filter '*.log').Count | Should -Be 0
    }

    It 'sets the failure flag when the recording fails' {
        $script:WprSessionFailed = $false
        Mock Start-Process { [pscustomobject]@{ Id = 42; HasExited = $true; ExitCode = 5 } }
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

    It 'writes the error log to a path with brackets literally' {
        $bracket = Join-Path $TestDrive 'we[2]'
        $null = New-Item -ItemType Directory -Path $bracket
        $null = Invoke-WPRSensor -Duration 'soon' -WprProfile 'CPU' -OutputPath $bracket -ErrorAction SilentlyContinue
        @(Get-ChildItem -LiteralPath $bracket -Filter '*.log').Count | Should -Be 1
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
}
