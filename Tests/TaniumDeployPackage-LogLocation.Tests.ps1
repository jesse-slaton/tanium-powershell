#Requires -Version 5.1
# Pester tests for the log folder in the scripts that New-InstallScript, New-RemoveScript,
# New-MsixInstallScript and New-MsixRemoveScript generate (STANDARDS.md R-24). The tests check
# the GENERATED text: each generator is invoked, its output is parsed, and the logging block is
# extracted and run with the environment lookups mocked. No generated script is run, no
# installer is run, and no machine environment variable is read or changed.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $modulePath = Join-Path (Get-RepoRoot) 'Modules/TaniumDeployPackage/TaniumDeployPackage.psd1'
    Import-Module $modulePath -Force

    function script:Get-GeneratedLogFunctionBlock {
        # Dot-sourceable text of the generated script's lookup and transcript functions.
        param([string]$Text)
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $names = 'Get-EnvironmentValue', 'Test-RunningAsSystem', 'Resolve-SupportFolder', 'Get-TempFolder', 'Get-LogFolder', 'Start-LogTranscript'
        $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $names }, $true)
        ($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"
    }
}

Describe 'Generated script log folder' -ForEach @(
    @{ Name = 'New-InstallScript (Generic)'; Prefix = 'Install'; BaseName = 'Contoso_App_1'
        Generate = { New-InstallScript -ProductName 'Contoso App' -ProductId 'Contoso/App:1' -ProductVersion '1.0' -InstallerFile 'app.exe' -InstallerType 'exe' } 
    }
    @{ Name = 'New-InstallScript (WindowsUpdate)'; Prefix = 'Install'; BaseName = 'KB5000001'
        Generate = { New-InstallScript -UpdateFile ([System.IO.FileInfo]'windows10.0-kb5000001-x64.msu') -KB 'KB5000001' -Title 'Cumulative Update' -Classification 'Security Updates' -Products 'Windows 11' } 
    }
    @{ Name = 'New-RemoveScript (Generic)'; Prefix = 'Remove'; BaseName = 'Contoso_App_1'
        Generate = { New-RemoveScript -ProductName 'Contoso App' -ProductId 'Contoso/App:1' -ProductVersion '1.0' -UninstallMethod 'registry' } 
    }
    @{ Name = 'New-RemoveScript (WindowsUpdate)'; Prefix = 'Remove'; BaseName = 'KB5000001'
        Generate = { New-RemoveScript -KB 'KB5000001' -KBNumber '5000001' -Title 'Cumulative Update' -Classification 'Security Updates' -Products 'Windows 11' } 
    }
    @{ Name = 'New-MsixInstallScript'; Prefix = 'Install'; BaseName = '9MS_ML'
        Generate = { New-MsixInstallScript -PackageName 'Notepad' -PackageId '9MS/ML' -MainPackageFile 'notepad.msixbundle' } 
    }
    @{ Name = 'New-MsixRemoveScript'; Prefix = 'Remove'; BaseName = '9MS_ML'
        Generate = { New-MsixRemoveScript -PackageName 'Notepad' -PackageId '9MS/ML' } 
    }
) {
    BeforeAll {
        $script:Text = [string](& $Generate)
        $script:Functions = Get-GeneratedLogFunctionBlock -Text $script:Text
    }

    It '<Name> output parses without errors' {
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($script:Text, [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
    }

    It '<Name> reads the machine-scope SUPPORT_LOGS_PATH when the generated script runs, not while generating' {
        $script:Text | Should -Match ([regex]::Escape("[Environment]::GetEnvironmentVariable(`$Name, `$Target)"))
        $script:Text | Should -Match ([regex]::Escape("Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH'"))
        $script:Text | Should -Match ([regex]::Escape("`$machineValue = Get-EnvironmentValue -Name `$VariableName -Target 'Machine'"))
        $script:Text | Should -Match ([regex]::Escape('$LogFolder = Get-LogFolder'))
        $script:Text | Should -Not -Match '\$env:TEMP'
    }

    It '<Name> keeps the transcript file name, sanitization and append behavior' {
        $script:Text | Should -Match ([regex]::Escape("`$LogPath = Start-LogTranscript -FileName `"$Prefix-$BaseName.log`""))
        $script:Text | Should -Match ([regex]::Escape('Start-Transcript -Path $path -Append -ErrorAction Stop'))
    }

    It '<Name> defines the lookup before it starts the transcript' {
        $script:Text.IndexOf('function Resolve-SupportFolder') | Should -BeLessThan $script:Text.IndexOf('$LogPath = Start-LogTranscript')
        $script:Text.IndexOf('function Start-LogTranscript') | Should -BeLessThan $script:Text.IndexOf('$LogPath = Start-LogTranscript')
    }

    Context 'the extracted lookup' {
        BeforeEach {
            . ([scriptblock]::Create($script:Functions))
            Mock Test-RunningAsSystem { $false }
            Mock Get-EnvironmentValue { switch ("$Target/$Name") { 'Process/TEMP' { 'C:\Profile\Temp' } 'Machine/TEMP' { 'C:\Windows\Temp' } } }
        }

        It 'uses a set machine SUPPORT_LOGS_PATH and asks for the Machine scope' {
            $supportLogs = Join-Path $TestDrive 'SupportLogs'
            Mock Get-EnvironmentValue { if ($Name -eq 'SUPPORT_LOGS_PATH') { $supportLogs } }
            Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH' | Should -Be $supportLogs
            Should -Invoke Get-EnvironmentValue -Times 1 -Exactly -ParameterFilter { $Name -eq 'SUPPORT_LOGS_PATH' -and $Target -eq 'Machine' }
        }

        It 'falls back to the user TEMP when the variable is unset' {
            Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH' | Should -Be 'C:\Profile\Temp'
        }

        It 'falls back to the user TEMP when the variable is empty' {
            Mock Get-EnvironmentValue { switch ("$Target/$Name") { 'Machine/SUPPORT_LOGS_PATH' { '' } 'Process/TEMP' { 'C:\Profile\Temp' } } }
            Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH' | Should -Be 'C:\Profile\Temp'
        }

        It 'falls back to the user TEMP when the variable is only whitespace' {
            Mock Get-EnvironmentValue { switch ("$Target/$Name") { 'Machine/SUPPORT_LOGS_PATH' { "  `t " } 'Process/TEMP' { 'C:\Profile\Temp' } } }
            Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH' | Should -Be 'C:\Profile\Temp'
        }

        It 'falls back to the machine TEMP when running as SYSTEM' {
            Mock Test-RunningAsSystem { $true }
            Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH' | Should -Be 'C:\Windows\Temp'
        }

        It 'throws when neither the variable nor TEMP has a value' {
            Mock Get-EnvironmentValue { }
            { Resolve-SupportFolder -VariableName 'SUPPORT_LOGS_PATH' } | Should -Throw '*No output folder*'
        }

        It 'creates the folder the lookup returns when it is missing' {
            $folder = Join-Path $TestDrive 'logs\sub'
            Mock Get-EnvironmentValue { if ($Name -eq 'SUPPORT_LOGS_PATH') { $folder } }
            Get-LogFolder | Should -Be $folder
            Test-Path -LiteralPath $folder -PathType Container | Should -BeTrue
        }

        It 'logs to TEMP with a warning when the folder cannot be created' {
            # A file where a parent folder should be makes CreateDirectory fail on every platform.
            $blocker = Join-Path $TestDrive 'blocker'
            Set-Content -LiteralPath $blocker -Value 'x' -Confirm:$false
            $folder = Join-Path $blocker 'logs'
            Mock Get-EnvironmentValue { switch ("$Target/$Name") { 'Machine/SUPPORT_LOGS_PATH' { $folder } 'Process/TEMP' { 'C:\Profile\Temp' } } }
            $output = @(Get-LogFolder 3>&1)
            $warnings = @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
            $result = @($output | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })
            $result | Should -Be @('C:\Profile\Temp')
            $warnings | Should -HaveCount 1
            $warnings[0].Message | Should -BeLike "*$folder*"
        }

        It 'starts the transcript in the log folder' {
            $LogFolder = Join-Path $TestDrive 'transcript-ok'
            $null = New-Item -ItemType Directory -Path $LogFolder -Force -Confirm:$false
            try { $result = @(Start-LogTranscript -FileName 'Install-x.log' 6>$null) }
            finally { $null = Stop-Transcript }
            $result | Should -Be @((Join-Path $LogFolder 'Install-x.log'))
            Test-Path -LiteralPath (Join-Path $LogFolder 'Install-x.log') -PathType Leaf | Should -BeTrue
        }

        It 'starts the transcript in TEMP with a warning when the log folder refuses it' {
            # A folder where the transcript file should be makes Start-Transcript fail on every platform.
            $LogFolder = Join-Path $TestDrive 'transcript-blocked'
            $null = New-Item -ItemType Directory -Path (Join-Path $LogFolder 'Install-x.log') -Force -Confirm:$false
            $temp = Join-Path $TestDrive 'temp'
            $null = New-Item -ItemType Directory -Path $temp -Force -Confirm:$false
            Mock Get-EnvironmentValue { if ("$Target/$Name" -eq 'Process/TEMP') { $temp } }
            try { $output = @(Start-LogTranscript -FileName 'Install-x.log' 3>&1 6>$null) }
            finally { $null = Stop-Transcript }
            $warnings = @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
            $result = @($output | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })
            $result | Should -Be @((Join-Path $temp 'Install-x.log'))
            Test-Path -LiteralPath (Join-Path $temp 'Install-x.log') -PathType Leaf | Should -BeTrue
            $warnings | Should -HaveCount 1
            $warnings[0].Message | Should -BeLike "*$LogFolder*"
        }

        It 'throws when the transcript fails and the log folder already is TEMP' {
            $LogFolder = Join-Path $TestDrive 'temp-blocked'
            $null = New-Item -ItemType Directory -Path (Join-Path $LogFolder 'Install-x.log') -Force -Confirm:$false
            Mock Get-EnvironmentValue { if ("$Target/$Name" -eq 'Process/TEMP') { $LogFolder } }
            { Start-LogTranscript -FileName 'Install-x.log' 6>$null } | Should -Throw
        }
    }
}
