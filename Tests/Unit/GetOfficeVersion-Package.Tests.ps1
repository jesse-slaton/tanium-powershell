#Requires -Version 5.1
# Pester tests for Packages/Office/GetOfficeVersion-Package.ps1
# Behavior tests mock the registry reader, the web request and, where a case needs it, the export
# cmdlets, and never execute the script body in this process. The inlined functions are extracted
# as top-level functions with Get-ScriptFunctionDefinition. One test runs the script in a child
# process, and only with -WhatIf, which reads no registry value and makes no web request.

BeforeDiscovery {
    $script:onWindows = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
}

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    $script:ScriptAst = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)

    # releaseDate in the list's own 'yyyy MMM dd' form; endOfSupportDate in ISO 8601, which
    # ConvertFrom-Json types as [datetime] on PowerShell 7 but not on 5.1. The third entry has an
    # ISO releaseDate, the form that broke ParseExact on 7.
    $script:ListJson = @'
{ "data": [
  { "version": "2408", "channel": "Current Channel", "build": "17928.20114", "fullBuild": "16.0.17928.20114", "releaseDate": "2024 Aug 27", "endOfSupportDate": "2025-02-11T00:00:00" },
  { "version": "2402", "channel": "Semi-Annual Enterprise Channel", "build": "17328.20550", "fullBuild": "16.0.17328.20550", "releaseDate": "2024 Aug 13", "endOfSupportDate": "N/A" },
  { "version": "2408", "channel": "Monthly Enterprise Channel", "build": "17928.20114", "fullBuild": "16.0.17928.20114", "releaseDate": "2024-09-10T00:00:00", "endOfSupportDate": "" }
] }
'@
}

Describe 'Get-OfficeC2RConfigurationValue' {
    It 'returns $null or a hashtable without throwing for a value that does not exist' -Skip:(-not $script:onWindows) {
        # Skipped off Windows only: the registry exists nowhere else.
        $result = Get-OfficeC2RConfigurationValue -Name 'NoSuchValue-OfficeVersionTests'
        if ($null -ne $result) {
            $result | Should -BeOfType [hashtable]
            $result.ContainsKey('NoSuchValue-OfficeVersionTests') | Should -BeTrue
            $result['NoSuchValue-OfficeVersionTests'] | Should -BeNullOrEmpty
        }
    }

    # The package promises the 64-bit view even from a 32-bit host, where the default view is
    # redirected to WOW6432Node. That cannot be exercised off a 32-bit Windows host, so this checks
    # the code: every OpenBaseKey call in the script passes Registry64, and the helper does not read
    # through the registry provider, which follows the host's view.
    It 'opens HKLM through the 64-bit registry view so a 32-bit host is not redirected' {
        $calls = @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'OpenBaseKey' }, $true))
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            $call.Arguments.Count | Should -Be 2
            $call.Arguments[0].Extent.Text | Should -Be '[Microsoft.Win32.RegistryHive]::LocalMachine'
            $call.Arguments[1].Extent.Text | Should -Be '[Microsoft.Win32.RegistryView]::Registry64'
        }
        $helperAst = (Get-Command -Name Get-OfficeC2RConfigurationValue).ScriptBlock.Ast
        @($helperAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match '^Get-Item(Property)?$|^Get-ChildItem$' }, $true)) | Should -BeNullOrEmpty
    }

    # An access-denied OpenSubKey throws inside the helper's try/finally. Without Stop that .NET
    # exception is only statement-terminating and never reaches the caller's catch, so the caller
    # reports "not installed". That cannot be reproduced off Windows (the registry API fails earlier
    # there), so this checks the helper still sets the preference.
    It 'makes every failure terminating' {
        $ast = (Get-Command -Name Get-OfficeC2RConfigurationValue).ScriptBlock.Ast
        $stop = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$ErrorActionPreference' -and
                $node.Right.Extent.Text -eq "'Stop'"
            }, $true)
        @($stop).Count | Should -Be 1
    }

    It 'throws, rather than returning $null, when the registry cannot be read' -Skip:$script:onWindows {
        # Off Windows the registry API is not supported, which stands in for a failing read.
        { Get-OfficeC2RConfigurationValue -Name 'VersionToReport' } | Should -Throw
    }
}

Describe 'Get-OfficeC2RVersion' {
    BeforeEach {
        Mock Get-OfficeC2RConfigurationValue { @{ VersionToReport = '16.0.17928.20114' } }
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = $script:ListJson } }
    }

    It 'outputs one typed object per entry matching the installed build' {
        $result = @(Get-OfficeC2RVersion)
        $result.Count | Should -Be 2
        $result[0].Version | Should -Be '2408'
        $result[0].Channel | Should -Be 'Current Channel'
        $result[0].Build | Should -BeOfType [version]
        $result[0].Build | Should -Be ([version]'17928.20114')
        $result[0].ReleaseDate | Should -BeOfType [datetime]
        $result[0].ReleaseDate.Date | Should -Be ([datetime]'2024-08-27')
        $result[1].Channel | Should -Be 'Monthly Enterprise Channel'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://functions.office365versions.com/api/getjson?name=all' }
    }

    It 'asks the registry reader only for VersionToReport' {
        $null = @(Get-OfficeC2RVersion)
        Should -Invoke Get-OfficeC2RConfigurationValue -Times 1 -Exactly -ParameterFilter { @($Name).Count -eq 1 -and $Name[0] -eq 'VersionToReport' }
    }

    It 'passes -TimeoutSec 30 and -UseBasicParsing to the download' {
        $null = @(Get-OfficeC2RVersion)
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $TimeoutSec -eq 30 -and $UseBasicParsing }
    }

    It 'types ISO 8601 dates as [datetime] on every edition and keeps other text' {
        $result = @(Get-OfficeC2RVersion)
        $result[0].EndOfSupportDate | Should -BeOfType [datetime]
        $result[0].EndOfSupportDate.Date | Should -Be ([datetime]'2025-02-11')
        $result[1].ReleaseDate | Should -BeOfType [datetime]
        $result[1].ReleaseDate.Date | Should -Be ([datetime]'2024-09-10')
        $result[1].EndOfSupportDate | Should -BeNullOrEmpty
    }

    It 'keeps the text of a date the list does not hold as a date' {
        Mock Get-OfficeC2RConfigurationValue { @{ VersionToReport = '16.0.17328.20550' } }
        $result = @(Get-OfficeC2RVersion)
        $result.Count | Should -Be 1
        $result[0].EndOfSupportDate | Should -BeExactly 'N/A'
    }

    It 'outputs nothing when no entry matches' {
        Mock Get-OfficeC2RConfigurationValue { @{ VersionToReport = '16.0.99999.99999' } }
        Get-OfficeC2RVersion | Should -BeNullOrEmpty
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
    }

    It 'writes an error and downloads nothing when <Case>' -ForEach @(
        @{ Case = 'the Configuration key is missing'; Config = $null; Pattern = 'not found' }
        @{ Case = 'VersionToReport is not set'; Config = @{ VersionToReport = $null }; Pattern = 'VersionToReport value is not set' }
        @{ Case = 'VersionToReport is not a version'; Config = @{ VersionToReport = 'garbage' }; Pattern = "not a version: 'garbage'" }
    ) {
        Mock Get-OfficeC2RConfigurationValue { $Config }
        $result = Get-OfficeC2RVersion -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match $Pattern
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }

    It 'writes the registry error, not a not-installed one, and downloads nothing when the read fails' {
        Mock Get-OfficeC2RConfigurationValue { throw (New-Object System.UnauthorizedAccessException -ArgumentList 'Access to the registry key is denied.') }
        $result = Get-OfficeC2RVersion -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match 'registry key is denied'
        "$err" | Should -Not -Match 'may not be installed'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }

    It 'throws when the download fails' {
        Mock Invoke-WebRequest { throw 'no network' }
        { Get-OfficeC2RVersion } | Should -Throw '*no network*'
    }
}

Describe 'Get-OfficeC2RVersion with the real registry reader' {
    It 'reports a failing real registry read as itself, not as not-installed, and downloads nothing' -Skip:$script:onWindows {
        # Skipped on Windows only, where the real read can succeed. Off Windows it fails (no
        # registry), so the not-installed text must not appear.
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = $script:ListJson } }
        $result = Get-OfficeC2RVersion -ErrorVariable err -ErrorAction SilentlyContinue
        $result | Should -BeNullOrEmpty
        $err | Should -Not -BeNullOrEmpty
        "$err" | Should -Match 'not supported'
        "$err" | Should -Not -Match 'may not be installed'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }
}

Describe 'Invoke-OfficeVersionExport' {
    BeforeEach {
        # The package writes to the current directory, so each test works in a fresh one.
        $script:Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Work
        Push-Location -LiteralPath $script:Work
        $script:OutFile = Join-Path $script:Work 'FilteredVersions.xml'
        Mock Get-OfficeC2RConfigurationValue { @{ VersionToReport = '16.0.17928.20114' } }
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = $script:ListJson } }
    }

    AfterEach {
        Pop-Location
    }

    # Runs the function and returns its output split into the exit code and the error records.
    # 2>&1 puts the error stream in the same list; -ErrorAction Continue is the script default.
    BeforeAll {
        function Invoke-Export {
            param([switch]$WhatIf)
            $all = @(if ($WhatIf) { Invoke-OfficeVersionExport -WhatIf 2>&1 } else { Invoke-OfficeVersionExport 2>&1 })
            [pscustomobject]@{
                Codes  = @($all | Where-Object { $_ -is [int] })
                Errors = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
                Other  = @($all | Where-Object { $_ -isnot [int] -and $_ -isnot [System.Management.Automation.ErrorRecord] })
            }
        }
    }

    It 'writes the file when the current directory name contains wildcard characters' {
        $bracketed = Join-Path $TestDrive ('[x] ' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $bracketed
        Push-Location -LiteralPath $bracketed
        try {
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 0
            $r.Errors.Count | Should -Be 0
            (Get-ChildItem -LiteralPath $bracketed -Force).Name | Should -Be @('FilteredVersions.xml')
        }
        finally {
            Pop-Location
        }
    }

    It 'exports the matching records to FilteredVersions.xml, returns 0 and writes no error' {
        $r = Invoke-Export
        $r.Codes.Count | Should -Be 1
        $r.Codes[0] | Should -Be 0
        $r.Errors.Count | Should -Be 0
        $r.Other.Count | Should -Be 0
        Test-Path -LiteralPath $script:OutFile | Should -BeTrue
        @(Get-ChildItem -LiteralPath $script:Work -Force -Filter '*.tmp') | Should -BeNullOrEmpty
        $back = @(Import-Clixml -Path $script:OutFile)
        $back.Count | Should -Be 2
        $back[0].Channel | Should -Be 'Current Channel'
        $back[0].Build | Should -BeOfType [version]
        $back[0].ReleaseDate | Should -BeOfType [datetime]
        $back[1].Channel | Should -Be 'Monthly Enterprise Channel'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $TimeoutSec -eq 30 }
    }

    It 'writes the file in the current directory' {
        $null = Invoke-Export
        (Get-ChildItem -LiteralPath $script:Work -Force).Name | Should -Be @('FilteredVersions.xml')
    }

    It 'replaces an existing FilteredVersions.xml on a rerun (R-22)' {
        Set-Content -LiteralPath $script:OutFile -Value 'old content'
        $first = Invoke-Export
        $first.Codes[0] | Should -Be 0
        (Get-Content -LiteralPath $script:OutFile -Raw) | Should -Not -Match 'old content'
        $once = Get-Content -LiteralPath $script:OutFile -Raw
        $second = Invoke-Export
        $second.Codes[0] | Should -Be 0
        (Get-Content -LiteralPath $script:OutFile -Raw) | Should -BeExactly $once
        @(Get-ChildItem -LiteralPath $script:Work -Force -Filter '*.tmp') | Should -BeNullOrEmpty
    }

    It 'writes an empty list and returns 0 when no entry matches the installed build' {
        Mock Get-OfficeC2RConfigurationValue { @{ VersionToReport = '16.0.99999.99999' } }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 0
        $r.Errors.Count | Should -Be 0
        Test-Path -LiteralPath $script:OutFile | Should -BeTrue
        @(Import-Clixml -Path $script:OutFile).Count | Should -Be 0
    }

    It 'does nothing under -WhatIf: no registry read, no request, no file' {
        $r = Invoke-Export -WhatIf
        $r.Codes.Count | Should -Be 1
        $r.Codes[0] | Should -Be 0
        $r.Errors.Count | Should -Be 0
        Should -Invoke Get-OfficeC2RConfigurationValue -Times 0 -Exactly
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
    }

    It 'leaves an existing file untouched under -WhatIf' {
        Set-Content -LiteralPath $script:OutFile -Value 'old content'
        $null = Invoke-Export -WhatIf
        (Get-Content -LiteralPath $script:OutFile -Raw).Trim() | Should -BeExactly 'old content'
    }

    Context 'a failure returns 1 with one error, and leaves no file and no temporary file' {
        It 'when the registry read fails, and downloads nothing' {
            Mock Get-OfficeC2RConfigurationValue { throw (New-Object System.UnauthorizedAccessException -ArgumentList 'Access to the registry key is denied.') }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'Could not look up the installed Office build'
            "$($r.Errors[0])" | Should -Match 'registry key is denied'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
        }

        It 'when Office Click-to-Run is not installed, and downloads nothing' {
            Mock Get-OfficeC2RConfigurationValue { $null }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'not found'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
        }

        It 'when VersionToReport is not a version, and downloads nothing' {
            Mock Get-OfficeC2RConfigurationValue { @{ VersionToReport = 'garbage' } }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match "not a version: 'garbage'"
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'when the download fails' {
            Mock Invoke-WebRequest { throw 'no network' }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'Could not look up the installed Office build.*no network'
            (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
        }

        It 'when the export fails after writing part of the file' {
            Mock Export-Clixml {
                Set-Content -LiteralPath $LiteralPath -Value 'partial'
                throw 'The disk is full.'
            }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'Could not write .*FilteredVersions\.xml.*disk is full'
            Test-Path -LiteralPath $script:OutFile | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:Work -Force -Filter '*.tmp') | Should -BeNullOrEmpty
        }

        It 'when moving the finished file into place fails' {
            Mock Move-OfficeVersionFile { throw 'The file is in use.' }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'file is in use'
            Test-Path -LiteralPath $script:OutFile | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:Work -Force -Filter '*.tmp') | Should -BeNullOrEmpty
        }

        It 'when moving the finished file into place writes a non-terminating error' {
            # Without -ErrorAction Stop on Move-OfficeVersionFile the catch would never run and the run would
            # return 0 with no file.
            Mock Move-OfficeVersionFile { Write-Error 'non-terminating move error' }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'non-terminating move error'
            Test-Path -LiteralPath $script:OutFile | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:Work -Force -Filter '*.tmp') | Should -BeNullOrEmpty
        }

        It 'when the list has an entry without endOfSupportDate (strict mode 3.0)' {
            # Declared in .NOTES: the module did not set strict mode, so the source wrote the
            # record; this script fails the run instead.
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{ "data": [ { "version": "2408", "channel": "Current Channel", "build": "17928.20114", "fullBuild": "16.0.17928.20114", "releaseDate": "2024 Aug 27" } ] }' } }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'Could not look up the installed Office build.*endOfSupportDate'
            (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
        }

        It 'when the list has no data property (strict mode 3.0)' {
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{ "other": [] }' } }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'Could not look up the installed Office build'
            (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
        }

        It 'when the list data is null (strict mode 3.0)' {
            # @($null) is one $null entry, and strict mode throws on its missing fullBuild, so a
            # null feed is a lookup failure, not an empty list.
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{ "data": null }' } }
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'Could not look up the installed Office build'
            (Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
        }

        It 'when FilteredVersions.xml is a directory, before any lookup' {
            $dir = $script:OutFile
            $null = New-Item -ItemType Directory -Path $dir
            Set-Content -LiteralPath (Join-Path $dir 'child.txt') -Value 'x'
            $r = Invoke-Export
            $r.Codes[0] | Should -Be 1
            $r.Errors.Count | Should -Be 1
            "$($r.Errors[0])" | Should -Match 'is a directory'
            Should -Invoke Get-OfficeC2RConfigurationValue -Times 0 -Exactly
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            (Test-Path -LiteralPath (Join-Path $dir 'child.txt')) | Should -BeTrue
        }
    }

    It 'keeps the previous FilteredVersions.xml when a rerun fails to download' {
        Set-Content -LiteralPath $script:OutFile -Value 'previous good content'
        Mock Invoke-WebRequest { throw 'no network' }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 1
        (Get-Content -LiteralPath $script:OutFile -Raw).Trim() | Should -BeExactly 'previous good content'
    }

    It 'keeps the previous FilteredVersions.xml when a rerun fails to export' {
        Set-Content -LiteralPath $script:OutFile -Value 'previous good content'
        Mock Export-Clixml {
            Set-Content -LiteralPath $LiteralPath -Value 'partial'
            throw 'The disk is full.'
        }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 1
        $r.Errors.Count | Should -Be 1
        "$($r.Errors[0])" | Should -Match 'disk is full'
        (Get-Content -LiteralPath $script:OutFile -Raw).Trim() | Should -BeExactly 'previous good content'
        @(Get-ChildItem -LiteralPath $script:Work -Force -Filter '*.tmp') | Should -BeNullOrEmpty
    }

    It 'writes a per-run temporary file in the work directory, named FilteredVersions.xml plus 32 hex digits plus .tmp' {
        $script:Seen = $null
        Mock Export-Clixml { $script:Seen = "$LiteralPath"; Set-Content -LiteralPath $LiteralPath -Value 'x' }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 0
        (Split-Path -Parent $script:Seen) | Should -BeExactly $script:Work
        (Split-Path -Leaf $script:Seen) | Should -Match '^FilteredVersions\.xml\.[0-9a-f]{32}\.tmp$'
    }

    It 'uses a different temporary path on each call' {
        $script:SeenList = New-Object System.Collections.ArrayList
        Mock Export-Clixml { $null = $script:SeenList.Add("$LiteralPath"); Set-Content -LiteralPath $LiteralPath -Value 'x' }
        $null = Invoke-Export
        $firstCall = @($script:SeenList | Select-Object -Unique)
        $null = Invoke-Export
        # The mock runs once per piped record, so compare the distinct paths of each call.
        $firstCall.Count | Should -Be 1
        $all = @($script:SeenList | Select-Object -Unique)
        $all.Count | Should -Be 2
    }

    It 'leaves an unrelated FilteredVersions.xml.tmp file untouched, on success and on failure' {
        $other = Join-Path $script:Work 'FilteredVersions.xml.tmp'
        Set-Content -LiteralPath $other -Value 'someone else'
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 0
        (Get-Content -LiteralPath $other -Raw).Trim() | Should -BeExactly 'someone else'
        Mock Invoke-WebRequest { throw 'no network' }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 1
        (Get-Content -LiteralPath $other -Raw).Trim() | Should -BeExactly 'someone else'
    }

    It 'removes its own temporary file when the lookup fails after the path is chosen' {
        Mock Invoke-WebRequest { throw 'no network' }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 1
        @(Get-ChildItem -LiteralPath $script:Work -Force) | Should -BeNullOrEmpty
    }

    It 'passes -ErrorAction Stop to Export-Clixml so a write error becomes a failure' {
        # Export-Clixml writes a non-terminating error for some failures; without Stop the catch
        # would never run and the script would exit 0 with no file.
        Mock Export-Clixml { Write-Error 'non-terminating write error' }
        $r = Invoke-Export
        $r.Codes[0] | Should -Be 1
        $r.Errors.Count | Should -Be 1
        "$($r.Errors[0])" | Should -Match 'non-terminating write error'
        Test-Path -LiteralPath $script:OutFile | Should -BeFalse
    }
}

Describe 'Move-OfficeVersionFile' {
    BeforeEach {
        $script:src = Join-Path $TestDrive 'src.tmp'
        $script:dst = Join-Path $TestDrive 'dst.xml'
    }

    It 'replaces an existing file with the new content' {
        Set-Content -LiteralPath $script:dst -Value 'old'
        Set-Content -LiteralPath $script:src -Value 'new'
        Move-OfficeVersionFile -Source $script:src -Destination $script:dst
        @(Get-Content -LiteralPath $script:dst) | Should -Be @('new')
        Test-Path -LiteralPath $script:src | Should -BeFalse
    }

    It 'moves the file when there is no target' {
        Set-Content -LiteralPath $script:src -Value 'new'
        Move-OfficeVersionFile -Source $script:src -Destination $script:dst
        @(Get-Content -LiteralPath $script:dst) | Should -Be @('new')
        Test-Path -LiteralPath $script:src | Should -BeFalse
    }

    It 'leaves the existing target with its original content when the replace fails' {
        Set-Content -LiteralPath $script:dst -Value 'old'
        { Move-OfficeVersionFile -Source (Join-Path $TestDrive 'missing.tmp') -Destination $script:dst -ErrorAction Stop } | Should -Throw
        @(Get-Content -LiteralPath $script:dst) | Should -Be @('old')
    }
}

Describe 'GetOfficeVersion-Package.ps1 structure' {
    It 'declares [CmdletBinding(SupportsShouldProcess)] with an empty param block (R-23)' {
        $attr = @($script:ScriptAst.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
        $attr.Count | Should -Be 1
        @($attr[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'SupportsShouldProcess' }).Count | Should -Be 1
        @($script:ScriptAst.ParamBlock.Parameters).Count | Should -Be 0
    }

    It 'asks ShouldProcess before it reads the registry, downloads or writes' {
        $export = (Get-Command -Name Invoke-OfficeVersionExport).ScriptBlock.Ast
        $should = @($export.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'ShouldProcess' }, $true))
        $should.Count | Should -Be 1
        $gated = @($export.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Get-OfficeC2RVersion', 'Export-Clixml', 'Move-OfficeVersionFile') }, $true))
        $gated.Count | Should -Be 3
        foreach ($call in $gated) {
            $call.Extent.StartOffset | Should -BeGreaterThan $should[0].Extent.StartOffset -Because "$($call.GetCommandName()) must come after ShouldProcess"
        }
    }

    It 'has a script body that is one call plus the exit' {
        $body = @($script:ScriptAst.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $body.Count | Should -Be 2
        $body[0].Extent.Text | Should -Be 'Set-StrictMode -Version 3.0'
        $body[1] | Should -BeOfType [System.Management.Automation.Language.ExitStatementAst]
        $calls = @($body[1].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $calls.Count | Should -Be 1
        $calls[0].GetCommandName() | Should -Be 'Invoke-OfficeVersionExport'
    }

    It 'defines exactly the four top-level functions, and the date converter nested' {
        $names = @($script:ScriptAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
        $names | Should -Be @('Get-OfficeC2RConfigurationValue', 'Get-OfficeC2RVersion', 'Move-OfficeVersionFile', 'Invoke-OfficeVersionExport')
        $nested = @((Get-Command -Name Get-OfficeC2RVersion).ScriptBlock.Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-OfficeC2RDate' }, $true))
        $nested.Count | Should -Be 1
    }

    It 'imports no module and requires none' {
        $imports = @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match '^(Import-Module|Install-Module|Add-Type|Invoke-Expression)$' }, $true))
        $imports.Count | Should -Be 0
        @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.UsingStatementAst] }, $true)).Count | Should -Be 0
        @($script:ScriptAst.ScriptRequirements.RequiredModules).Count | Should -Be 0
        $script:Target.Path | Should -Not -BeNullOrEmpty
        @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Import-OfficeC2RModule' }, $true)).Count | Should -Be 0
        @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq 'PSScriptRoot' }, $true)).Count | Should -Be 0
    }

    It 'changes no TLS setting' {
        (Get-Content -LiteralPath $script:Target.Path -Raw) | Should -Not -Match 'SecurityProtocol|ServicePointManager'
    }

    It 'sets a request timeout in exactly one place' {
        $web = @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-WebRequest' }, $true))
        $web.Count | Should -Be 1
        $params = @($web[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })
        $timeout = @($params | Where-Object { $_.ParameterName -eq 'TimeoutSec' })
        $timeout.Count | Should -Be 1
        $index = [array]::IndexOf(@($web[0].CommandElements), $timeout[0])
        $web[0].CommandElements[$index + 1].Extent.Text | Should -Be '30'
    }

    # ShouldProcess already asked once. -WhatIf/-Confirm cannot be exercised on the inner cmdlets
    # (a prompt needs a host that answers), so this checks the call sites, as the drive-health
    # package does for Stop-Process.
    It 'passes -WhatIf:$false -Confirm:$false to the temporary-file export and the cleanup' {
        $export = (Get-Command -Name Invoke-OfficeVersionExport).ScriptBlock.Ast
        $calls = @($export.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Export-Clixml', 'Remove-Item') }, $true))
        $calls.Count | Should -Be 2
        foreach ($call in $calls) {
            $call.Extent.Text | Should -Match '-WhatIf:\$false' -Because $call.GetCommandName()
            $call.Extent.Text | Should -Match '-Confirm:\$false' -Because $call.GetCommandName()
        }
    }

    It 'moves with File.Replace (NullString backup) or File.Move, and the call site stops on error' {
        $text = Get-Content -LiteralPath $script:Target.Path -Raw
        $text | Should -Match '\[System\.IO\.File\]::Replace\(\$Source, \$Destination, \[NullString\]::Value\)'
        $text | Should -Match '\[System\.IO\.File\]::Move\(\$Source, \$Destination\)'
        $export = (Get-Command -Name Invoke-OfficeVersionExport).ScriptBlock.Ast
        $call = @($export.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Move-OfficeVersionFile' }, $true))
        $call.Count | Should -Be 1
        $call[0].Extent.Text | Should -Match '-ErrorAction Stop'
    }

    It 'exports with -ErrorAction Stop' {
        $export = @($script:ScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Export-Clixml' }, $true))
        $export.Count | Should -Be 1
        $export[0].Extent.Text | Should -Match '-ErrorAction Stop'
    }

    It 'names the provenance and the pinned SHA in .NOTES' {
        $text = Get-Content -LiteralPath $script:Target.Path -Raw
        $text | Should -Match ([regex]::Escape('Imported from jesse-slaton/powershell-utilities at 759837f06d42a6d10c38da2dfbaf247572b1e033, from Scripts/Office/GetOfficeVersion-Package.ps1, Modules/OfficeC2R/Public/Get-OfficeC2RVersion.ps1, Modules/OfficeC2R/Private/OfficeC2RRegistry.ps1.'))
    }
}

Describe 'GetOfficeVersion-Package.ps1 run as a script with -WhatIf' {
    It 'exits 0, reads nothing, downloads nothing and writes no file' {
        # -WhatIf is the only way this test runs the script body: ShouldProcess is asked before any
        # registry read or request, so it behaves the same on every OS.
        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $work
        $shell = (Get-Process -Id $PID).Path
        Push-Location -LiteralPath $work
        try {
            # 5.1 under the CI shell's Stop preference turns the child's stderr into a
            # terminating error; capture with the preference relaxed.
            $ErrorActionPreference = 'Continue'
            $out = & $shell -NoProfile -NonInteractive -File $script:Target.Path -WhatIf 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }
        $code | Should -Be 0 -Because ($out | Out-String)
        ($out | Out-String) | Should -Match 'FilteredVersions\.xml'
        ($out | Out-String) | Should -Not -Match 'Could not'
        (Get-ChildItem -LiteralPath $work -Force) | Should -BeNullOrEmpty
    }
}

Describe 'GetOfficeVersion-Package.ps1 run as a script with -Confirm on a host that cannot prompt' {
    It 'exits 1 with the confirmation error, reaches no lookup and writes no file' {
        # -NonInteractive makes ShouldProcess throw for -Confirm. The lookup is not reached when
        # the output has no "Could not look up" error (on a non-Windows host the lookup would
        # fail with a registry error; on Windows it would read the registry and download), and no
        # file is written.
        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $work
        $shell = (Get-Process -Id $PID).Path
        # The CI shell runs with $ErrorActionPreference = 'stop', and Windows PowerShell 5.1 turns
        # a child's stderr captured by 2>&1 into error records, so the first one would end the test.
        $ErrorActionPreference = 'Continue'
        Push-Location -LiteralPath $work
        try {
            $out = & $shell -NoProfile -NonInteractive -File $script:Target.Path -Confirm 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }
        $text = ($out | Out-String)
        $code | Should -Be 1 -Because $text
        $text | Should -Match 'Could not confirm writing'
        $text | Should -Not -Match 'Could not look up'
        $text | Should -Not -Match 'Could not write'
        (Get-ChildItem -LiteralPath $work -Force) | Should -BeNullOrEmpty
    }
}
