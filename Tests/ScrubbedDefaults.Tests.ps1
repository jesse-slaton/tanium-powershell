#Requires -Version 5.1
# Pester tests for the parameters that replaced organization-specific values (issue #26): tenant
# names, mail server, license holder, state folder and registry key names, dev-root paths.
# Each script is parsed, never run; the tests read the param block and check that the parameter
# exists and that its default is derived (environment, script folder, current directory, home,
# another parameter) or a neutral name, never a drive-letter dev root.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot

    function script:Get-ParamDefault {
        # Returns a hashtable of parameter name -> default expression text ('' for none).
        param ([string]$RelativePath)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo $RelativePath), [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $table = @{}
        if ($null -eq $ast.ParamBlock) { return $table }
        foreach ($p in $ast.ParamBlock.Parameters) {
            $table[$p.Name.VariablePath.UserPath] = if ($null -ne $p.DefaultValue) { $p.DefaultValue.Extent.Text } else { '' }
        }
        $table
    }
}

Describe 'Scripts take organization-specific values from parameters' {
    It '<Path> declares -<Param> with a derived or neutral default' -ForEach @(
        @{ Path = 'Packages/General/BulkSNTix-Package.ps1'; Param = 'ServiceNowInstance'; Match = '\$env:SERVICENOW_INSTANCE' }
        @{ Path = 'Packages/General/BulkSNTix-Package.ps1'; Param = 'ServiceNowStageInstance'; Match = '\$env:SERVICENOW_STAGE_INSTANCE' }
        @{ Path = 'Packages/General/BulkSNTix-Package.ps1'; Param = 'SmtpServer'; Match = '\$env:SERVICENOW_SMTP_SERVER' }
        @{ Path = 'Packages/General/BulkSNTix-Package.ps1'; Param = 'FeedFile'; Match = '\$PSScriptRoot' }
        @{ Path = 'Packages/FileSystem/Copy-DBVisLicFile-Package.ps1'; Param = 'LicenseName'; Match = "^'Example Organization, Inc\.'$" }
        @{ Path = 'Packages/FileSystem/Copy-DBVisLicFile-Package.ps1'; Param = 'LicenseOrg'; Match = '^\$LicenseName$' }
        @{ Path = 'Packages/FileSystem/NewSafeDiskCleanUp-Package.ps1'; Param = 'VendorName'; Match = 'Tanium-Utilities' }
        @{ Path = 'Packages/General/CreateChromeBackupScheduledTask-Package.ps1'; Param = 'VendorName'; Match = 'Tanium-Utilities' }
        @{ Path = 'Packages/System/RepairWMI-Package.ps1'; Param = 'VendorName'; Match = 'Tanium-Utilities' }
        @{ Path = 'Packages/System/RepairWMI-Package.ps1'; Param = 'WorkFolder'; Match = '\$VendorName' }
        @{ Path = 'Packages/Security/Get-ClientAuthenticationCerts-Package.ps1'; Param = 'OutputDir'; Match = '\$VendorName' }
        @{ Path = 'Packages/Security/Set-ClientAuthenticationCertstoJSON-Package.ps1'; Param = 'OutputDir'; Match = '\$VendorName' }
        @{ Path = 'Packages/Security/Get-ClientAuthenticationCertsfromJSON-Package.ps1'; Param = 'InputDir'; Match = '\$VendorName' }
        @{ Path = 'Packages/General/WQL-LastModifiedExample-Package.ps1'; Param = 'JsonPath'; Match = '\$VendorName' }
        @{ Path = 'Sensors/GetOdbcDsnsToJSON.ps1'; Param = 'OutputDir'; Match = '\$VendorName' }
        @{ Path = 'Admin/Get-AttachedMonitorInfo-Sensor.ps1'; Param = 'ManufacturerCsvPath'; Match = '^$' }
        @{ Path = 'Admin/Get-AttachedMonitorInfo-Sensor.ps1'; Param = 'VendorName'; Match = '^$' }
        @{ Path = 'Admin/Software/WinGetPackage/Get-WinGetPackage.ps1'; Param = 'OutputPath'; Match = '^\$PWD$' }
        @{ Path = 'Packages/General/Generate-InventoryReports-Package.ps1'; Param = 'InventoryCsv'; Match = 'Get-Location' }
        @{ Path = 'Packages/General/Generate-InventoryReports-Package.ps1'; Param = 'OutputPath'; Match = 'Get-Location' }
        @{ Path = 'Packages/Network/Create-ScriptInventory-Package.ps1'; Param = 'RootPath'; Match = 'Get-Location' }
        @{ Path = 'Packages/Network/Create-ScriptInventory-Package.ps1'; Param = 'OutputCsv'; Match = '\$RootPath' }
        @{ Path = 'Packages/Network/Create-ScriptInventory-Package.ps1'; Param = 'SummaryOutput'; Match = '\$RootPath' }
        @{ Path = 'Sensors/General/Generate-RenamePlan-Sensor.ps1'; Param = 'InventoryCsv'; Match = 'Get-Location' }
        @{ Path = 'Sensors/General/Generate-RenamePlan-Sensor.ps1'; Param = 'OutputCsv'; Match = 'Get-Location' }
        @{ Path = 'Packages/General/Implement-Reorganization-Package.ps1'; Param = 'ExternalReposPath'; Match = '\$HOME' }
    ) {
        $defaults = Get-ParamDefault $Path
        $defaults.ContainsKey($Param) | Should -BeTrue -Because "$Path must declare -$Param"
        $defaults[$Param] | Should -Match $Match
    }

    It 'no parameter default in <Path> is a drive-letter path' -ForEach @(
        @{ Path = 'Packages/General/Generate-InventoryReports-Package.ps1' }
        @{ Path = 'Packages/Network/Create-ScriptInventory-Package.ps1' }
        @{ Path = 'Sensors/General/Generate-RenamePlan-Sensor.ps1' }
        @{ Path = 'Packages/General/Implement-Reorganization-Package.ps1' }
        @{ Path = 'Packages/General/BulkSNTix-Package.ps1' }
    ) {
        $defaults = Get-ParamDefault $Path
        foreach ($name in $defaults.Keys) {
            $defaults[$name] | Should -Not -Match '^["''][A-Za-z]:' -Because "-$name must not default to a fixed drive path"
        }
    }

    It 'BulkSNTix has no tenant, mail server or feed path left as a literal' {
        $text = Get-Content -LiteralPath (Join-Path $script:Repo 'Packages/General/BulkSNTix-Package.ps1') -Raw
        $text | Should -Not -Match '(?i)https?://[a-z0-9-]+\.service-now\.com'
        $text | Should -Not -Match '(?i)-SmtpServer\s+(?!smtp\.example\.com)[a-z0-9][a-z0-9.-]*\.[a-z]{2,}\b'
    }

    It 'the license block seal stays redacted' {
        $text = Get-Content -LiteralPath (Join-Path $script:Repo 'Packages/FileSystem/Copy-DBVisLicFile-Package.ps1') -Raw
        $text | Should -Match 'dbvis\.license\.seal\s+=\s+REDACTED'
    }
}
