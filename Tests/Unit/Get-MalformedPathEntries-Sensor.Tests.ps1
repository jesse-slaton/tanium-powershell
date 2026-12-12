#Requires -Version 5.1
# Pester tests for Sensors/Get-MalformedPathEntries-Sensor.ps1
# The sensor only reads the artifact the Export-MalformedPathEntries package writes. Behavior
# tests extract the script's top-level functions (never the body), point the client directory at
# the per-test drive, and build every fixture with the package's real snapshot writer. The
# clock is injected with -NowUtc. No registry, network or live PATH is touched.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    # The real writer, extracted by name from the package so the fixtures match what it publishes.
    $package = Resolve-ScriptUnderTest -Name 'Export-MalformedPathEntries-Package' -Category 'Packages/System'
    if ($package.Status -ne 'Found') { throw $package.Message }
    . (Get-ScriptFunctionDefinition -Path $package.Path -Name 'ConvertTo-MalformedPathSnapshotText')

    $script:Now = [DateTime]::new(2026, 12, 11, 12, 0, 0, [DateTimeKind]::Utc)
    $script:Header = '"Entry","Issue","SuggestedEntry","CollectedAtUtc"'
    $script:Prefix = 'PATH results unavailable|Sensor error|'
    $script:Rerun = 'run the Export-MalformedPathEntries package'

    function Write-TestArtifact {
        param([string]$Directory, [string]$Text)
        $folder = Join-Path $Directory 'Tools\MalformedPathEntries'
        $null = New-Item -Path $folder -ItemType Directory -Force
        [System.IO.File]::WriteAllText((Join-Path $folder 'malformed-path-entries.csv'), $Text, (New-Object System.Text.UTF8Encoding $true))
    }

    function New-TestFinding {
        param([string]$Entry, [string]$Issue = 'Non-existent directory', [string]$SuggestedEntry = 'Delete')
        [pscustomobject]@{ Entry = $Entry; Issue = $Issue; SuggestedEntry = $SuggestedEntry }
    }

    function Get-TestRow {
        param([hashtable]$Splat = @{})
        @(Get-MalformedPathRow -NowUtc $script:Now @Splat)
    }
}

Describe 'Get-MalformedPathRow' {
    BeforeEach {
        # A fresh client directory per test; $TestDrive persists across the tests of a Describe.
        $script:clientDir = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        $script:fresh = $script:Now.AddHours(-1)
        Mock Get-MalformedPathClientCandidate { $script:clientDir }
    }

    Context 'findings' {
        It 'emits nothing for a healthy snapshot (only the metadata record)' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -BeNullOrEmpty
        }

        It 'emits one three-column row per finding, in file order' {
            $findings = @(
                (New-TestFinding 'C:\B')
                (New-TestFinding 'C:\A' 'Duplicate entry')
                (New-TestFinding 'C:\C' 'Unbalanced double-quotes, suggest removal' 'C:\C')
            )
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding $findings -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @(
                'C:\B|Non-existent directory|Delete'
                'C:\A|Duplicate entry|Delete'
                'C:\C|Unbalanced double-quotes, suggest removal|C:\C'
            )
        }

        It 'keeps the raw values through the file and normalizes only the row' {
            $entry = "C:\a|b`r`nc`td,e `"q`" " + [char]0x00E9
            $findings = @(New-TestFinding $entry 'Issue|with pipe' '')
            $text = ConvertTo-MalformedPathSnapshotText -Finding $findings -CollectedAtUtc $script:fresh
            Write-TestArtifact $script:clientDir $text

            $snapshot = ConvertFrom-MalformedPathSnapshot -Text ([System.IO.File]::ReadAllText((Join-Path $script:clientDir 'Tools\MalformedPathEntries\malformed-path-entries.csv')))
            $snapshot.Findings[0].Entry | Should -BeExactly $entry
            $snapshot.Findings[0].Issue | Should -BeExactly 'Issue|with pipe'
            $snapshot.Findings[0].SuggestedEntry | Should -BeExactly ''

            $rows = @(Get-TestRow)
            $rows.Count | Should -Be 1
            $rows[0] | Should -BeExactly ("C:\a b c`td,e `"q`" " + [char]0x00E9 + '|Issue with pipe|')
            @($rows[0] -split '\|').Count | Should -Be 3
        }

        It 'keeps an empty Entry and an empty SuggestedEntry as empty columns' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding '' 'Empty or blank entry' '') -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @('|Empty or blank entry|')
        }

        It 'uses the clock when -NowUtc is not given' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\x') -CollectedAtUtc ([DateTime]::UtcNow.AddMinutes(-5)))
            @(Get-MalformedPathRow) | Should -Be @('C:\x|Non-existent directory|Delete')
        }
    }

    Context 'missing, empty and unreadable' {
        It 'reports missing when the folder does not exist (DirectoryNotFoundException)' {
            Get-TestRow | Should -Be @("${script:Prefix}PATH results have not been collected; $script:Rerun")
        }

        It 'reports missing when the folder exists and the file does not (FileNotFoundException)' {
            $null = New-Item -Path (Join-Path $script:clientDir 'Tools\MalformedPathEntries') -ItemType Directory -Force
            Get-TestRow | Should -Be @("${script:Prefix}PATH results have not been collected; $script:Rerun")
        }

        It 'reports empty for <Name>' -ForEach @(
            @{ Name = 'a zero-byte file'; Text = '' }
            @{ Name = 'whitespace only'; Text = "  `r`n `t`r`n" }
            @{ Name = 'a header with no metadata record'; Text = "{H}`r`n" }
        ) {
            Write-TestArtifact $script:clientDir $Text.Replace('{H}', $script:Header)
            Get-TestRow | Should -Be @("${script:Prefix}PATH results file is empty; $script:Rerun")
        }

        It 'reports an access failure as unreadable, not as not collected' {
            Mock Read-MalformedPathArtifactText { throw (New-Object System.UnauthorizedAccessException 'Access to the path is denied.') }
            Get-TestRow | Should -Be @("${script:Prefix}PATH results could not be read: Access to the path is denied.; $script:Rerun")
        }

        It 'unwraps a MethodInvocationException to classify a not-found read as missing' {
            Mock Read-MalformedPathArtifactText { [System.IO.File]::ReadAllText((Join-Path $script:clientDir 'nope.csv')) }
            Get-TestRow | Should -Be @("${script:Prefix}PATH results have not been collected; $script:Rerun")
        }

        It 'reports a really unreadable file as unreadable' -Skip:([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:fresh)
            $file = Join-Path $script:clientDir 'Tools\MalformedPathEntries\malformed-path-entries.csv'
            & chmod 000 $file
            try {
                $rows = @(Get-TestRow)
                $rows.Count | Should -Be 1
                $rows[0] | Should -Match ('^' + [regex]::Escape("${script:Prefix}PATH results could not be read: "))
            }
            finally {
                & chmod 644 $file
            }
        }

        It 'reports unreadable when there is no usable Tanium Client directory' {
            Mock Get-MalformedPathClientCandidate { @() }
            Get-TestRow | Should -Be @("${script:Prefix}PATH results could not be read: Tanium Client directory not found; $script:Rerun")
        }
    }

    Context 'schema and metadata' {
        It 'reports unreadable for <Name> and writes no finding' -ForEach @(
            @{ Name = 'a wrong column name'; Reason = 'the header is not Entry,Issue,SuggestedEntry,CollectedAtUtc'
                Text = "`"Entry`",`"Problem`",`"SuggestedEntry`",`"CollectedAtUtc`"`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n" }
            @{ Name = 'columns in the wrong order'; Reason = 'the header is not Entry,Issue,SuggestedEntry,CollectedAtUtc'
                Text = "`"Issue`",`"Entry`",`"SuggestedEntry`",`"CollectedAtUtc`"`r`n`"CollectionSucceeded`",`"`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n" }
            @{ Name = 'an extra column'; Reason = 'the header is not Entry,Issue,SuggestedEntry,CollectedAtUtc'
                Text = "`"Entry`",`"Issue`",`"SuggestedEntry`",`"CollectedAtUtc`",`"Extra`"`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`",`"x`"`r`n" }
            @{ Name = 'a missing column'; Reason = 'the header is not Entry,Issue,SuggestedEntry,CollectedAtUtc'
                Text = "`"Entry`",`"Issue`",`"SuggestedEntry`"`r`n`"`",`"CollectionSucceeded`",`"`"`r`n" }
            @{ Name = 'a first record that is a finding'; Reason = 'the first record is not a metadata record (its Entry is not empty)'
                Text = "{H}`r`n`"C:\x`",`"Duplicate entry`",`"Delete`",`"`"`r`n" }
            @{ Name = 'a first record with another Issue'; Reason = 'the first record is not a metadata record (its Issue is not CollectionSucceeded or CollectionFailed)'
                Text = "{H}`r`n`"`",`"Duplicate entry`",`"Delete`",`"2026-12-11T11:00:00.0000000Z`"`r`n" }
            @{ Name = 'a timestamp that does not parse'; Reason = 'the metadata record has no valid UTC CollectedAtUtc'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"yesterday`"`r`n" }
            @{ Name = 'a timestamp with an offset instead of UTC'; Reason = 'the metadata record has no valid UTC CollectedAtUtc'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000+02:00`"`r`n" }
            @{ Name = 'a missing timestamp'; Reason = 'the metadata record has no valid UTC CollectedAtUtc'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"`"`r`n" }
            @{ Name = 'a second metadata record'; Reason = 'a metadata record appears after the first record'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n`"`",`"CollectionFailed`",`"x`",`"`"`r`n" }
            @{ Name = 'a finding with a timestamp'; Reason = 'a finding has a CollectedAtUtc value'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n`"C:\x`",`"Duplicate entry`",`"Delete`",`"2026-12-11T11:00:00.0000000Z`"`r`n" }
            @{ Name = 'a finding with no Issue'; Reason = 'a finding has no Issue'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n`"C:\x`",`"`",`"Delete`",`"`"`r`n" }
            @{ Name = 'a record with fewer fields than the header'; Reason = 'a record has fewer fields than the header'
                Text = "{H}`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n`"C:\x`",`"Duplicate entry`"`r`n" }
        ) {
            Write-TestArtifact $script:clientDir $Text.Replace('{H}', $script:Header)
            Get-TestRow | Should -Be @("${script:Prefix}PATH results could not be read: $Reason; $script:Rerun")
        }

        It 'reports unreadable for a duplicate header column' {
            Write-TestArtifact $script:clientDir "`"Entry`",`"Entry`",`"SuggestedEntry`",`"CollectedAtUtc`"`r`n`"`",`"x`",`"`",`"y`"`r`n"
            $rows = @(Get-TestRow)
            $rows.Count | Should -Be 1
            $rows[0] | Should -Match ('^' + [regex]::Escape("${script:Prefix}PATH results could not be read: "))
        }

        It 'validates the whole snapshot before it emits any finding' {
            Write-TestArtifact $script:clientDir ("$script:Header`r`n`"`",`"CollectionSucceeded`",`"`",`"2026-12-11T11:00:00.0000000Z`"`r`n" +
                "`"C:\good`",`"Duplicate entry`",`"Delete`",`"`"`r`n`"C:\bad`",`"`",`"Delete`",`"`"`r`n")
            $rows = @(Get-TestRow)
            $rows.Count | Should -Be 1
            $rows[0] | Should -BeLike "${script:Prefix}*a finding has no Issue*"
        }

        It 'puts a schema failure ahead of the stale check' {
            Write-TestArtifact $script:clientDir "$script:Header`r`n`"`",`"CollectionSucceeded`",`"`",`"2020-01-01T00:00:00.0000000Z`"`r`n`"C:\x`",`"`",`"`",`"`"`r`n"
            Get-TestRow | Should -BeLike "${script:Prefix}PATH results could not be read: *"
        }
    }

    Context 'freshness' {
        It 'emits the findings for a snapshot exactly 26 hours old' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\x') -CollectedAtUtc $script:Now.AddHours(-26))
            Get-TestRow | Should -Be @('C:\x|Non-existent directory|Delete')
        }

        It 'reports stale for a snapshot 26 hours and one second old' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\x') -CollectedAtUtc $script:Now.AddHours(-26).AddSeconds(-1))
            Get-TestRow | Should -Be @("${script:Prefix}PATH results are stale (collected 2026-12-10 09:59 UTC, limit 26 hours); $script:Rerun")
        }

        It 'honors a different -MaxAgeHours' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:Now.AddHours(-3))
            Get-TestRow @{ MaxAgeHours = 2 } | Should -BeLike "${script:Prefix}PATH results are stale (collected 2026-12-11 09:00 UTC, limit 2 hours)*"
        }

        It 'accepts a timestamp 4 minutes in the future' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\x') -CollectedAtUtc $script:Now.AddMinutes(4))
            Get-TestRow | Should -Be @('C:\x|Non-existent directory|Delete')
        }

        It 'accepts a timestamp exactly 5 minutes in the future' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:Now.AddMinutes(5))
            Get-TestRow | Should -BeNullOrEmpty
        }

        It 'reports a timestamp 6 minutes in the future' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\x') -CollectedAtUtc $script:Now.AddMinutes(6))
            Get-TestRow | Should -Be @("${script:Prefix}PATH results have a future timestamp; check the endpoint clock")
        }
    }

    Context 'CollectionFailed' {
        It 'reports a fresh failure in the PATH could not be analyzed shape' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -FailureMessage 'An error occurred while analyzing the PATH variable: empty' -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @('PATH could not be analyzed|Sensor error|An error occurred while analyzing the PATH variable: empty; rerun the Export-MalformedPathEntries package')
        }

        It 'normalizes pipes and line breaks in the failure message' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -FailureMessage "a|b`r`nc" -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @('PATH could not be analyzed|Sensor error|a b c; rerun the Export-MalformedPathEntries package')
        }

        It 'reports unknown error for an empty failure message' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -FailureMessage '' -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @('PATH could not be analyzed|Sensor error|unknown error; rerun the Export-MalformedPathEntries package')
        }

        It 'reports a stale failure as stale' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -FailureMessage 'boom' -CollectedAtUtc $script:Now.AddHours(-30))
            Get-TestRow | Should -BeLike "${script:Prefix}PATH results are stale*"
        }

        It 'reports a future failure as a clock problem' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -FailureMessage 'boom' -CollectedAtUtc $script:Now.AddHours(1))
            Get-TestRow | Should -Be @("${script:Prefix}PATH results have a future timestamp; check the endpoint clock")
        }
    }

    Context 'candidate directories' {
        BeforeEach {
            $script:dir64 = Join-Path $TestDrive ('c64-' + [System.Guid]::NewGuid().ToString('N'))
            $script:dir32 = Join-Path $TestDrive ('c32-' + [System.Guid]::NewGuid().ToString('N'))
            Mock Get-MalformedPathClientCandidate { $script:dir64; $script:dir32 }
        }

        It 'uses the first candidate whose file reads' {
            Write-TestArtifact $script:dir64 (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\sixty-four') -CollectedAtUtc $script:fresh)
            Write-TestArtifact $script:dir32 (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\thirty-two') -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @('C:\sixty-four|Non-existent directory|Delete')
        }

        It 'reports unreadable when the artifact path contains a reparse point' {
            Write-TestArtifact $script:clientDir (ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:fresh)
            Mock Test-MalformedPathReparsePoint { $true }
            Get-TestRow | Should -Be @("${script:Prefix}PATH results could not be read: the artifact path contains a reparse point (a symlink or junction), which could reach a network share; $script:Rerun")
        }

        It 'falls through to the next candidate when the first has no file' {
            Write-TestArtifact $script:dir32 (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\thirty-two') -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @('C:\thirty-two|Non-existent directory|Delete')
        }

        It 'falls through to the next candidate when the first cannot be read' {
            Write-TestArtifact $script:dir32 (ConvertTo-MalformedPathSnapshotText -Finding @(New-TestFinding 'C:\thirty-two') -CollectedAtUtc $script:fresh)
            Mock Read-MalformedPathArtifactText -ParameterFilter { $Path -like "$script:dir64*" } { throw (New-Object System.UnauthorizedAccessException 'denied') }
            Get-TestRow | Should -Be @('C:\thirty-two|Non-existent directory|Delete')
        }

        It 'stops at a file that reads even when it is empty' {
            Write-TestArtifact $script:dir64 ''
            Write-TestArtifact $script:dir32 (ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:fresh)
            Get-TestRow | Should -Be @("${script:Prefix}PATH results file is empty; $script:Rerun")
        }

        It 'reports missing when no candidate has a file' {
            Get-TestRow | Should -Be @("${script:Prefix}PATH results have not been collected; $script:Rerun")
        }

        It 'reports unreadable when one candidate cannot be read and the other has no file' {
            Mock Read-MalformedPathArtifactText -ParameterFilter { $Path -like "$script:dir64*" } { throw (New-Object System.UnauthorizedAccessException 'denied') }
            Get-TestRow | Should -Be @("${script:Prefix}PATH results could not be read: denied; $script:Rerun")
        }
    }
}

Describe 'Get-MalformedPathClientCandidate' {
    BeforeEach {
        Mock Get-MalformedPathDriveType { [System.IO.DriveType]::Fixed }
    }

    It 'returns the 64-bit view first, then the 32-bit view' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { 'C:\Tanium64' }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\Tanium32' }
        @(Get-MalformedPathClientCandidate) | Should -Be @('C:\Tanium64', 'C:\Tanium32')
    }

    It 'falls back when one view throws, instead of failing the sensor' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { throw 'access denied' }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\Tanium32' }
        @(Get-MalformedPathClientCandidate) | Should -Be @('C:\Tanium32')
    }

    It 'falls back to the 32-bit view alone' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\Tanium32' }
        @(Get-MalformedPathClientCandidate) | Should -Be @('C:\Tanium32')
    }

    It 'trims whitespace and surrounding double quotes' {
        Mock Get-TaniumClientPathFromView { ' "C:\Program Files\Tanium\Tanium Client" ' }
        @(Get-MalformedPathClientCandidate) | Should -Be @('C:\Program Files\Tanium\Tanium Client')
    }

    It 'rejects <Value> by its text alone' -ForEach @(
        @{ Value = '\\server\share\Tanium' }
        @{ Value = 'Tanium\Client' }
        @{ Value = 'C:Tanium' }
        @{ Value = '\\?\C:\Tanium' }
        @{ Value = '' }
    ) {
        Mock Get-TaniumClientPathFromView { $Value }
        @(Get-MalformedPathClientCandidate).Count | Should -Be 0
    }

    It 'keeps a stale 64-bit value so the reader can still fall through to the 32-bit one' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { 'C:\Old' }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\New' }
        @(Get-MalformedPathClientCandidate).Count | Should -Be 2
    }

    It 'rejects a <Type> drive so the sensor never reads from it' -ForEach @(
        @{ Type = 'Network' }
        @{ Type = 'Removable' }
        @{ Type = 'CDRom' }
        @{ Type = 'NoRootDirectory' }
    ) {
        Mock Get-TaniumClientPathFromView { 'C:\Tanium' }
        Mock Get-MalformedPathDriveType { [System.IO.DriveType]::$Type }
        @(Get-MalformedPathClientCandidate).Count | Should -Be 0
    }

    It 'rejects a path whose drive type cannot be read' {
        Mock Get-TaniumClientPathFromView { 'C:\Tanium' }
        Mock Get-MalformedPathDriveType { $null }
        @(Get-MalformedPathClientCandidate).Count | Should -Be 0
    }

    It 'returns one candidate when both views agree' {
        Mock Get-TaniumClientPathFromView { 'C:\Tanium' }
        @(Get-MalformedPathClientCandidate) | Should -Be @('C:\Tanium')
    }
}

Describe 'Sensor output contract' {
    It 'formats a finding as exactly three columns' {
        Format-PathSensorRow -Entry 'C:\Tools' -Issue 'Duplicate entry' -SuggestedEntry 'Delete' |
            Should -BeExactly 'C:\Tools|Duplicate entry|Delete'
    }

    It 'replaces pipes, carriage returns and line feeds inside a value with one space' {
        Format-PathSensorRow -Entry "a|b`r`nc" -Issue "d||e`rf" -SuggestedEntry "g`nh" |
            Should -BeExactly 'a b c|d e f|g h'
    }

    It 'keeps an empty field empty rather than dropping it' {
        Format-PathSensorRow -Entry '' -Issue 'Empty or blank entry' -SuggestedEntry 'Delete' |
            Should -BeExactly '|Empty or blank entry|Delete'
    }

    It 'formats an error row with exactly three columns' {
        Format-PathSensorError -Title 'PATH results unavailable' -Reason "a|b`nc" |
            Should -BeExactly 'PATH results unavailable|Sensor error|a b c'
    }

    It 'falls back to unknown error for an empty or blank reason' -ForEach @('', '  ') {
        Format-PathSensorError -Title 'PATH results unavailable' -Reason $_ |
            Should -BeExactly 'PATH results unavailable|Sensor error|unknown error'
    }
}

Describe 'Get-MalformedPathEntries-Sensor.ps1' {
    BeforeAll {
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
        $script:Text = $script:Ast.Extent.Text
        $script:CommandNames = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $script:Members = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) | ForEach-Object { "$($_.Expression.Extent.Text)::$($_.Member.Extent.Text)" })
    }

    It 'requires Windows PowerShell 5.1 and enables strict mode 3.0' {
        $script:Text | Should -Match '(?m)^#Requires -Version 5\.1'
        $strictMode = @(
            $script:Ast.EndBlock.Statements |
                Where-Object { $_ -is [System.Management.Automation.Language.PipelineAst] } |
                ForEach-Object { $_.PipelineElements } |
                Where-Object { $_ -is [System.Management.Automation.Language.CommandAst] -and $_.GetCommandName() -eq 'Set-StrictMode' }
        )
        $strictMode.Count | Should -Be 1
        $strictMode[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ConstantExpressionAst] -and $_.Extent.Text -eq '3.0' } | Should -Not -BeNullOrEmpty
    }

    It 'ends with the reader call and then a single top-level exit 0' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $topLevel.Count | Should -Be 3
        @($topLevel[1].PipelineElements | ForEach-Object { $_.GetCommandName() }) | Should -Be @('Get-MalformedPathRow')
        $topLevel[2] | Should -BeOfType [System.Management.Automation.Language.ExitStatementAst]
        $topLevel[2].Pipeline.Extent.Text | Should -Be '0'
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)).Count | Should -Be 1
    }

    It 'calls only its own functions, Set-StrictMode and ConvertFrom-Csv (R-17 allowlist)' {
        $functions = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $allowed = @($functions) + 'Set-StrictMode' + 'ConvertFrom-Csv'
        @($script:CommandNames | Where-Object { -not $_ -or $allowed -notcontains $_ }) | Should -BeNullOrEmpty
        $script:CommandNames | Should -Contain 'ConvertFrom-Csv'
    }

    It 'makes no existence probe, enumeration, process, write or PATH read' {
        $banned = 'Directory::Exists', 'File::Exists', 'File::Write', 'File::Delete', 'File::Move', 'File::Replace', 'File::Open', 'Directory::Create', 'Directory::Get',
        'Environment::GetEnvironmentVariable', 'Environment::ExpandEnvironmentVariables', 'Process::Start'
        foreach ($member in $script:Members) {
            foreach ($pattern in $banned) {
                $member | Should -Not -Match ([regex]::Escape($pattern)) -Because 'the sensor only reads the artifact'
            }
        }
        $script:CommandNames | Should -Not -Contain 'Test-Path'
        $script:CommandNames | Should -Not -Contain 'Get-ChildItem'
        $script:CommandNames | Should -Not -Contain 'Get-Content'
        $script:CommandNames | Should -Not -Contain 'Start-Process'
        $script:CommandNames | Should -Not -Contain 'Import-Csv'
        $script:CommandNames | Should -Not -Contain 'Get-MalformedPathEntry'
        @($script:CommandNames | Where-Object { $_ -ne 'Set-StrictMode' -and $_ -match '^(Write|Set|New|Remove|Add|Out|Export|Move|Copy|Rename|Clear|Invoke)-' }) | Should -BeNullOrEmpty
        $script:Text | Should -Not -Match '\$env:'
        $script:Text | Should -Not -Match '\[System\.Diagnostics\.Process\]'
    }

    It 'never launches powershell.exe or another PowerShell' {
        $strings = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) | ForEach-Object { $_.Value })
        @($script:CommandNames + $strings | Where-Object { $_ -match 'powershell(\.exe)?$|pwsh|sysnative' }) | Should -BeNullOrEmpty
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -ne 'Unknown' }, $true)) | Should -BeNullOrEmpty
    }

    It 'reads the artifact with ReadAllText from the documented Tanium Client path' {
        $script:Members | Should -Contain '[System.IO.File]::ReadAllText'
        $script:Text | Should -Match "'Tools', 'MalformedPathEntries', 'malformed-path-entries\.csv'"
        $script:Text | Should -Match 'SOFTWARE\\Tanium\\Tanium Client'
    }

    It 'defines the 26-hour limit and 5-minute tolerance once, as parameter defaults' {
        @([regex]::Matches($script:Text, '\$MaxAgeHours = 26')).Count | Should -Be 1
        @([regex]::Matches($script:Text, '\$FutureToleranceMinutes = 5')).Count | Should -Be 1
    }

    It 'uses no Write-Host and has no empty catch block' {
        $script:CommandNames | Should -Not -Contain 'Write-Host'
        foreach ($catch in @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))) {
            @($catch.Body.Statements).Count | Should -BeGreaterThan 0 -Because 'an empty catch is forbidden'
        }
    }

    It 'keeps the provenance and names the paired package in .NOTES' {
        $script:Text | Should -Match 'Imported from jesse-slaton/powershell-utilities at\s+759837f06d42a6d10c38da2dfbaf247572b1e033'
        $script:Text | Should -Match 'Packages/System/Export-MalformedPathEntries-Package\.ps1'
    }
}
