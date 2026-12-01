#Requires -Version 5.1
# Pester tests for Get-InstallerVersion.ps1 (issue #165).
# The MSI module is stood in for by a throwaway module that exports only cmdlets the real
# MSI module 3.3.4 exports (Get-MSIProperty, Get-MSIProductInfo, Get-MSISummaryInfo). It
# does not export Get-MSIFileInformation, so a version lookup can only succeed through a
# cmdlet the real module has.

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-StubTarget -Name 'Get-InstallerVersion.ps1'
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    $script:OriginalModulePath = $env:PSModulePath
    $script:ModuleRoot = Join-Path $TestDrive 'FakeModules'
    $script:EmptyRoot = Join-Path $TestDrive 'NoModules'
    $moduleDir = Join-Path $script:ModuleRoot 'MSI'
    New-Item -ItemType Directory -Path $moduleDir, $script:EmptyRoot -Force | Out-Null
    $moduleBody = @'
function Get-MSIProperty {
    [CmdletBinding()]
    param([string[]]$Property, [string[]]$Path, [string[]]$LiteralPath)
    # Shape of the real cmdlet: one record per property with Property and Value columns.
    $table = @(
        [pscustomobject]@{ Property = 'ProductName'; Value = 'Fake Product' }
        [pscustomobject]@{ Property = 'ProductVersion'; Value = '9.8.7' }
    )
    $table | Where-Object { -not $Property -or $Property -contains $_.Property }
}
function Get-MSIProductInfo { [CmdletBinding()] param([string[]]$ProductCode) throw 'registered products only' }
function Get-MSISummaryInfo { [CmdletBinding()] param([string[]]$Path) throw 'not a version source' }
Export-ModuleMember -Function Get-MSIProperty, Get-MSIProductInfo, Get-MSISummaryInfo
'@
    Set-Content -LiteralPath (Join-Path $moduleDir 'MSI.psm1') -Value $moduleBody -Encoding Ascii
    $script:MsiFile = Join-Path $TestDrive 'sample.msi'
    Set-Content -LiteralPath $script:MsiFile -Value 'x' -Encoding Ascii
}

Describe 'Get-InstallerVersion.ps1 Tests' {
    AfterEach {
        $env:PSModulePath = $script:OriginalModulePath
        Remove-Module MSI -Force -ErrorAction SilentlyContinue
    }

    Context 'Script Parsing' {
        It 'Should be found exactly once in the repository' {
            $script:Target.Status | Should -Be 'Found' -Because $script:Target.Message
        }

        It 'Should parse without errors and without being run' {
            $script:Target.Status | Should -Be 'Found' -Because $script:Target.Message
            $parse = Get-ScriptParseResult -Path $script:Target.Path
            $parse.ErrorCount | Should -Be 0 -Because ($parse.Errors -join '; ')
        }
    }

    Context 'MSI version through the MSI module' {
        It 'returns ProductVersion using an exported MSI cmdlet' {
            $env:PSModulePath = $script:ModuleRoot
            Get-InstallerVersion -InstallerPath $script:MsiFile | Should -Be '9.8.7'
        }

        It 'does not call a cmdlet the MSI module does not export' {
            $env:PSModulePath = $script:ModuleRoot
            $null = Get-InstallerVersion -InstallerPath $script:MsiFile -WarningVariable warned -WarningAction SilentlyContinue
            @($warned) | Should -BeNullOrEmpty -Because 'a missing cmdlet is caught and turned into a warning'
        }

        It 'warns and returns null when the MSI module is absent' {
            $env:PSModulePath = $script:EmptyRoot
            $result = Get-InstallerVersion -InstallerPath $script:MsiFile -WarningVariable warned -WarningAction SilentlyContinue
            $result | Should -BeNullOrEmpty
            ($warned -join ' ') | Should -Match 'MSI module not installed'
        }
    }
}
