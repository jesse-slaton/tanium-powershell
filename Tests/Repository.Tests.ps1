#Requires -Version 5.1
# Repository-level checks over the tracked file list. Issue #35.
#   1. Every Tests/Unit/*.Tests.ps1 names an existing script (no orphaned test file).
#   2. No tracked file name contains a space.
#   3. Every module manifest passes Test-ModuleManifest.
#   4. INVENTORY.md has exactly one row per tracked .ps1/.psm1 outside Tests/ (issue #141).
# Nothing here runs a script under test: the checks read file names, and Test-ModuleManifest
# reads the manifest. Each check has a planted fixture that it must flag, so a check cannot
# silently stop working.

BeforeDiscovery {
    $root = Split-Path -Parent $PSScriptRoot
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw 'git is not on PATH. Tests/Repository.Tests.ps1 needs git ls-files to list tracked files.'
    }
    # -z stops git quoting names with spaces or non-ASCII characters.
    $raw = & git -C $root ls-files -z
    if ($LASTEXITCODE -ne 0) {
        throw "git ls-files failed with exit code $LASTEXITCODE in '$root'."
    }
    $script:tracked = @(($raw -join '') -split "`0" | Where-Object { $_ })

    $script:unitTests = foreach ($relative in $script:tracked) {
        if ($relative -match '^Tests/Unit/[^/]+\.Tests\.ps1$') { @{ RelativePath = $relative } }
    }
    # A module manifest is a .psd1 named after its folder (Modules/Name/Name.psd1). Any other
    # tracked .psd1 must be listed in the test below as a known non-manifest data file.
    $script:manifests = foreach ($relative in $script:tracked) {
        if ($relative -notmatch '(?i)\.psd1$') { continue }
        # A root-level data file has no parent folder to name the manifest; Split-Path -Leaf on an
        # empty parent throws, so check the parent first.
        $parent = Split-Path -Parent -Path $relative
        if ($parent -and [System.IO.Path]::GetFileNameWithoutExtension($relative) -ceq (Split-Path -Leaf -Path $parent)) {
            # On Windows PowerShell, Test-ModuleManifest fails for a module that needs PowerShell 7.
            # The PowerShell 7 leg checks every manifest.
            $needs = [version](Import-PowerShellDataFile -Path (Join-Path $root $relative))['PowerShellVersion']
            @{ RelativePath = $relative; TooNew = ($PSVersionTable.PSVersion.Major -lt 6 -and $needs -and $needs -gt $PSVersionTable.PSVersion) }
        }
    }
}

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $raw = & git -C $script:repoRoot ls-files -z
    if ($LASTEXITCODE -ne 0) {
        throw "git ls-files failed with exit code $LASTEXITCODE in '$($script:repoRoot)'."
    }
    $script:trackedFiles = @(($raw -join '') -split "`0" | Where-Object { $_ })

    # Extract the backtick-quoted path from each INVENTORY.md table row.
    $inventoryPath = Join-Path $script:repoRoot 'INVENTORY.md'
    $script:inventoryRows = @(Get-Content -LiteralPath $inventoryPath | Where-Object { $_ -match '^\|\s*`([^`]+)`' } | ForEach-Object { $Matches[1] })

    # Returns the test file's target name when no tracked .ps1 or .psm1 outside Tests/ has that
    # base name (exact case); returns nothing when the target exists. Pure: takes the file list.
    function Get-OrphanedTestFile {
        param(
            [Parameter(Mandatory)][string[]]$TrackedPath,
            [Parameter(Mandatory)][string]$TestPath
        )
        $targets = @(foreach ($path in $TrackedPath) {
                if ($path -match '^Tests/' -or $path -match '\.Tests\.ps1$' -or $path -notmatch '(?i)\.psm?1$') { continue }
                [System.IO.Path]::GetFileNameWithoutExtension($path)
            })
        $target = [System.IO.Path]::GetFileName($TestPath) -replace '\.Tests\.ps1$', ''
        if ($targets -cnotcontains $target) { $target }
    }

    # Returns the tracked paths whose file or folder name holds a space. Pure.
    function Get-SpaceInNamePath {
        param([Parameter(Mandatory)][string[]]$TrackedPath)
        @($TrackedPath | Where-Object { $_ -match ' ' })
    }

    # Returns the inventory rows whose path is not a tracked non-test .ps1/.psm1, the tracked
    # non-test .ps1/.psm1 paths that have no inventory row, and any inventory path that appears
    # more than once. Pure: takes the file list and the inventory table row paths.
    function Get-InventoryDrift {
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$TrackedPath,
            [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$InventoryPath
        )
        $expected = @($TrackedPath | Where-Object { $_ -notmatch '^Tests/' -and $_ -match '(?i)\.psm?1$' })
        $extra = @($InventoryPath | Where-Object { $_ -cnotin $expected })
        $missing = @($expected | Where-Object { $_ -cnotin $InventoryPath })
        $duplicates = @($InventoryPath | Group-Object -NoElement | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
        @{ Extra = $extra; Missing = $missing; Duplicates = $duplicates }
    }

    # Returns the Test-ModuleManifest failure message for a manifest, or nothing when it passes.
    function Get-ManifestProblem {
        param([Parameter(Mandatory)][string]$Path)
        try {
            $manifest = Test-ModuleManifest -Path $Path -ErrorAction Stop -WarningAction SilentlyContinue
            # Windows PowerShell 5.1 only warns about a missing RootModule, and that warning is
            # suppressed above, so check the file explicitly instead of relying on the edition.
            if ($manifest.RootModule) {
                $rootPath = Join-Path (Split-Path -Parent $Path) $manifest.RootModule
                if (-not (Test-Path -LiteralPath $rootPath)) {
                    return "RootModule '$($manifest.RootModule)' does not exist beside the manifest"
                }
            }
        }
        catch {
            return $_.Exception.Message
        }
    }
}

Describe 'Repository: tracked file list' {
    It 'finds tracked files to check' {
        $script:trackedFiles.Count | Should -BeGreaterThan 0 -Because 'git ls-files returned nothing, so the repository checks checked nothing'
    }
}

Describe 'Repository: Tests/Unit has no orphaned test files' {
    It 'finds unit test files to check' {
        @($script:unitTests).Count | Should -BeGreaterThan 0 -Because 'no Tests/Unit/*.Tests.ps1 is tracked, so the orphan check checked nothing'
    }

    It '<RelativePath> names an existing script' -ForEach $script:unitTests {
        $missing = Get-OrphanedTestFile -TrackedPath $script:trackedFiles -TestPath $RelativePath
        $missing | Should -BeNullOrEmpty -Because "$RelativePath has no tracked .ps1 or .psm1 named '$missing' outside Tests/; rename or delete the test, or restore the script"
    }

    Context 'detection on planted fixtures' {
        It 'flags a test whose script does not exist' {
            Get-OrphanedTestFile -TrackedPath @('Sensors/Get-Real-Sensor.ps1', 'Tests/Unit/Get-Gone-Sensor.Tests.ps1') -TestPath 'Tests/Unit/Get-Gone-Sensor.Tests.ps1' | Should -Be 'Get-Gone-Sensor'
        }

        It 'flags a test whose script differs only by case' {
            Get-OrphanedTestFile -TrackedPath @('Sensors/get-real-sensor.ps1') -TestPath 'Tests/Unit/Get-Real-Sensor.Tests.ps1' | Should -Be 'Get-Real-Sensor'
        }

        It 'does not count a script under Tests/ as the target' {
            Get-OrphanedTestFile -TrackedPath @('Tests/Helper.ps1') -TestPath 'Tests/Unit/Helper.Tests.ps1' | Should -Be 'Helper'
        }

        It 'passes a test whose script exists' {
            Get-OrphanedTestFile -TrackedPath @('Packages/Get-Real-Package.ps1') -TestPath 'Tests/Unit/Get-Real-Package.Tests.ps1' | Should -BeNullOrEmpty
        }

        It 'passes a test whose target is a .psm1 module file' {
            Get-OrphanedTestFile -TrackedPath @('Modules/TaniumClient.psm1') -TestPath 'Tests/Unit/TaniumClient.Tests.ps1' | Should -BeNullOrEmpty
        }
    }
}

Describe 'Repository: no tracked file name contains a space' {
    It 'has no tracked path with a space' {
        $offenders = Get-SpaceInNamePath -TrackedPath $script:trackedFiles
        $offenders | Should -BeNullOrEmpty -Because ('rename these (a space breaks unquoted command lines and Tanium package commands): ' + ($offenders -join '; '))
    }

    Context 'detection on planted fixtures' {
        It 'flags a file name with a space' {
            Get-SpaceInNamePath -TrackedPath @('Sensors/Get Thing.ps1') | Should -Be 'Sensors/Get Thing.ps1'
        }

        It 'flags a folder name with a space' {
            Get-SpaceInNamePath -TrackedPath @('Packages/My Folder/Get-Thing.ps1') | Should -Be 'Packages/My Folder/Get-Thing.ps1'
        }

        It 'passes a path without a space' {
            Get-SpaceInNamePath -TrackedPath @('Packages/Get-Thing.ps1') | Should -BeNullOrEmpty
        }
    }
}

Describe 'Repository: module manifests' {
    It 'finds at least one module manifest to check' {
        @($script:trackedFiles | Where-Object { $_ -match '(?i)\.psd1$' }).Count | Should -BeGreaterThan 0 -Because 'no Modules/Name/Name.psd1 is tracked, so the manifest check checked nothing'
    }

    It 'has no tracked .psd1 that is not a module manifest (add a deliberate exception here if one is needed)' {
        # Known non-manifest .psd1 data files. The pattern gate's shrinking baseline is data, and so
        # are the case files in Tests/AgentReplay/, which AgentReplay.Tests.ps1 checks.
        $dataFiles = @('.pattern-baseline.psd1', 'Tests/shards.psd1')
        $manifestPaths = @($script:trackedFiles | Where-Object {
                if ($_ -notmatch '(?i)\.psd1$') { return $false }
                $parent = Split-Path -Parent -Path $_
                return ($parent -and [System.IO.Path]::GetFileNameWithoutExtension($_) -ceq (Split-Path -Leaf -Path $parent))
            })
        $other = @($script:trackedFiles | Where-Object { $_ -match '(?i)\.psd1$' -and $_ -cnotin $manifestPaths -and $_ -cnotin $dataFiles -and $_ -cnotmatch '^Tests/AgentReplay/[^/]+\.psd1$' })
        $other | Should -BeNullOrEmpty -Because ('a .psd1 outside the Modules/Name/Name.psd1 layout is not checked as a manifest: ' + ($other -join '; '))
    }

    It '<RelativePath> passes Test-ModuleManifest' -ForEach @($script:manifests | Where-Object { -not $_.TooNew }) {
        $problem = Get-ManifestProblem -Path (Join-Path $script:repoRoot $RelativePath)
        $problem | Should -BeNullOrEmpty
    }

    Context 'detection on planted fixtures' {
        BeforeAll {
            $script:fixtureDir = Join-Path $TestDrive 'manifests'
            $null = New-Item -ItemType Directory -Path $script:fixtureDir
            # RootModule names a file that is not there.
            $script:missingRoot = Join-Path $script:fixtureDir 'MissingRoot.psd1'
            Set-Content -LiteralPath $script:missingRoot -Value "@{ RootModule = 'Nope.psm1'; ModuleVersion = '1.0.0'; GUID = 'f5e2d3a1-7b4c-4f8e-9d2a-6c1b5e8a3f7d' }"
            # ModuleVersion is not a version.
            $script:badVersion = Join-Path $script:fixtureDir 'BadVersion.psd1'
            Set-Content -LiteralPath $script:badVersion -Value "@{ ModuleVersion = 'not-a-version'; GUID = 'f5e2d3a1-7b4c-4f8e-9d2a-6c1b5e8a3f7d' }"
            # A valid manifest with a root module that exists.
            Set-Content -LiteralPath (Join-Path $script:fixtureDir 'Good.psm1') -Value 'function Get-Good { }'
            $script:good = Join-Path $script:fixtureDir 'Good.psd1'
            Set-Content -LiteralPath $script:good -Value "@{ RootModule = 'Good.psm1'; ModuleVersion = '1.0.0'; GUID = 'f5e2d3a1-7b4c-4f8e-9d2a-6c1b5e8a3f7d' }"
        }

        It 'flags a manifest whose root module is missing' {
            Get-ManifestProblem -Path $script:missingRoot | Should -Not -BeNullOrEmpty
        }

        It 'flags a manifest with an invalid version' {
            Get-ManifestProblem -Path $script:badVersion | Should -Not -BeNullOrEmpty
        }

        It 'passes a valid manifest' {
            Get-ManifestProblem -Path $script:good | Should -BeNullOrEmpty
        }
    }
}

Describe 'Repository: INVENTORY.md matches the tracked file list' {
    It 'finds inventory rows to check' {
        $script:inventoryRows.Count | Should -BeGreaterThan 0 -Because 'INVENTORY.md has no table rows, so the drift check checked nothing'
    }

    It 'has no inventory row for an untracked or test file' {
        $drift = Get-InventoryDrift -TrackedPath $script:trackedFiles -InventoryPath $script:inventoryRows
        $drift.Extra | Should -BeNullOrEmpty -Because ('these INVENTORY.md rows name files that are not tracked non-test .ps1/.psm1: ' + ($drift.Extra -join '; '))
    }

    It 'has an inventory row for every tracked non-test .ps1/.psm1' {
        $drift = Get-InventoryDrift -TrackedPath $script:trackedFiles -InventoryPath $script:inventoryRows
        $drift.Missing | Should -BeNullOrEmpty -Because ('these tracked files have no INVENTORY.md row: ' + ($drift.Missing -join '; '))
    }

    It 'has no duplicate inventory rows' {
        $drift = Get-InventoryDrift -TrackedPath $script:trackedFiles -InventoryPath $script:inventoryRows
        $drift.Duplicates | Should -BeNullOrEmpty -Because ('these paths appear more than once in INVENTORY.md: ' + ($drift.Duplicates -join '; '))
    }

    It 'documents a total count that matches the row count' {
        $inventoryPath = Join-Path $script:repoRoot 'INVENTORY.md'
        $content = Get-Content -LiteralPath $inventoryPath
        $headerLine = $content | Where-Object { $_ -match '\((\d+) files\)' } | Select-Object -First 1
        $documentedTotal = [int]$Matches[1]
        $documentedTotal | Should -Be $script:inventoryRows.Count -Because "INVENTORY.md header says $documentedTotal files but has $($script:inventoryRows.Count) rows"
    }

    Context 'detection on planted fixtures' {
        It 'flags an inventory row for a file that is not tracked' {
            $drift = Get-InventoryDrift -TrackedPath @('Sensors/Get-Real-Sensor.ps1') -InventoryPath @('Sensors/Get-Real-Sensor.ps1', 'Sensors/Get-Gone-Sensor.ps1')
            $drift.Extra | Should -Be 'Sensors/Get-Gone-Sensor.ps1'
        }

        It 'flags a tracked file with no inventory row' {
            $drift = Get-InventoryDrift -TrackedPath @('Sensors/Get-Real-Sensor.ps1', 'Sensors/Get-New-Sensor.ps1') -InventoryPath @('Sensors/Get-Real-Sensor.ps1')
            $drift.Missing | Should -Be 'Sensors/Get-New-Sensor.ps1'
        }

        It 'flags a duplicate inventory row' {
            $drift = Get-InventoryDrift -TrackedPath @('Sensors/Get-Real-Sensor.ps1') -InventoryPath @('Sensors/Get-Real-Sensor.ps1', 'Sensors/Get-Real-Sensor.ps1')
            $drift.Duplicates | Should -Be 'Sensors/Get-Real-Sensor.ps1'
        }

        It 'ignores tracked files under Tests/' {
            $drift = Get-InventoryDrift -TrackedPath @('Sensors/Get-Real-Sensor.ps1', 'Tests/Helper.ps1') -InventoryPath @('Sensors/Get-Real-Sensor.ps1')
            $drift.Missing | Should -BeNullOrEmpty
            $drift.Extra | Should -BeNullOrEmpty
            $drift.Duplicates | Should -BeNullOrEmpty
        }

        It 'ignores tracked non-script files' {
            $drift = Get-InventoryDrift -TrackedPath @('Sensors/Get-Real-Sensor.ps1', 'README.md') -InventoryPath @('Sensors/Get-Real-Sensor.ps1')
            $drift.Missing | Should -BeNullOrEmpty
            $drift.Extra | Should -BeNullOrEmpty
            $drift.Duplicates | Should -BeNullOrEmpty
        }

        It 'passes when inventory and tracked files agree' {
            $drift = Get-InventoryDrift -TrackedPath @('Sensors/Get-Real-Sensor.ps1', 'Modules/Mod.psm1') -InventoryPath @('Sensors/Get-Real-Sensor.ps1', 'Modules/Mod.psm1')
            $drift.Missing | Should -BeNullOrEmpty
            $drift.Extra | Should -BeNullOrEmpty
            $drift.Duplicates | Should -BeNullOrEmpty
        }
    }
}
