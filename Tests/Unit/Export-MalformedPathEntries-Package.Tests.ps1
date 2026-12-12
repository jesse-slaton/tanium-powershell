#Requires -Version 5.1
# Pester tests for Packages/System/Export-MalformedPathEntries-Package.ps1
# Behavior tests dot-source only the script's top-level functions (never the body), mock every
# environment read and directory check, and never run a live network lookup. Direct helper
# checks use TestDrive and process-scoped variables that are restored in finally.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
}

Describe 'Get-MalformedPathEntry' {
    BeforeEach {
        # Only directories named C:\Good* exist.
        Mock Test-PathDirectory { $Path.Trim('"') -like 'C:\Good*' }
    }

    It 'reports <Issue> for <Entry>' -ForEach @(
        @{ Path = 'C:\Good;C:\Good2"'; Entry = 'C:\Good2"'; Issue = 'Unbalanced double-quotes, suggest removal'; Suggested = 'C:\Good2' }
        @{ Path = 'C:\Good;C:\Missing'; Entry = 'C:\Missing'; Issue = 'Non-existent directory'; Suggested = 'Delete' }
        @{ Path = 'C:\Good; ;C:\Good2'; Entry = ' '; Issue = 'Non-existent directory'; Suggested = 'Delete' }
        @{ Path = 'C:\Good;c:\good'; Entry = 'c:\good'; Issue = 'Duplicate entry'; Suggested = 'Delete' }
        @{ Path = 'C:\Good;"C:\A;C:\B"'; Entry = '"C:\A;C:\B"'; Issue = 'Quoted span holds several entries, suggest removing the quotes'; Suggested = 'C:\A;C:\B' }
        @{ Path = 'C:\Good;"C:\A;"'; Entry = '"C:\A;"'; Issue = 'Quoted span holds several entries, suggest removing the quotes'; Suggested = 'C:\A' }
    ) {
        Mock Read-EnvironmentVariable { $Path }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Entry | Should -Be $Entry
        $result[0].Issue | Should -Be $Issue
        $result[0].SuggestedEntry | Should -Be $Suggested
    }

    It 'reads the process PATH, trims outer semicolons and never reports a bare drive root' {
        Mock Read-EnvironmentVariable { ';C:\;C:\Good;' }
        Get-MalformedPathEntry | Should -BeNullOrEmpty
        Should -Invoke Read-EnvironmentVariable -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'PATH' -and -not $PesterBoundParameters.ContainsKey('Target')
        }
    }

    It 'never reports a drive root in either case or in quotes, even when the drive is missing' {
        Mock Read-EnvironmentVariable { 'c:\;D:\;"E:\";"f:\"' }
        Mock Test-PathDirectory { $false }
        Get-MalformedPathEntry | Should -BeNullOrEmpty
    }

    It 'splits on semicolons next to a quoted entry, reporting only the missing one' -ForEach @(
        @{ Path = 'C:\Good;"C:\Good2";C:\Missing'; Count = 3 }
        @{ Path = '"C:\Good";"C:\Missing"'; Count = 2 }
        @{ Path = '"C:\Good;Q";C:\Missing'; Count = 2 }
    ) {
        Mock Read-EnvironmentVariable { $Path }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Entry | Should -Match '^"?C:\\Missing"?$'
        Should -Invoke Test-PathDirectory -Times $Count -Exactly
    }

    It 'reports each entry between two stray quotes on its own, not as one glued entry' {
        Mock Read-EnvironmentVariable { 'C:\Good;C:\Good1";C:\Good2;C:\Good3"' }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 2
        $result[0].Entry | Should -BeExactly 'C:\Good1"'
        $result[0].SuggestedEntry | Should -BeExactly 'C:\Good1'
        $result[1].Entry | Should -BeExactly 'C:\Good3"'
        $result[1].SuggestedEntry | Should -BeExactly 'C:\Good3'
    }

    It 'does not join C:\ with an entry that holds a quote' {
        Mock Read-EnvironmentVariable { 'C:\;"C:\Good"' }
        Get-MalformedPathEntry | Should -BeNullOrEmpty
        Should -Invoke Test-PathDirectory -Times 1 -Exactly -ParameterFilter { $Path -eq '"C:\Good"' }
    }

    It 'reports a drive root and the relative entry after it as one split entry' {
        Mock Read-EnvironmentVariable { 'C:\Good;C:\;Program Files\Foo;C:\Good2' }
        Mock Test-PathDirectory { $Path -like 'C:\Good*' -or $Path -eq 'C:\Program Files\Foo' }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Entry | Should -BeExactly 'C:\;Program Files\Foo'
        $result[0].Issue | Should -Be 'Incorrect semicolon after drive letter, suggest joining'
        $result[0].SuggestedEntry | Should -BeExactly 'C:\Program Files\Foo'
    }

    It 'does not report <Path> as a split entry' -ForEach @(
        @{ Path = 'C:\;D:\Tools' }
        @{ Path = 'C:\;\Tools' }
        @{ Path = 'C:\;%TOOLS%\bin' }
        @{ Path = 'C:\;.\Tools' }
        @{ Path = 'C:\; Tools' }
        @{ Path = 'C:\;Foo"' }
        @{ Path = 'C:\Good;Tools' }
        @{ Path = 'C:\;Nope' }
    ) {
        # Every path exists except C:\Nope, so only the text rules (or that one join) decide.
        Mock Read-EnvironmentVariable { $Path }
        Mock Test-PathDirectory { $Path -ne 'C:\Nope' }
        @(Get-MalformedPathEntry | Where-Object { $_.Issue -like 'Incorrect semicolon*' }) | Should -BeNullOrEmpty
    }

    It 'reports a split entry whose joined path repeats an earlier entry as a duplicate to delete' {
        Mock Read-EnvironmentVariable { 'C:\Good;C:\;Good' }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Entry | Should -BeExactly 'C:\;Good'
        $result[0].Issue | Should -Be 'Incorrect semicolon after drive letter, joined entry is a duplicate'
        $result[0].SuggestedEntry | Should -Be 'Delete'
    }

    It 'reports a later entry equal to a proposed join as a duplicate only once the join is applied' {
        Mock Read-EnvironmentVariable { 'C:\;Tools;C:\Tools' }
        Mock Test-PathDirectory { $true }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 2
        $result[0].SuggestedEntry | Should -BeExactly 'C:\Tools'
        $result[1].Entry | Should -BeExactly 'C:\Tools'
        $result[1].Issue | Should -Be "Duplicate of the joined entry 'C:\Tools' above, only once that join is applied"
        $result[1].SuggestedEntry | Should -Be 'Delete after joining'
        $result[1].SuggestedEntry | Should -Not -Be 'Delete'
    }

    It 'keeps the combined Delete when a join repeats an earlier real entry' {
        Mock Read-EnvironmentVariable { 'C:\Tools;C:\;Tools' }
        Mock Test-PathDirectory { $true }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Issue | Should -Be 'Incorrect semicolon after drive letter, joined entry is a duplicate'
        $result[0].SuggestedEntry | Should -Be 'Delete'
    }

    It 'keeps a plain duplicate Delete for a repeat of a real entry' {
        Mock Read-EnvironmentVariable { 'C:\Tools;C:\Tools' }
        Mock Test-PathDirectory { $true }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Issue | Should -Be 'Duplicate entry'
        $result[0].SuggestedEntry | Should -Be 'Delete'
    }

    It 'does not join a drive root and an entry holding a %VAR% Windows did not expand, reporting that entry instead' {
        $varName = 'TANIUM_PATHTEST_{0}' -f [guid]::NewGuid().ToString('N')
        [System.Environment]::SetEnvironmentVariable($varName, 'Good', 'Process')
        try {
            # Even a folder with the literal %VAR% name is not the one meant.
            Mock Read-EnvironmentVariable { "C:\;Tools\%$varName%" }
            Mock Test-PathDirectory { $true }
            $result = @(Get-MalformedPathEntry)
            $result.Count | Should -Be 1
            $result[0].Entry | Should -BeExactly "Tools\%$varName%"
            $result[0].Issue | Should -Be 'REG_SZ PATH: %VAR% is not expanded by Windows, suggest REG_EXPAND_SZ'
        } finally {
            [System.Environment]::SetEnvironmentVariable($varName, $null, 'Process')
        }
    }

    It 'reports a %VAR% entry left unexpanded in the process PATH (from a REG_SZ PATH), not one Windows expanded' {
        # Windows expands %VAR% only in REG_EXPAND_SZ, so the process PATH holds the expanded
        # form for one and the literal text for the other. Both folders exist only expanded.
        $varName = 'TANIUM_PATHTEST_{0}' -f [guid]::NewGuid().ToString('N')
        [System.Environment]::SetEnvironmentVariable($varName, 'C:\Good', 'Process')
        try {
            Mock Read-EnvironmentVariable { "C:\Good\bin;%$varName%\tools" }
            Mock Test-PathDirectory { $Path -in 'C:\Good\bin', 'C:\Good\tools' }
            $result = @(Get-MalformedPathEntry)
            $result.Count | Should -Be 1
            $result[0].Entry | Should -BeExactly "%$varName%\tools"
            $result[0].Issue | Should -Be 'REG_SZ PATH: %VAR% is not expanded by Windows, suggest REG_EXPAND_SZ'
            $result[0].SuggestedEntry | Should -BeExactly "%$varName%\tools"
            # Reported before, and without, the existence check.
            Should -Invoke Test-PathDirectory -Times 0 -Exactly -ParameterFilter { $Path -eq "%$varName%\tools" }
        } finally {
            [System.Environment]::SetEnvironmentVariable($varName, $null, 'Process')
        }
    }

    It 'reports a later copy of an unexpanded %VAR% entry as a duplicate, the first copy as unexpanded' {
        $varName = 'TANIUM_PATHTEST_{0}' -f [guid]::NewGuid().ToString('N')
        [System.Environment]::SetEnvironmentVariable($varName, 'C:\Good', 'Process')
        try {
            Mock Read-EnvironmentVariable { "%$varName%\tools;C:\Good;%$varName%\tools" }
            $result = @(Get-MalformedPathEntry)
            $result.Count | Should -Be 2
            $result[0].Issue | Should -Be 'REG_SZ PATH: %VAR% is not expanded by Windows, suggest REG_EXPAND_SZ'
            $result[0].SuggestedEntry | Should -BeExactly "%$varName%\tools"
            $result[1].Issue | Should -Be 'Duplicate entry'
            $result[1].SuggestedEntry | Should -Be 'Delete'
        } finally {
            [System.Environment]::SetEnvironmentVariable($varName, $null, 'Process')
        }
    }

    It 'reports an entry whose %VAR% is not set in this process as a missing directory' {
        $varName = 'TANIUM_PATHTEST_UNSET_{0}' -f [guid]::NewGuid().ToString('N')
        Mock Read-EnvironmentVariable { "C:\Good;%$varName%\bin" }
        $result = @(Get-MalformedPathEntry)
        $result.Count | Should -Be 1
        $result[0].Issue | Should -Be 'Non-existent directory'
    }

    It 'writes an error and outputs nothing when PATH is empty' {
        Mock Read-EnvironmentVariable { $null }
        # The empty PATH is the expected error; its message is asserted below.
        $result = Get-MalformedPathEntry -ErrorVariable err -ErrorAction SilentlyContinue  # the expected error is asserted through -ErrorVariable
        $result | Should -BeNullOrEmpty
        "$err" | Should -Match 'PATH environment variable is empty or not set'
    }

    It 'still answers to the Get-MalformedPathEntries alias' {
        Mock Read-EnvironmentVariable { 'C:\Good;C:\Missing' }
        @(Get-MalformedPathEntries).Count | Should -Be 1
    }
}

Describe 'Private helpers' {
    It 'Test-PathDirectory is true only for an existing directory, quoted or not' {
        New-Item -Path (Join-Path $TestDrive 'dir[1]') -ItemType Directory | Out-Null
        Set-Content -Path (Join-Path $TestDrive 'file.txt') -Value 'x'
        Test-PathDirectory -Path (Join-Path $TestDrive 'dir[1]') | Should -BeTrue
        Test-PathDirectory -Path ('"{0}"' -f (Join-Path $TestDrive 'dir[1]')) | Should -BeTrue
        Test-PathDirectory -Path (Join-Path $TestDrive 'file.txt') | Should -BeFalse
        Test-PathDirectory -Path (Join-Path $TestDrive 'missing') | Should -BeFalse
        Test-PathDirectory -Path ' ' | Should -BeFalse
        Test-PathDirectory -Path '""' | Should -BeFalse
    }

    It 'Test-PathDirectory does not treat PowerShell drives as directories' {
        Test-PathDirectory -Path 'Env:' | Should -BeFalse
        Test-PathDirectory -Path 'Function:\' | Should -BeFalse
        Test-PathDirectory -Path 'Variable:\' | Should -BeFalse
    }

    It 'Test-PathDirectory expands a %VAR% reference for the check' {
        New-Item -Path (Join-Path $TestDrive 'bin') -ItemType Directory | Out-Null
        $name = 'TANIUM_PATHTEST_UNSET_{0}' -f [guid]::NewGuid().ToString('N')
        [System.Environment]::SetEnvironmentVariable($name, $TestDrive, 'Process')
        try {
            Test-PathDirectory -Path ('%{0}%{1}bin' -f $name, [System.IO.Path]::DirectorySeparatorChar) | Should -BeTrue
            Test-PathDirectory -Path ('"%{0}%{1}missing"' -f $name, [System.IO.Path]::DirectorySeparatorChar) | Should -BeFalse
            Test-PathDirectory -Path ('%{0}%{1}bin' -f $name, [System.IO.Path]::DirectorySeparatorChar) -Literal | Should -BeFalse
        } finally {
            [System.Environment]::SetEnvironmentVariable($name, $null, 'Process')
        }
    }

    It 'Split-PathValue splits <Value> into <Expected>' -ForEach @(
        @{ Value = 'A;"B";C'; Expected = @('A', '"B"', 'C') }
        @{ Value = '"A";"B"'; Expected = @('"A"', '"B"') }
        @{ Value = '"A;B";C'; Expected = @('"A;B"', 'C') }
        @{ Value = 'A;;B'; Expected = @('A', '', 'B') }
        @{ Value = 'A";B;C'; Expected = @('A"', 'B', 'C') }
        @{ Value = 'A;B";C;D"'; Expected = @('A', 'B"', 'C', 'D"') }
        @{ Value = 'A";B;"C'; Expected = @('A"', 'B', '"C') }
        @{ Value = ''; Expected = @('') }
    ) {
        $result = @(Split-PathValue -Value $Value)
        $result.Count | Should -Be $Expected.Count
        for ($i = 0; $i -lt $Expected.Count; $i++) {
            $result[$i] | Should -BeExactly $Expected[$i]
        }
    }

    It 'Join-SplitDriveRoot joins <Next> to a bare drive root as <Expected>' -ForEach @(
        @{ Entry = 'C:\'; Next = 'Program Files\Foo'; Expected = 'C:\Program Files\Foo' }
        @{ Entry = 'c:\'; Next = 'Tools'; Expected = 'c:\Tools' }
        @{ Entry = 'C:\'; Next = 'D:\Tools'; Expected = $null }
        @{ Entry = 'C:\'; Next = '\Tools'; Expected = $null }
        @{ Entry = 'C:\'; Next = '/Tools'; Expected = $null }
        @{ Entry = 'C:\'; Next = '%TOOLS%\bin'; Expected = $null }
        @{ Entry = 'C:\'; Next = '.\Tools'; Expected = $null }
        @{ Entry = 'C:\'; Next = ' Tools'; Expected = $null }
        @{ Entry = 'C:\'; Next = 'Foo"'; Expected = $null }
        @{ Entry = 'C:\'; Next = ''; Expected = $null }
        @{ Entry = '"C:\"'; Next = 'Tools'; Expected = $null }
    ) {
        Join-SplitDriveRoot -Entry $Entry -Next $Next | Should -Be $Expected
    }

    It 'Read-EnvironmentVariable reads a process variable' {
        $name = 'TANIUM_PATHTEST_{0}' -f [guid]::NewGuid().ToString('N')
        try {
            [System.Environment]::SetEnvironmentVariable($name, 'value', 'Process')
            Read-EnvironmentVariable -Name $name | Should -Be 'value'
            [System.Environment]::SetEnvironmentVariable($name, $null, 'Process')
            Read-EnvironmentVariable -Name $name | Should -BeNullOrEmpty
        } finally {
            [System.Environment]::SetEnvironmentVariable($name, $null, 'Process')
        }
    }
}

Describe 'ConvertTo-MalformedPathSnapshotText' {
    BeforeAll {
        $script:Stamp = [DateTime]::new(2026, 12, 11, 8, 30, 15, [DateTimeKind]::Utc)
    }

    It 'writes the header and one CollectionSucceeded record for a healthy PATH' {
        $text = ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $script:Stamp
        $lines = @($text -split "`r`n" | Where-Object { $_ })
        $lines.Count | Should -Be 2
        $lines[0] | Should -BeExactly '"Entry","Issue","SuggestedEntry","CollectedAtUtc"'
        $lines[1] | Should -BeExactly '"","CollectionSucceeded","","2026-12-11T08:30:15.0000000Z"'
    }

    It 'writes the findings after the metadata record in order, with raw values and an empty timestamp' {
        $findings = @(
            [pscustomobject]@{ Entry = 'C:\B'; Issue = 'Non-existent directory'; SuggestedEntry = 'Delete' }
            [pscustomobject]@{ Entry = 'C:\A'; Issue = 'Duplicate entry'; SuggestedEntry = 'Delete' }
        )
        $records = @(ConvertTo-MalformedPathSnapshotText -Finding $findings -CollectedAtUtc $script:Stamp | ConvertFrom-Csv)
        $records.Count | Should -Be 3
        $records[0].Issue | Should -Be 'CollectionSucceeded'
        @($records[1..2].Entry) | Should -Be @('C:\B', 'C:\A')
        @($records[1..2].CollectedAtUtc) | Should -Be @('', '')
    }

    It 'round-trips pipes, tabs, line breaks, commas, quotes and non-ASCII text through ConvertFrom-Csv' {
        $entry = "a|b`tc`r`nd,e `"q`" " + [char]0x00E9
        $findings = @([pscustomobject]@{ Entry = $entry; Issue = "i|`n"; SuggestedEntry = '' })
        $records = @(ConvertTo-MalformedPathSnapshotText -Finding $findings -CollectedAtUtc $script:Stamp | ConvertFrom-Csv)
        $records.Count | Should -Be 2
        $records[1].Entry | Should -BeExactly $entry
        $records[1].Issue | Should -BeExactly "i|`n"
        $records[1].SuggestedEntry | Should -BeExactly ''
    }

    It 'writes CollectionFailed with the message in SuggestedEntry and no findings' {
        $findings = @([pscustomobject]@{ Entry = 'x'; Issue = 'y'; SuggestedEntry = 'z' })
        $records = @(ConvertTo-MalformedPathSnapshotText -Finding $findings -FailureMessage 'boom' -CollectedAtUtc $script:Stamp | ConvertFrom-Csv)
        $records.Count | Should -Be 1
        $records[0].Issue | Should -Be 'CollectionFailed'
        $records[0].SuggestedEntry | Should -Be 'boom'
    }

    It 'writes the timestamp as a round-trip UTC time even for a local-kind input' {
        $local = [DateTime]::SpecifyKind($script:Stamp, [DateTimeKind]::Utc).ToLocalTime()
        $records = @(ConvertTo-MalformedPathSnapshotText -CollectedAtUtc $local | ConvertFrom-Csv)
        $parsed = [DateTime]::ParseExact($records[0].CollectedAtUtc, 'o', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $parsed.Kind | Should -Be ([DateTimeKind]::Utc)
        $parsed | Should -Be $script:Stamp
    }
}

Describe 'Get-MalformedPathClientDirectory' {
    BeforeEach {
        Mock Get-LocalDriveType { 'Fixed' }
        Mock Test-TaniumClientDirectory { $true }
    }

    It 'prefers the 64-bit view when both resolve' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { 'C:\Tanium64' }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\Tanium32' }
        Get-MalformedPathClientDirectory | Should -Be 'C:\Tanium64'
    }

    It 'falls back to the 32-bit view when the 64-bit view has no value' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\Tanium32' }
        Get-MalformedPathClientDirectory | Should -Be 'C:\Tanium32'
    }

    It 'trims surrounding whitespace and double quotes' {
        Mock Get-TaniumClientPathFromView { ' "C:\Program Files\Tanium\Tanium Client" ' }
        Get-MalformedPathClientDirectory | Should -Be 'C:\Program Files\Tanium\Tanium Client'
    }

    It 'skips a value whose directory is gone and takes the next view' {
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry64' } { 'C:\Gone' }
        Mock Get-TaniumClientPathFromView -ParameterFilter { "$View" -eq 'Registry32' } { 'C:\Tanium32' }
        Mock Test-TaniumClientDirectory { $Path -eq 'C:\Tanium32' }
        Get-MalformedPathClientDirectory | Should -Be 'C:\Tanium32'
    }

    It 'refuses <Value> before any file access' -ForEach @(
        @{ Value = '\\server\share\Tanium' }
        @{ Value = 'Tanium\Client' }
        @{ Value = 'C:Tanium' }
        @{ Value = '\\?\C:\Tanium' }
        @{ Value = '' }
    ) {
        Mock Get-TaniumClientPathFromView { $Value }
        Get-MalformedPathClientDirectory | Should -BeNullOrEmpty
        Should -Invoke Get-LocalDriveType -Times 0 -Exactly
        Should -Invoke Test-TaniumClientDirectory -Times 0 -Exactly
    }

    It 'refuses a drive that is <Type>' -ForEach @(
        @{ Type = 'Network' }
        @{ Type = 'Removable' }
        @{ Type = 'CDRom' }
        @{ Type = 'Unknown' }
    ) {
        Mock Get-TaniumClientPathFromView { 'C:\Tanium' }
        Mock Get-LocalDriveType { $Type }
        Get-MalformedPathClientDirectory | Should -BeNullOrEmpty
        Should -Invoke Test-TaniumClientDirectory -Times 0 -Exactly
    }

    It 'refuses a drive whose type cannot be read' {
        Mock Get-TaniumClientPathFromView { 'C:\Tanium' }
        Mock Get-LocalDriveType { throw 'invalid drive' }
        Get-MalformedPathClientDirectory | Should -BeNullOrEmpty
    }

    It 'asks for the type of the drive letter in the value' {
        Mock Get-TaniumClientPathFromView { 'c:\Tanium' }
        Get-MalformedPathClientDirectory | Should -Be 'c:\Tanium'
        Should -Invoke Get-LocalDriveType -Times 1 -Exactly -ParameterFilter { $Letter -eq 'c' }
    }
}

Describe 'Test-TaniumClientDirectory' {
    It 'is true only for an existing directory' {
        $dir = Join-Path $TestDrive 'dir'
        $null = New-Item -Path $dir -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $TestDrive 'file.txt') -Value 'x'
        Test-TaniumClientDirectory -Path $dir | Should -BeTrue
        Test-TaniumClientDirectory -Path (Join-Path $TestDrive 'file.txt') | Should -BeFalse
        Test-TaniumClientDirectory -Path (Join-Path $TestDrive 'missing') | Should -BeFalse
    }
}

Describe 'Export-MalformedPathEntries' {
    BeforeEach {
        # A fresh per-test client directory; $TestDrive persists across tests in a Describe.
        $script:clientDir = Join-Path $TestDrive ([System.Guid]::NewGuid().ToString('N'))
        $script:folder = Join-Path $script:clientDir 'Tools\MalformedPathEntries'
        $script:artifact = Join-Path $script:folder 'malformed-path-entries.csv'
        Mock Get-MalformedPathClientDirectory { $script:clientDir }
    }

    It 'publishes a healthy snapshot as the header plus one CollectionSucceeded record and returns 0' {
        Mock Get-MalformedPathEntry { }
        Export-MalformedPathEntries | Should -Be 0
        $records = @(ConvertFrom-Csv -InputObject ([System.IO.File]::ReadAllText($script:artifact)))
        $records.Count | Should -Be 1
        $records[0].Issue | Should -Be 'CollectionSucceeded'
        @(Get-ChildItem -LiteralPath $script:folder -Force).Name | Should -Be @('malformed-path-entries.csv')
    }

    It 'writes the findings raw and in analyzer order' {
        Mock Get-MalformedPathEntry {
            [pscustomobject]@{ Entry = "C:\a|b`r`nc"; Issue = 'Non-existent directory'; SuggestedEntry = 'Delete' }
            [pscustomobject]@{ Entry = 'C:\z'; Issue = 'Duplicate entry'; SuggestedEntry = 'Delete' }
        }
        Export-MalformedPathEntries | Should -Be 0
        $records = @(ConvertFrom-Csv -InputObject ([System.IO.File]::ReadAllText($script:artifact)))
        $records.Count | Should -Be 3
        $records[1].Entry | Should -BeExactly "C:\a|b`r`nc"
        $records[2].Entry | Should -BeExactly 'C:\z'
    }

    It 'stamps a UTC time taken after the analysis finished' {
        Mock Get-MalformedPathEntry { Start-Sleep -Milliseconds 300 }
        $before = [DateTime]::UtcNow
        Export-MalformedPathEntries | Should -Be 0
        $record = @(ConvertFrom-Csv -InputObject ([System.IO.File]::ReadAllText($script:artifact)))[0]
        $stamp = [DateTime]::ParseExact($record.CollectedAtUtc, 'o', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $stamp.Kind | Should -Be ([DateTimeKind]::Utc)
        ($stamp - $before).TotalMilliseconds | Should -BeGreaterThan 250
    }

    It 'writes UTF-8 with a BOM so a non-ASCII entry survives' {
        $entry = 'C:\' + [char]0x00E9
        Mock Get-MalformedPathEntry { [pscustomobject]@{ Entry = $entry; Issue = 'Non-existent directory'; SuggestedEntry = 'Delete' } }
        Export-MalformedPathEntries | Should -Be 0
        [System.IO.File]::ReadAllBytes($script:artifact)[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
        @(ConvertFrom-Csv -InputObject ([System.IO.File]::ReadAllText($script:artifact)))[1].Entry | Should -BeExactly $entry
    }

    It 'replaces an existing snapshot' {
        Mock Get-MalformedPathEntry { [pscustomobject]@{ Entry = 'C:\new'; Issue = 'Non-existent directory'; SuggestedEntry = 'Delete' } }
        $null = New-Item -Path $script:folder -ItemType Directory -Force
        Set-Content -LiteralPath $script:artifact -Value 'old'
        Export-MalformedPathEntries | Should -Be 0
        @(ConvertFrom-Csv -InputObject ([System.IO.File]::ReadAllText($script:artifact)))[1].Entry | Should -Be 'C:\new'
        @(Get-ChildItem -LiteralPath $script:folder -Force).Name | Should -Be @('malformed-path-entries.csv')
    }

    It 'writes nothing and never runs the analyzer under -WhatIf' {
        Mock Get-MalformedPathEntry { throw '-WhatIf must not reach the analyzer' }
        Export-MalformedPathEntries -WhatIf | Should -Be 0
        Should -Invoke Get-MalformedPathEntry -Times 0 -Exactly
        Test-Path -LiteralPath (Join-Path $script:clientDir 'Tools') | Should -BeFalse
    }

    It 'returns 1 and writes nothing when there is no usable client directory' {
        Mock Get-MalformedPathClientDirectory { }
        Mock Get-MalformedPathEntry { throw 'the analyzer must not run' }
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        "$err" | Should -Match 'Tanium Client directory was not found'
        Should -Invoke Get-MalformedPathEntry -Times 0 -Exactly
    }

    It 'publishes CollectionFailed, reports the error and returns 1 when the PATH cannot be analyzed' {
        Mock Get-MalformedPathEntry { Write-Error 'An error occurred while analyzing the PATH variable: empty' }
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        "$err" | Should -Match 'the PATH could not be analyzed'
        $records = @(ConvertFrom-Csv -InputObject ([System.IO.File]::ReadAllText($script:artifact)))
        $records.Count | Should -Be 1
        $records[0].Issue | Should -Be 'CollectionFailed'
        $records[0].SuggestedEntry | Should -Match 'empty'
    }

    It 'keeps the previous snapshot and removes the temp file when the publish fails' {
        Mock Get-MalformedPathEntry { }
        $null = New-Item -Path $script:folder -ItemType Directory -Force
        Set-Content -LiteralPath $script:artifact -Value 'previous snapshot'
        Mock Move-MalformedPathArtifact { throw (New-Object System.UnauthorizedAccessException 'denied') }
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        "$err" | Should -Match 'could not write the malformed PATH artifact'
        (Get-Content -LiteralPath $script:artifact -Raw).Trim() | Should -Be 'previous snapshot'
        @(Get-ChildItem -LiteralPath $script:folder -Force).Name | Should -Be @('malformed-path-entries.csv')
    }

    It 'removes the temp file when the artifact path is a directory' {
        Mock Get-MalformedPathEntry { }
        $null = New-Item -Path $script:artifact -ItemType Directory -Force
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        @(Get-ChildItem -LiteralPath $script:folder -Force).Count | Should -Be 1
    }

    It 'retries only an IOException, then succeeds on the third attempt' {
        Mock Get-MalformedPathEntry { }
        $script:attempts = 0
        Mock Move-MalformedPathArtifact {
            $script:attempts++
            if ($script:attempts -le 2) { throw (New-Object System.IO.IOException 'file in use') }
        }
        Mock Start-Sleep { }
        Export-MalformedPathEntries | Should -Be 0
        $script:attempts | Should -Be 3
    }

    It 'gives up after five IOException attempts and reports the write failure' {
        Mock Get-MalformedPathEntry { }
        $script:attempts = 0
        Mock Move-MalformedPathArtifact { $script:attempts++; throw (New-Object System.IO.IOException 'file in use') }
        Mock Start-Sleep { }
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        $script:attempts | Should -Be 5
        "$err" | Should -Match 'could not write the malformed PATH artifact'
    }

    It 'does not retry an exception that is not an IOException' {
        Mock Get-MalformedPathEntry { }
        $script:attempts = 0
        Mock Move-MalformedPathArtifact { $script:attempts++; throw (New-Object System.UnauthorizedAccessException 'denied') }
        Mock Start-Sleep { }
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        $script:attempts | Should -Be 1
    }

    It 'sweeps old temp files and keeps fresh ones' {
        Mock Get-MalformedPathEntry { }
        $null = New-Item -Path $script:folder -ItemType Directory -Force
        $old = Join-Path $script:folder '.malformed-path.deadbeef.part'
        $fresh = Join-Path $script:folder '.malformed-path.cafebabe.part'
        Set-Content -LiteralPath $old -Value 'stale'
        Set-Content -LiteralPath $fresh -Value 'fresh'
        [System.IO.File]::SetLastWriteTimeUtc($old, [DateTime]::UtcNow.AddHours(-2))
        [System.IO.File]::SetLastWriteTimeUtc($fresh, [DateTime]::UtcNow)
        Export-MalformedPathEntries | Should -Be 0
        [System.IO.File]::Exists($old) | Should -BeFalse
        [System.IO.File]::Exists($fresh) | Should -BeTrue
    }

    It 'returns exactly one write error when the folder path exists as a file' {
        Mock Get-MalformedPathEntry { }
        $null = New-Item -Path (Join-Path $script:clientDir 'Tools') -ItemType Directory -Force
        Set-Content -LiteralPath $script:folder -Value 'a file, not a folder'
        $err = @()
        Export-MalformedPathEntries -ErrorVariable err -ErrorAction SilentlyContinue | Should -Be 1  # the expected error is asserted through -ErrorVariable
        @($err | Where-Object { "$_" -match 'could not write the malformed PATH artifact' }).Count | Should -Be 1
    }
}

Describe 'Export-MalformedPathEntries-Package.ps1' {
    It 'requires Windows PowerShell 5.1 and enables strict mode 3.0' {
        $script:Ast.Extent.Text | Should -Match '(?m)^#Requires -Version 5\.1'
        $strictMode = @(
            $script:Ast.EndBlock.Statements |
                Where-Object { $_ -is [System.Management.Automation.Language.PipelineAst] } |
                ForEach-Object { $_.PipelineElements } |
                Where-Object { $_ -is [System.Management.Automation.Language.CommandAst] -and $_.GetCommandName() -eq 'Set-StrictMode' }
        )
        $strictMode.Count | Should -Be 1
        $strictMode[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ConstantExpressionAst] -and $_.Extent.Text -eq '3.0' } | Should -Not -BeNullOrEmpty
    }

    It 'declares SupportsShouldProcess on the script and on the entry point' {
        $script:Ast.Extent.Text | Should -Match '(?m)^\[CmdletBinding\(SupportsShouldProcess\)\]\s*\r?\nparam\(\)'
        $entry = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Export-MalformedPathEntries' }, $true))
        $entry.Count | Should -Be 1
        $entry[0].Extent.Text | Should -Match '\[CmdletBinding\(SupportsShouldProcess\)\]'
    }

    It 'calls ShouldProcess only inside a try block, the artifact check first' {
        $calls = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and "$($n.Member)" -eq 'ShouldProcess' }, $true))
        $calls.Count | Should -Be 2
        foreach ($call in $calls) {
            $parent = $call.Parent
            $inTry = $false
            while ($parent) {
                if ($parent -is [System.Management.Automation.Language.TryStatementAst]) { $inTry = $true; break }
                $parent = $parent.Parent
            }
            $inTry | Should -BeTrue -Because "the ShouldProcess call at line $($call.Extent.StartLineNumber) must be inside a try"
        }
        $calls[0].Arguments[0].Extent.Text | Should -Be '$artifact'
        $calls[1].Arguments[0].Extent.Text | Should -Be '$folder'
        $analyzer = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-MalformedPathEntry' }, $true))
        $analyzer.Count | Should -Be 1
        $calls[0].Extent.StartOffset | Should -BeLessThan $analyzer[0].Extent.StartOffset
    }

    It 'the body is one call to Export-MalformedPathEntries followed by exit $exitCode' {
        $topLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $topLevel.Count | Should -Be 3
        $topLevel[1] | Should -BeOfType [System.Management.Automation.Language.AssignmentStatementAst]
        @($topLevel[1].Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() }) | Should -Contain 'Export-MalformedPathEntries'
        $topLevel[2] | Should -BeOfType [System.Management.Automation.Language.ExitStatementAst]
        $topLevel[2].Pipeline.Extent.Text | Should -Be '$exitCode'
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)).Count | Should -Be 1
    }

    It 'writes the artifact atomically with a temp file, then Move or Replace' {
        $script:Ast.Extent.Text | Should -Match 'WriteAllText\(\$tmp'
        $script:Ast.Extent.Text | Should -Match '\[System\.IO\.File\]::Replace\(\$Source, \$Destination, \[NullString\]::Value\)'
        $script:Ast.Extent.Text | Should -Match '\[System\.IO\.File\]::Move\(\$Source, \$Destination\)'
        $script:Ast.Extent.Text | Should -Match 'Tools\\MalformedPathEntries'
        $script:Ast.Extent.Text | Should -Match 'malformed-path-entries\.csv'
    }

    It 'never launches another PowerShell and never uses Move-Item -Force' {
        $names = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $strings = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) | ForEach-Object { $_.Value })
        @($names + $strings | Where-Object { $_ -match 'powershell(\.exe)?$|pwsh|sysnative' }) | Should -BeNullOrEmpty
        $names | Should -Not -Contain 'Move-Item'
        $names | Should -Not -Contain 'Start-Process'
        $names | Should -Not -Contain 'Write-Host'
        $names | Should -Not -Contain 'Export-Csv'
    }

    It 'has no empty catch block' {
        foreach ($catch in @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))) {
            @($catch.Body.Statements).Count | Should -BeGreaterThan 0 -Because 'an empty catch is forbidden'
        }
    }

    It 'names the pinned provenance source and the moved functions in .NOTES' {
        $script:Ast.Extent.Text | Should -Match 'Imported from jesse-slaton/powershell-utilities\s+at\s+759837f06d42a6d10c38da2dfbaf247572b1e033'
        $script:Ast.Extent.Text | Should -Match 'were moved here unchanged from the #181 sensor'
    }
}
