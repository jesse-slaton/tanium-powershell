#Requires -Version 7.4
# Contract tests for Modules/AgentContract (#374). Most run the fixture script
# Tests/Fixtures/AgentContract/Set-SampleFile.ps1 in a child pwsh, as an agent would, and check
# stdout, stderr and the exit code separately. The fixture replaces the machine variable reader;
# nothing here reads or changes a machine setting except the one test of the real reader, which
# only reads.

BeforeDiscovery {
    $script:OnWindows = $env:OS -eq 'Windows_NT'
}

BeforeAll {
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $script:Manifest = Join-Path -Path $script:RepoRoot -ChildPath 'Modules/AgentContract/AgentContract.psd1'
    $script:Fixture = Join-Path -Path $script:RepoRoot -ChildPath 'Tests/Fixtures/AgentContract/Set-SampleFile.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path
    Import-Module -Name $script:Manifest -Force -ErrorAction Stop

    function Invoke-Fixture {
        # -OpenInput starts pwsh without -NonInteractive and leaves stdin open, so a question hangs.
        param([string[]]$Argument = @(), [string]$Root = $script:Root, [hashtable]$Environment = @{}, [string]$Script = $script:Fixture, [string[]]$HostArgument = @(), [switch]$OpenInput)
        $start = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        $mode = if ($OpenInput) { @() } else { @('-NonInteractive') }
        foreach ($text in @('-NoProfile') + $mode + $HostArgument + @('-File', $Script) + $Argument) { $start.ArgumentList.Add($text) }
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.RedirectStandardInput = $true
        $start.UseShellExecute = $false
        $start.WorkingDirectory = $script:Root  # so a relative path would land inside the root
        $start.Environment['AGENT_CONTRACT_TEST_ROOT'] = $Root
        foreach ($name in $Environment.Keys) { $start.Environment[$name] = $Environment[$name] }
        $script:TreeBefore = Get-Tree
        $process = [System.Diagnostics.Process]::Start($start)
        if (-not $OpenInput) { $process.StandardInput.Close() }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) { $process.Kill($true); throw 'The fixture did not finish in 60 seconds.' }
        [pscustomobject]@{ Code = $process.ExitCode; Out = $stdout.GetAwaiter().GetResult(); Err = $stderr.GetAwaiter().GetResult() }
    }

    function New-Variant {
        # Copies the fixture with changes: -Edit replaces text, and -GetItem, -TestItem and -SetItem
        # each put a statement first in that block. Returns the path of the copy.
        param([hashtable]$Edit = @{}, [string]$GetItem, [string]$TestItem, [string]$SetItem)
        $text = (Get-Content -LiteralPath $script:Fixture -Raw).Replace("`r`n", "`n")
        $change = @{ '$PSScriptRoot' = "'$((Split-Path -Path $script:Fixture).Replace("'", "''"))'" } + $Edit
        if ($GetItem) { $change["GetItem   = {`n        param(`$Value)"] = "GetItem   = {`n        param(`$Value)`n        $GetItem" }
        if ($TestItem) { $change["TestItem  = {`n        param(`$Item)"] = "TestItem  = {`n        param(`$Item)`n        $TestItem" }
        if ($SetItem) { $change["SetItem   = {`n        param(`$Item)"] = "SetItem   = {`n        param(`$Item)`n        $SetItem" }
        foreach ($old in $change.Keys) {
            if (-not $text.Contains($old)) { throw "The fixture does not contain: $old" }
            $text = $text.Replace($old, $change[$old])
        }
        $path = Join-Path -Path $TestDrive -ChildPath "$([guid]::NewGuid().ToString('N')).ps1"
        Set-Content -LiteralPath $path -Value $text -NoNewline
        $path
    }

    function Get-Tree {
        # Every file and folder in the case folder with the text of the files.
        @(Get-ChildItem -LiteralPath $script:Case -Recurse -Force | Sort-Object -Property FullName | ForEach-Object {
                if ($_.PSIsContainer) { $_.FullName } else { "$($_.FullName)=$(Get-Content -LiteralPath $_.FullName -Raw)" }
            }) -join "`n"
    }

    function Get-Success {
        param($Run)
        $Run.Err | Should -BeNullOrEmpty
        $Run.Code | Should -Be 0
        @($Run.Out.TrimEnd() -split "`n").Count | Should -Be 1 -Because 'stdout holds one JSON document'
        $Run.Out | ConvertFrom-Json -ErrorAction Stop
    }

    function Assert-Failure {
        # Checks the envelope and returns the error object. -NoWrite also checks that the last run
        # wrote nothing; Invoke-Fixture keeps the tree from just before it.
        param($Run, [int]$Code, [string]$Kind, [switch]$NoWrite)
        $Run.Code | Should -Be $Code -Because $Run.Err
        $Run.Out | Should -BeNullOrEmpty
        $Run.Err | Should -Match '^\{[^\r\n]+\}\r?\n$' -Because 'stderr holds one JSON line'
        $envelope = $Run.Err | ConvertFrom-Json -ErrorAction Stop
        @($envelope.PSObject.Properties.Name) -join ',' | Should -Be 'kind,message,hint'
        $envelope.kind | Should -Be $Kind
        $envelope.message | Should -Not -BeNullOrEmpty
        $envelope.hint | Should -Not -BeNullOrEmpty
        if ($NoWrite) { Get-Tree | Should -Be $script:TreeBefore -Because 'a refused run writes nothing' }
        $envelope
    }

    function New-Link {
        param([string]$Path, [string]$Target)
        # A junction needs no rights on Windows; a symbolic link would.
        $null = New-Item -Path $Path -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Target $Target -ErrorAction Stop
    }

    function Get-Token {
        param([string[]]$Argument = @('-Path', $script:Folder))
        (Get-Success (Invoke-Fixture -Argument $Argument)).planToken
    }
}

AfterAll {
    Remove-Module -Name AgentContract -Force -ErrorAction SilentlyContinue # already gone when the import failed
}

Describe 'AgentContract' {
    BeforeEach {
        $script:Case = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -Path $script:Case -ItemType Directory
        # A CI temp folder can have a short name (RUNNER~1); the module works with the long form.
        $script:Case = & (Get-Module -Name AgentContract) { param($path) ConvertTo-AgentFullPath -Path $path } $script:Case
        $script:Root = Join-Path -Path $script:Case -ChildPath 'root'
        $script:Folder = Join-Path -Path $script:Root -ChildPath 'data'
        $script:Outside = Join-Path -Path $script:Case -ChildPath 'outside'
        foreach ($path in $script:Folder, $script:Outside, "$($script:Root)-other") { $null = New-Item -Path $path -ItemType Directory }
    }

    Context 'dry run' {
        It 'is the default, prints one JSON document, returns a token and writes nothing' {
            $before = Get-Tree
            $result = Get-Success (Invoke-Fixture -Argument '-Path', $Folder)
            @($result.PSObject.Properties.Name) -join ',' | Should -Be 'operation,mode,changed,root,totalItems,maxItems,truncated,planToken,items,warnings'
            $result.mode | Should -Be 'dry_run'
            $result.changed | Should -BeFalse
            $result.totalItems | Should -Be 2
            $result.truncated | Should -BeFalse
            $result.planToken | Should -Match '^[0-9a-f]{64}$'
            @($result.items.state) | Should -Be @('pending', 'pending')
            $result.items[0].item.Text | Should -Be 'hello'
            @($result.warnings).Count | Should -Be 0
            Get-Tree | Should -Be $before
        }

        It 'is what -WhatIf means, even with -Apply and a valid token, with nothing extra on stdout' {
            $token = Get-Token
            $before = Get-Tree
            (Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Apply', '-PlanToken', $token, '-WhatIf')).mode | Should -Be 'dry_run'
            Get-Tree | Should -Be $before
        }

        It 'keeps stdout and stderr clean whatever the script prints' {
            $result = Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'noisy', '-WhatIf', '-Verbose', '-Debug')
            @($result.warnings).Count | Should -Be 0
        }

        It 'keeps the progress of a block off stderr when pwsh writes its streams as XML' {
            # This is why the module sets ProgressPreference. After the first progress record, here
            # from before the call, pwsh keeps its stderr writer, so muting the console is not enough.
            $script = New-Variant -Edit @{ '$contract = @{' = "Write-Progress -Activity 'early'`n`$contract = @{" } -GetItem "Write-Progress -Activity 'late'"
            $run = Invoke-Fixture -Script $script -Argument '-Path', $Folder -HostArgument '-OutputFormat', 'XML'
            $run.Code | Should -Be 0
            # PowerShell 7.4 writes no progress here at all, so 'early' is not checked.
            $run.Err | Should -Not -Match 'late'
        }

        It 'sets the preferences again before each block' {
            $change = '$script:ErrorActionPreference = $script:WarningPreference = "SilentlyContinue"; $script:PSNativeCommandUseErrorActionPreference = $false; $script:ConfirmPreference = "Low"; $script:ProgressPreference = "Continue"'
            $show = 'Write-Warning "$ErrorActionPreference $WarningPreference $PSNativeCommandUseErrorActionPreference $ConfirmPreference $ProgressPreference"'
            $script = New-Variant -GetItem $change -TestItem $show
            @((Get-Success (Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Count', '1')).warnings) | Should -Be @('Stop Continue True None SilentlyContinue')
        }

        It 'returns warnings in the warnings array, also with -WarningAction SilentlyContinue' {
            $run = Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'warn', '-WarningAction', 'SilentlyContinue'
            @((Get-Success $run).warnings) | Should -Be @('careful')
        }

        It 'returns the stderr text of a native command as a warning' {
            @((Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'native')).warnings) -join '' | Should -Match 'native text'
        }

        It 'prints non-ASCII text as ASCII JSON that reads back unchanged' {
            $word = "caf$([char]0xE9)"
            $run = Invoke-Fixture -Argument '-Path', $Folder, '-Text', $word
            $run.Out | Should -Not -Match '[^\x00-\x7F]'
            (Get-Success $run).items[0].item.Text | Should -Be $word
        }
    }

    Context '-Describe' {
        It 'lists every parameter and the exit code table, before any other check' {
            $result = Get-Success (Invoke-Fixture -Argument '-Describe', '-Count', '99' -Root 'UNSET')
            @($result.parameters.name) -join ',' | Should -Be 'Path,Count,Text,Mode,Apply,PlanToken,Describe,WhatIf'
            $count = $result.parameters | Where-Object { $_.name -eq 'Count' }
            $count.type, $count.required, $count.minimum, $count.maximum, $count.default | Should -Be @('int', $false, 1, 9, 2)
            ($result.parameters | Where-Object { $_.name -eq 'Path' }).required | Should -BeTrue
            $result.maxItems | Should -Be 3
            @($result.exitCodes | ForEach-Object { "$($_.code) $($_.kind)" }) -join ', ' |
                Should -Be '0 ok, 10 confirmation_required, 64 usage, 66 not_found, 70 internal, 77 refused, 78 config'
        }

        It 'matches the table in the guide' {
            $guide = Get-Content -LiteralPath (Join-Path -Path $RepoRoot -ChildPath 'docs/guides/agent-scripts.md')
            $rows = & (Get-Module -Name AgentContract) { Get-AgentExitCode } | ForEach-Object { "| $($_.code) | ``$($_.kind)`` | $($_.description) |" }
            @($guide -match '^\| \d+ \| `') | Should -Be @($rows)
        }

        It 'prints the same table the failures use' {
            $module = Get-Module -Name AgentContract
            foreach ($entry in @(& $module { Get-AgentExitCode } | Where-Object { $_.code -ne 0 })) {
                $record = $null
                try { Exit-AgentContract -Kind $entry.kind -Message 'm' -Hint 'h' } catch { $record = $_ }
                (& $module { param($caught) ConvertTo-AgentFailure -ErrorRecord $caught } $record).ExitCode | Should -Be $entry.code
            }
        }
    }

    Context 'parameter values' {
        It 'exits 64 for <Name>' -ForEach @(
            @{ Name = 'a missing required value'; Argument = @(); Message = '-Path is required.' }
            @{ Name = 'a blank value'; Argument = @('-Path', 'FOLDER', '-Text', ' '); Message = '-Text is blank.' }
            @{ Name = 'a number below the range'; Argument = @('-Path', 'FOLDER', '-Count', '0'); Message = '-Count is less than 1.' }
            @{ Name = 'a number above the range'; Argument = @('-Path', 'FOLDER', '-Count', '10'); Message = '-Count is more than 9.' }
            @{ Name = 'text for a number'; Argument = @('-Path', 'FOLDER', '-Count', 'two'); Message = '-Count is not a whole number.' }
        ) {
            $run = Invoke-Fixture -Argument @($Argument -replace '^FOLDER$', $Folder.Replace('$', '$$'))
            (Assert-Failure -Run $run -Code 64 -Kind 'usage' -NoWrite).message | Should -Be $Message
        }

        It 'exits 64 for -PlanToken without -Apply' {
            foreach ($extra in @(), @('-Apply:$false'), @('-WhatIf')) {
                $run = Invoke-Fixture -Argument (@('-Path', $Folder, '-PlanToken', 'junk') + $extra)
                (Assert-Failure -Run $run -Code 64 -Kind 'usage' -NoWrite).message | Should -Match 'without -Apply'
            }
        }

        It 'reads a parameter and an item property named Keys like any other' {
            $script = New-Variant -Edit @{
                '[string]$Text,'          = '[string]$Text, [string]$Keys,'
                'Parameter = [ordered]@{' = "Parameter = [ordered]@{`n Keys = @{ Type = 'string'; Description = 'x' }"
                'Text = $Value.Text }'    = 'Text = $Value.Text; Keys = $Value.Keys }'
            }
            $result = Get-Success (Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Keys', 'Path')
            @($result.items[0].item.PSObject.Properties.Name) -join ',' | Should -Be 'Keys,Path,Text'
            $result.items[0].item.Keys | Should -Be 'Path'
            @((Get-Success (Invoke-Fixture -Script $script -Argument '-Describe')).parameters.name) -join ',' | Should -Be 'Keys,Path,Count,Text,Mode,Apply,PlanToken,Describe,WhatIf'
        }

        It 'accepts both ends of the range' {
            (Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Count', '1')).totalItems | Should -Be 1
            (Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Count', '9')).totalItems | Should -Be 9
        }

        It 'leaves an invented flag to PowerShell: exit 1, no result' {
            $run = Invoke-Fixture -Argument '-Path', $Folder, '-Force'
            $run.Code | Should -Be 1
            $run.Out | Should -BeNullOrEmpty
        }
    }

    Context 'allowed root' {
        It 'exits 78 when the machine variable is <Name>' -ForEach @(
            @{ Name = 'not set'; Value = 'UNSET'; Message = 'is not set' }
            @{ Name = 'unreadable'; Value = 'THROW'; Message = 'could not be read' }
            @{ Name = 'a relative path'; Value = 'data'; Message = 'not an acceptable local absolute path' }
            @{ Name = 'a missing folder'; Value = 'MISSING'; Message = 'existing folder' }
            @{ Name = 'a file'; Value = 'FILE'; Message = 'existing folder' }
            @{ Name = 'a link'; Value = 'LINK'; Message = 'link or junction' }
        ) {
            $file = Join-Path -Path $Case -ChildPath 'file.txt'
            Set-Content -LiteralPath $file -Value 'x'
            $link = Join-Path -Path $Case -ChildPath 'link'
            New-Link -Path $link -Target $Root
            $value = switch ($Value) {
                'MISSING' { Join-Path -Path $Case -ChildPath 'nope' }
                'FILE' { $file }
                'LINK' { $link }
                default { $Value }
            }
            $failure = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder -Root $value) -Code 78 -Kind 'config' -NoWrite
            $failure.message | Should -Match $Message
            $failure.message | Should -Not -Match 'registry-secret'
        }

        It 'ignores a process variable of the same name' {
            $failure = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder -Root 'UNSET' -Environment @{ AGENT_ALLOWED_ROOT = $Root }) -Code 78 -Kind 'config'
            $failure.message | Should -Match 'is not set'
        }

        It 'reads the machine scope only' {
            # The user scope cannot be told from the machine scope by its value without changing a
            # setting, so this reads the code: one call, with the Machine target, and no $env:.
            $body = (& (Get-Module -Name AgentContract) { Get-Command -Name Read-MachineVariable }).ScriptBlock.Ast.Body.EndBlock
            @($body.Statements).Count | Should -Be 1
            $calls = @($body.FindAll({ $args[0] -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))
            $calls.Count | Should -Be 1
            $calls[0].Extent.Text | Should -Be $body.Statements[0].Extent.Text
            $calls[0].Member.Value | Should -Be 'GetEnvironmentVariable'
            @($calls[0].Arguments.Extent.Text) | Should -Be @('$Name', '[System.EnvironmentVariableTarget]::Machine')
        }

        It 'has no parameter that sets the root' {
            @((Get-Command -Name Invoke-AgentContract).Parameters.Keys -like '*Root*') | Should -BeNullOrEmpty
        }
    }

    Context 'paths' {
        It 'exits 77 for <Name>' -ForEach @(
            @{ Name = 'an existing path outside the root'; Suffix = '../outside'; Raw = $false }
            @{ Name = 'a folder whose name starts with the root name'; Suffix = '../root-other'; Raw = $false }
            @{ Name = 'a .. part that leaves the root'; Suffix = 'data/../../outside'; Raw = $true }
            @{ Name = 'a .. part that stays in the root'; Suffix = 'data/../data'; Raw = $true }
        ) {
            $path = "$Root/$Suffix"
            if (-not $Raw) { $path = [System.IO.Path]::GetFullPath($path) }
            $null = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $path) -Code 77 -Kind 'refused' -NoWrite
        }

        It 'exits 77 for a relative path' {
            $null = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', 'data') -Code 77 -Kind 'refused'
        }

        It 'exits 77 for a link to outside, as the path itself and in the middle of it' {
            $link = Join-Path -Path $Root -ChildPath 'link'
            $null = New-Item -Path (Join-Path -Path $Outside -ChildPath 'sub') -ItemType Directory
            New-Link -Path $link -Target $Outside
            foreach ($path in $link, (Join-Path -Path $link -ChildPath 'sub')) {
                (Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $path) -Code 77 -Kind 'refused' -NoWrite).message | Should -Match 'link or junction'
            }
        }

        It 'exits 77 for a planned item outside the root' {
            (Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'outside') -Code 77 -Kind 'refused' -NoWrite).message | Should -Match '^Item 1 '
        }

        It 'exits 77 when an item is the root itself, which is allowed as a parameter value' {
            $null = Get-Success (Invoke-Fixture -Argument '-Path', $Root)
            $run = Invoke-Fixture -Script (New-Variant -GetItem 'return @{ Path = $Value.Path }') -Argument '-Path', $Root
            (Assert-Failure -Run $run -Code 77 -Kind 'refused' -NoWrite).message | Should -Match 'the allowed root itself'
        }

        It 'refuses a part that ends in a space or a dot: <Suffix>' -ForEach @(
            @{ Suffix = 'data ' }
            @{ Suffix = 'data.' }
            @{ Suffix = 'link /sub' }
            @{ Suffix = 'link./sub' }
            @{ Suffix = '.. /outside' }
            @{ Suffix = '. /data' }
            @{ Suffix = '.../data' }
        ) {
            InModuleScope AgentContract -Parameters @{ Root = $Root; Suffix = $Suffix } {
                param($Root, $Suffix)
                { Resolve-AgentPath -Path "$Root/$Suffix" -Root $Root -Label 'x' } | Should -Throw '*not an acceptable path*'
            }
        }

        It 'accepts a single dot as a part, and a space or a dot elsewhere in a name' {
            InModuleScope AgentContract -Parameters @{ Root = $Root; Folder = $Folder } {
                param($Root, $Folder)
                Resolve-AgentPath -Path "$Root/./data" -Root $Root -Label 'x' | Should -Be $Folder
                Resolve-AgentPath -Path "$Root/ a.b c" -Root $Root -Label 'x' | Should -Be (Join-Path -Path $Root -ChildPath ' a.b c')
            }
        }

        It 'exits 66 for a missing path inside the root' {
            $null = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', (Join-Path -Path $Root -ChildPath 'nope')) -Code 66 -Kind 'not_found' -NoWrite
        }

        It 'does not check the attributes of a path outside the root' {
            InModuleScope AgentContract -Parameters @{ Root = $Root; Outside = $Outside } {
                param($Root, $Outside)
                Mock Get-AgentPathAttribute { throw 'probed' }
                { Resolve-AgentPath -Path $Outside -Root $Root -Label 'x' -MustExist } | Should -Throw '*outside the allowed root*'
                Should -Invoke Get-AgentPathAttribute -Times 0 -Exactly
            }
        }

        It 'refuses a path it cannot check' {
            InModuleScope AgentContract -Parameters @{ Root = $Root; Folder = $Folder } {
                param($Root, $Folder)
                Mock Get-AgentPathAttribute { throw [System.UnauthorizedAccessException]::new('denied') }
                { Resolve-AgentPath -Path $Folder -Root $Root -Label 'x' } | Should -Throw '*could not be checked*'
            }
        }

        It 'refuses the Windows path form <Form>' -Skip:(-not $script:OnWindows) -ForEach @(
            @{ Form = '\\server\share\x' }
            @{ Form = '\\?\C:\Windows' }
            @{ Form = 'C:x' }
            @{ Form = '\x' }
            @{ Form = 'C:\x\file.txt:stream' }
            @{ Form = 'FileSystem::C:\x' }
        ) {
            & (Get-Module -Name AgentContract) { param($path) ConvertTo-AgentFullPath -Path $path } $Form | Should -BeNullOrEmpty
        }

        It 'refuses a path that differs from the root only in upper and lower case' {
            # A Windows folder can be set to hold both 'safe' and 'SAFE'.
            InModuleScope AgentContract -Parameters @{ Root = $Root; Folder = $Folder } {
                param($Root, $Folder)
                { Resolve-AgentPath -Path (Join-Path -Path $Root.ToUpperInvariant() -ChildPath 'data') -Root $Root -Label 'x' } | Should -Throw '*outside the allowed root*'
                Resolve-AgentPath -Path (Join-Path -Path $Root -ChildPath 'DATA') -Root $Root -Label 'x' | Should -Be (Join-Path -Path $Root -ChildPath 'DATA')
            }
        }
    }

    Context 'plan token and cap' {
        It 'exits 10 without a token and with a stale one, with different messages' {
            $token = Get-Token
            $missing = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Apply') -Code 10 -Kind 'confirmation_required' -NoWrite
            $stale = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Apply', '-PlanToken', $token, '-Text', 'other') -Code 10 -Kind 'confirmation_required' -NoWrite
            $missing.message | Should -Match 'needs a plan token'
            $stale.message | Should -Match 'does not match'
            "$($stale.message)$($stale.hint)" | Should -Not -Match '[0-9a-f]{64}' -Because 'the new token comes only from a dry run'
        }

        It 'binds the token to the operation, the root, and every item in order' {
            InModuleScope AgentContract {
                $first = [pscustomobject]@{ Path = 'a'; Size = 1 }
                $second = [pscustomobject]@{ Path = 'b'; Size = 1 }
                $tokens = @(
                    Get-AgentPlanToken -Operation 'op' -Root 'r' -Item $first, $second
                    Get-AgentPlanToken -Operation 'op2' -Root 'r' -Item $first, $second
                    Get-AgentPlanToken -Operation 'op' -Root 'r2' -Item $first, $second
                    Get-AgentPlanToken -Operation 'op' -Root 'r' -Item $second, $first
                    Get-AgentPlanToken -Operation 'op' -Root 'r' -Item $first
                    Get-AgentPlanToken -Operation 'op' -Root 'r' -Item @()
                    Get-AgentPlanToken -Operation 'op' -Root 'r' -Item ([pscustomobject]@{ Path = 'a'; Size = '1' }), $second
                )
                @($tokens | Select-Object -Unique).Count | Should -Be $tokens.Count
                Get-AgentPlanToken -Operation 'op' -Root 'r' -Item $first, $second | Should -Be $tokens[0]
            }
        }

        It 'gives the same item whatever the property order' {
            InModuleScope AgentContract -Parameters @{ Root = $Root; Folder = $Folder } {
                param($Root, $Folder)
                $one = ConvertTo-AgentItem -InputObject ([ordered]@{ Path = $Folder; Text = 'x' }) -PathProperty Path -Root $Root -Number 1
                $two = ConvertTo-AgentItem -InputObject ([pscustomobject]@{ Text = 'x'; Path = $Folder }) -PathProperty Path -Root $Root -Number 1
                ConvertTo-AgentJson -InputObject $one | Should -Be (ConvertTo-AgentJson -InputObject $two)
            }
        }

        It 'checks every property named in PathProperty' {
            InModuleScope AgentContract -Parameters @{ Root = $Root; Folder = $Folder; Outside = $Outside } {
                param($Root, $Folder, $Outside)
                { ConvertTo-AgentItem -InputObject @{ Path = $Folder; Destination = $Outside } -PathProperty Path, Destination -Root $Root -Number 1 } |
                    Should -Throw 'Item 1 (Destination) is outside*'
            }
        }

        It 'applies a plan of exactly the cap' {
            $token = Get-Token -Argument '-Path', $Folder, '-Count', '3'
            $result = Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Count', '3', '-Apply', '-PlanToken', $token)
            @($result.items.state) | Should -Be @('changed', 'changed', 'changed')
        }

        It 'cuts a dry run over the cap short, says so, and gives no token' {
            $result = Get-Success (Invoke-Fixture -Argument '-Path', $Folder, '-Count', '4')
            $result.truncated | Should -BeTrue
            $result.totalItems | Should -Be 4
            @($result.items).Count | Should -Be 3
            $result.planToken | Should -BeNullOrEmpty
            @($result.warnings) -join '' | Should -Match 'no plan token'
        }

        It 'exits 77 for an apply over the cap, even with the right token for the full list' {
            $items = foreach ($number in 1..4) { [pscustomobject][ordered]@{ Path = Join-Path -Path $Folder -ChildPath "$number$([System.IO.Path]::DirectorySeparatorChar)file.txt"; Text = 'hello' } }
            $token = & (Get-Module -Name AgentContract) { param($Root, $items) Get-AgentPlanToken -Operation 'write sample files' -Root $Root -Item $items } $Root $items
            $failure = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Count', '4', '-Apply', '-PlanToken', $token) -Code 77 -Kind 'refused' -NoWrite
            $failure.message | Should -Match '4 items and the limit is 3'
        }
    }

    Context 'apply' {
        It 'writes the plan, then a second identical run changes nothing and exits 0' {
            $arguments = '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            $first = Get-Success (Invoke-Fixture -Argument ($arguments + '-Verbose'))
            $first.mode | Should -Be 'apply'
            $first.changed | Should -BeTrue
            @($first.items.state) | Should -Be @('changed', 'changed')
            Get-Content -LiteralPath (Join-Path -Path $Folder -ChildPath '2/file.txt') -Raw | Should -Be 'hello'
            $before = Get-Tree
            $stamp = (Get-Item -LiteralPath (Join-Path -Path $Folder -ChildPath '1/file.txt')).LastWriteTimeUtc
            $second = Get-Success (Invoke-Fixture -Argument $arguments)
            $second.changed | Should -BeFalse
            @($second.items.state) | Should -Be @('unchanged', 'unchanged')
            Get-Tree | Should -Be $before
            (Get-Item -LiteralPath (Join-Path -Path $Folder -ChildPath '1/file.txt')).LastWriteTimeUtc | Should -Be $stamp
        }

        It 'exits 10 without asking when -Confirm is given, also with silenced errors and an open stdin' {
            $arguments = '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token), '-Confirm', '-ErrorAction', 'SilentlyContinue'
            foreach ($open in $false, $true) {
                (Assert-Failure -Run (Invoke-Fixture -Argument $arguments -OpenInput:$open) -Code 10 -Kind 'confirmation_required' -NoWrite).hint | Should -Match 'Leave out -Confirm'
            }
        }

        It 'exits 10 without asking when the script lowers ConfirmPreference to its own impact, and says so' {
            $arguments = '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            $edit = @{ "`$ErrorActionPreference = 'Stop'" = "`$ErrorActionPreference = 'Stop'; `$ConfirmPreference = 'Medium'" }
            $failure = Assert-Failure -Run (Invoke-Fixture -Script (New-Variant -Edit $edit) -Argument $arguments -OpenInput) -Code 10 -Kind 'confirmation_required' -NoWrite
            $failure.hint | Should -Match 'ConfirmPreference is Medium'
            $edit['CmdletBinding(SupportsShouldProcess)'] = "CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')"
            (Get-Success (Invoke-Fixture -Script (New-Variant -Edit $edit) -Argument $arguments -OpenInput)).changed | Should -BeTrue
        }

        It 'asks nothing when a block lowers ConfirmPreference' {
            $script = New-Variant -TestItem '$script:ConfirmPreference = "Low"'
            (Get-Success (Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token) -OpenInput)).changed | Should -BeTrue
        }

        It 'asks nothing when a preference that the caller or the script set is Inquire' {
            $arguments = '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            $script = New-Variant -TestItem 'Write-Host "text"; Write-Debug "text"; Write-Verbose "text"' -Edit @{ "`$ErrorActionPreference = 'Stop'" = "`$ErrorActionPreference = 'Stop'; `$DebugPreference = `$VerbosePreference = 'Inquire'" }
            (Get-Success (Invoke-Fixture -Script $script -Argument ($arguments + '-InformationAction', 'Inquire') -OpenInput)).changed | Should -BeTrue
        }

        It 'applies with -Confirm:$false, and accepts -Confirm when nothing is left to change' {
            $arguments = '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            (Get-Success (Invoke-Fixture -Argument ($arguments + '-Confirm:$false'))).changed | Should -BeTrue
            (Get-Success (Invoke-Fixture -Argument ($arguments + '-Confirm'))).changed | Should -BeFalse
        }

        It 'exits 70 when a later item undoes an earlier one, which was <State>' -ForEach @(
            @{ State = 'unchanged'; Start = 'a' }
            @{ State = 'changed'; Start = 'other' }
        ) {
            $file = Join-Path -Path $Folder -ChildPath 'file.txt'
            Set-Content -LiteralPath $file -Value $Start -NoNewline
            $script = New-Variant -GetItem 'foreach ($text in "a", "b") { @{ Path = Join-Path -Path $Value.Path -ChildPath "file.txt"; Text = $text } }; return'
            $token = (Get-Success (Invoke-Fixture -Script $script -Argument '-Path', $Folder)).planToken
            $failure = Assert-Failure -Run (Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Apply', '-PlanToken', $token) -Code 70 -Kind 'internal'
            $failure.message | Should -Match 'at the end of the run'
        }

        It 'exits 70 when an item changes during a run that had nothing to do' {
            $arguments = '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            $null = Get-Success (Invoke-Fixture -Argument $arguments)
            # The first test of each item passes, and the test at the end does not.
            $script = New-Variant -TestItem '$script:Tests = 1 + (Get-Variable -Name Tests -Scope Script -ValueOnly -ErrorAction Ignore); if ($script:Tests -gt 2) { return $false }'
            (Assert-Failure -Run (Invoke-Fixture -Script $script -Argument $arguments) -Code 70 -Kind 'internal' -NoWrite).message | Should -Match 'at the end of the run'
        }

        It 'exits 70 when ShouldProcess declines the plan' {
            $script = New-Variant -GetItem '$script:WhatIfPreference = $true'
            $run = Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            (Assert-Failure -Run $run -Code 70 -Kind 'internal' -NoWrite).message | Should -Match 'declined'
        }

        It 'exits 70 when an item did not change: <Name>' -ForEach @(
            @{ Name = 'an early return'; GetItem = ''; SetItem = 'return'; Message = 'not as wanted' }
            @{ Name = 'a silenced error'; GetItem = ''; SetItem = '$ErrorActionPreference = "SilentlyContinue"; Copy-Item -LiteralPath "$($Item.Path).nope" -Destination $Item.Path; return'; Message = 'not as wanted' }
            @{ Name = 'a failing program after an earlier block turned its check off'; GetItem = '$script:PSNativeCommandUseErrorActionPreference = $false'; SetItem = '& (Get-Process -Id $PID).Path -NoProfile -Command "exit 3"; return'; Message = 'NativeCommandExitException' }
            @{ Name = 'a block that changed its copy of the item'; GetItem = ''; SetItem = '$Item.Text = "other"'; Message = 'not as wanted' }
        ) {
            $script = New-Variant -GetItem $GetItem -SetItem $SetItem
            $failure = Assert-Failure -Run (Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)) -Code 70 -Kind 'internal'
            $failure.message | Should -Match $Message
            $failure.hint | Should -Match 'finished changing 0 item'
            Join-Path -Path $Folder -ChildPath '2' | Should -Not -Exist
        }

        It 'gives SetItem the approved item, whatever TestItem did to its own copy' {
            $script = New-Variant -TestItem 'if (-not (Test-Path -LiteralPath $Item.Path)) { $Item.Text = "other" }'
            $result = Get-Success (Invoke-Fixture -Script $script -Argument '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token))
            $result.items[0].item.Text | Should -Be 'hello'
            Get-Content -LiteralPath (Join-Path -Path $Folder -ChildPath '1/file.txt') -Raw | Should -Be 'hello'
        }

        It 'says how far it got when a change fails' {
            $token = Get-Token -Argument '-Path', $Folder, '-Mode', 'failsecond'
            $failure = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'failsecond', '-Apply', '-PlanToken', $token) -Code 70 -Kind 'internal'
            $failure.hint | Should -Match 'finished changing 1 item'
            Join-Path -Path $Folder -ChildPath '1/file.txt' | Should -Exist
        }

        It 'checks each path again right before it is changed' {
            $token = Get-Token -Argument '-Path', $Folder, '-Mode', 'swap'
            $failure = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'swap', '-Apply', '-PlanToken', $token) -Code 77 -Kind 'refused'
            $failure.hint | Should -Match 'finished changing 1 item'
            @(Get-ChildItem -LiteralPath $Outside -Force).Count | Should -Be 0
        }
    }

    Context 'script failures' {
        It 'exits 70 without the error text for <Mode>, even in a script that silences errors' -ForEach @(
            @{ Mode = 'throw' }
            @{ Mode = 'cmdleterror' }
            @{ Mode = 'continue' }
            @{ Mode = 'nativefail' }
        ) {
            $run = Invoke-Fixture -Argument '-Path', $Folder, '-Mode', $Mode -Environment @{ AGENT_CONTRACT_TEST_MISTAKE = 'silent' }
            $null = Assert-Failure -Run $run -Code 70 -Kind 'internal' -NoWrite
            $run.Err | Should -Not -Match 'hunter2|nope|   at |ScriptBlock'
        }

        It 'exits 70 when <Block> is left with <Statement>' -ForEach @(
            foreach ($block in 'GetItem', 'TestItem', 'SetItem') {
                foreach ($statement in 'break', 'continue', 'exit 0') { @{ Block = $block; Statement = $statement } }
            }
        ) {
            $change = @{ $Block = $Statement }
            $run = Invoke-Fixture -Script (New-Variant @change) -Argument '-Path', $Folder, '-Apply', '-PlanToken', (Get-Token)
            (Assert-Failure -Run $run -Code 70 -Kind 'internal' -NoWrite).message | Should -Match 'left with break, continue or exit'
        }

        It 'exits 70 for the script mistake <Mode>' -ForEach @(
            @{ Mode = 'badkind'; Message = 'unknown failure kind' }
            @{ Mode = 'nopath'; Message = 'has no Path value' }
            @{ Mode = 'badvalue'; Message = 'When value that is not' }
            @{ Mode = 'badtype'; Message = 'not a hashtable or custom object' }
            @{ Mode = 'badtest'; Message = 'did not return one boolean' }
        ) {
            (Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', $Mode) -Code 70 -Kind 'internal' -NoWrite).message | Should -Match $Message
        }

        It 'exits 70 on every run, -Describe included, when the parameter table is wrong: <Mistake>' -ForEach @(
            @{ Mistake = 'extra'; Message = '-Text has no entry' }
            @{ Mistake = 'missing'; Message = 'does not declare -Other' }
            @{ Mistake = 'wrongrule'; Message = "does not apply, 'Min'" }
            @{ Mistake = 'type'; Message = '-Count has an unknown Type' }
            @{ Mistake = 'cap'; Message = 'MaxItem is less than 1' }
        ) {
            $run = Invoke-Fixture -Argument '-Describe' -Environment @{ AGENT_CONTRACT_TEST_MISTAKE = $Mistake }
            (Assert-Failure -Run $run -Code 70 -Kind 'internal').message | Should -Match $Message
        }

        It 'exits 70 on every run, -Describe included, when the script declares <Name>' -ForEach @(
            @{ Name = 'a high ConfirmImpact'; Old = '(SupportsShouldProcess)'; New = "(SupportsShouldProcess, ConfirmImpact = 'High')"; Message = 'ConfirmImpact is High' }
            @{ Name = 'a mandatory parameter'; Old = '[string]$Count'; New = '[Parameter(Mandatory)][string]$Count'; Message = '-Count is Mandatory' }
            @{ Name = 'a validation attribute'; Old = '[string]$Count'; New = "[ValidateSet('2')][string]`$Count"; Message = '-Count has a validation attribute' }
            @{ Name = 'a number type'; Old = '[string]$Count'; New = '[int]$Count'; Message = '-Count is not declared as \[String\]' }
            @{ Name = 'a string for a switch entry'; Old = "Type = 'string'; Default = 'hello'"; New = "Type = 'switch'"; Message = '-Text is not declared as \[Switch\]' }
            @{ Name = 'a string for -Apply'; Old = '[switch]$Apply'; New = '[string]$Apply'; Message = '-Apply is not declared as \[Switch\]' }
            @{ Name = 'a default below the range'; Old = 'Default = 2'; New = 'Default = 0'; Message = 'Default of -Count is out of range' }
            @{ Name = 'a default above the range'; Old = 'Default = 2'; New = 'Default = 10'; Message = 'Default of -Count is out of range' }
            @{ Name = 'a default that is not a number'; Old = 'Default = 2'; New = "Default = 'two'"; Message = 'Default of -Count is not a whole number' }
            @{ Name = 'a misspelled rule next to one named Keys'; Old = 'Minimum = 1'; New = "Min = 1; Keys = 'Type'"; Message = "does not apply, 'Min'" }
        ) {
            $script = New-Variant -Edit @{ $Old = $New }
            (Assert-Failure -Run (Invoke-Fixture -Script $script -Argument '-Describe', '-Count', '2') -Code 70 -Kind 'internal').message | Should -Match $Message
        }

        It 'passes on a kind, message and hint from Exit-AgentContract' {
            $failure = Assert-Failure -Run (Invoke-Fixture -Argument '-Path', $Folder, '-Mode', 'notfound') -Code 66 -Kind 'not_found' -NoWrite
            $failure.message, $failure.hint | Should -Be @('No such record.', 'Check the name.')
        }
    }
}
