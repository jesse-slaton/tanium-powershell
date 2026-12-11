#Requires -Version 5.1
# Pester tests for Sensors/Get-MalformedPathEntries-Sensor.ps1
# Behavior tests dot-source only the script's top-level functions (never the body), mock every
# environment read and directory check, and never run a live network lookup. Direct helper
# checks use TestDrive and process-scoped variables that are restored in finally.

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
    $script:SensorText = [System.IO.File]::ReadAllText($script:Target.Path)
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
        $result = Get-MalformedPathEntry -ErrorVariable err -ErrorAction SilentlyContinue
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

    It 'inlines the detector instead of importing a module or requiring a script path' {
        $script:SensorText | Should -Not -Match 'Import-Module'
        $script:SensorText | Should -Not -Match '\$PSScriptRoot'
        $script:SensorText | Should -Match 'Get-MalformedPathEntry -ErrorAction Stop'
        $script:SensorText | Should -Match 'PATH could not be analyzed\|Sensor error\|'
        $script:SensorText | Should -Match '#Requires -Version 5\.1'
    }
}
