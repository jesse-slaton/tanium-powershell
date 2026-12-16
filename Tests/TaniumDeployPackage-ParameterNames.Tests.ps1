#Requires -Version 5.1
# Pester tests for the parameter names of New-InstallScript and New-RemoveScript (issue #219)
# and for the callers in Get-WinGetPackage.ps1 and Get-UpdateCatalogPackage.ps1. The tests
# generate script text and parse it; no generated script and no caller is run.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path (Get-RepoRoot) 'Modules/TaniumDeployPackage/TaniumDeployPackage.psd1') -Force

    function script:Test-ScriptParses {
        param([string]$Text)
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
        @($errors).Count -eq 0
    }

    function script:Get-CommandCallText {
        # The text of every call to the named command in a script file.
        param([string]$Path, [string]$Name)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $Name }, $true)
        @($calls | ForEach-Object { $_.Extent.Text })
    }
}

Describe 'New-InstallScript timeout parameter' {
    It 'declares TimeoutSeconds with Timeout as its alias' {
        $parameters = (Get-Command New-InstallScript).Parameters
        $parameters.ContainsKey('TimeoutSeconds') | Should -BeTrue
        $parameters['TimeoutSeconds'].Aliases | Should -Contain 'Timeout'
        $parameters.ContainsKey('Timeout') | Should -BeFalse
    }

    It 'accepts -<Name> and generates a script that parses' -TestCases @(
        @{ Name = 'TimeoutSeconds' }
        @{ Name = 'Timeout' }
    ) {
        $arguments = @{ ProductName = 'Contoso App'; ProductId = 'Contoso/App:1'; ProductVersion = '1.0'; InstallerFile = 'app.exe'; InstallerType = 'exe'; $Name = 600 }
        $text = New-InstallScript @arguments
        $text | Should -Not -BeNullOrEmpty
        Test-ScriptParses -Text $text | Should -BeTrue
    }

    It 'is called with -TimeoutSeconds by Get-WinGetPackage.ps1' {
        $path = Join-Path (Get-RepoRoot) 'Admin/Software/WinGetPackage/Get-WinGetPackage.ps1'
        $calls = @(Get-CommandCallText -Path $path -Name 'New-InstallScript')
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) { $call | Should -Not -Match '-Timeout\b(?!Seconds)' }
        ($calls -join "`n") | Should -Match '-TimeoutSeconds\b'
    }
}

Describe 'New-RemoveScript KBNumber' {
    BeforeAll {
        $script:Common = @{ Title = 'Cumulative Update'; Classification = 'Security Updates'; Products = 'Windows 11' }
    }

    It 'makes KBNumber optional' {
        $attributes = (Get-Command New-RemoveScript).Parameters['KBNumber'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] }
        @($attributes | Where-Object { $_.Mandatory }).Count | Should -Be 0
    }

    It 'derives the number from KB <KB> when KBNumber is omitted' -TestCases @(
        @{ KB = 'KB5000001' }
        @{ KB = 'kb5000001' }
        @{ KB = 'Kb5000001' }
        @{ KB = '5000001' }
        @{ KB = ' KB5000001 ' }
    ) {
        $text = New-RemoveScript -KB $KB @script:Common
        $text | Should -Match ([regex]::Escape('$KBNumber = "5000001"'))
        Test-ScriptParses -Text $text | Should -BeTrue
    }

    It 'derives the number when KBNumber is blank (<Label>)' -TestCases @(
        @{ Label = 'empty'; Value = '' }
        @{ Label = 'spaces'; Value = '   ' }
        @{ Label = 'tab'; Value = "`t" }
    ) {
        $text = New-RemoveScript -KB 'KB5000001' -KBNumber $Value @script:Common
        $text | Should -Match ([regex]::Escape('$KBNumber = "5000001"'))
        Test-ScriptParses -Text $text | Should -BeTrue
    }

    It 'keeps an explicit KBNumber' {
        $text = New-RemoveScript -KB 'KB5000001' -KBNumber '9999999' @script:Common
        $text | Should -Match ([regex]::Escape('$KBNumber = "9999999"'))
        $text | Should -Not -Match ([regex]::Escape('$KBNumber = "5000001"'))
        Test-ScriptParses -Text $text | Should -BeTrue
    }

    It 'no longer receives -KBNumber from Get-UpdateCatalogPackage.ps1' {
        $path = Join-Path (Get-RepoRoot) 'Admin/Software/UpdateCatalogPackage/Get-UpdateCatalogPackage.ps1'
        $calls = @(Get-CommandCallText -Path $path -Name 'New-RemoveScript')
        $calls.Count | Should -Be 1
        $calls[0] | Should -Not -Match '-KBNumber'
    }
}
