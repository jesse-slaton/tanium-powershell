# Findings that predate the pattern gate (#176), one count per file and rule. The gate
# fails on an error-level occurrence beyond that count (a new warning is reported but does
# not fail), on an entry that records more than the tree has, and on an entry added or
# raised over the base ref or an error-level finding replacing a baselined one at the same
# count (a warning replacement is reported but does not fail), so the baseline only shrinks.
# The comparison is skipped when no base ref resolves, for example in a shallow checkout without
# the base branch; pass -BaselineBase in that case. The rules and their defaults live in
# Tools/Test-ScriptPatterns.ps1.
@{
    'Admin/Deploy/Add-TaniumClientDeploySelfService-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/FileSystem/Get-TaniumClientDeployDbFile-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/FileSystem/Get-TaniumClientPatchCabFileSize-Package.ps1' = @{
        'literal-path' = 1
        'web-timeout' = 1
    }
    'Admin/FileSystem/Remove-TaniumClientPatchSettingsFile-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/FileSystem/Set-TaniumClientDeployDbFile-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/FileSystem/Test-TaniumClientPatchXmlFile-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Get-TaniumClientDeployDirectory-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Get-TaniumClientDeployEussActivities-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Get-TaniumClientDeployVersion-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Get-TaniumClientPatchConfiguration-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Get-TaniumClientPatchData-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Get-TaniumClientPatchDirectory-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Get-TaniumClientPatchProductScanResults-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Get-TaniumClientPatchScanResults-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Get-TaniumClientPatchScanStatistics-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/New-TaniumClientDeployDeployment-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Remove-TaniumClientPatchDeployment-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Remove-TaniumClientPatchDeploymentResult-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Remove-TaniumClientPatchDeploymentStatus-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Remove-TaniumClientPatchLatestErrors-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Remove-TaniumClientPatchScanResults-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Set-TaniumClientDeployDirectory-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Set-TaniumClientDeployLogLevel-Package.ps1' = @{
        'literal-path' = 2
    }
    'Admin/Office/Set-TaniumClientPatchDirectory-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Set-TaniumClientPatchProcessOptions-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Start-TaniumClientDeploySelfServiceClient-Package.ps1' = @{
        'literal-path' = 3
    }
    'Admin/Office/Stop-TaniumClientPatchTswProcess-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Office/Sync-TaniumClientDeployConfig-Package.ps1' = @{
        'literal-path' = 3
    }
    'Admin/Office/Update-TaniumClientPatchDeployment-Package.ps1' = @{
        'literal-path' = 1
    }
    'Admin/Software/UpdateCatalogPackage/Get-UpdateCatalogPackage.ps1' = @{
        'literal-path' = 6
        'silentlycontinue-comment' = 1
    }
    'Admin/Software/WinGetPackage/Get-WinGetPackage.ps1' = @{
        'literal-path' = 14
        'silentlycontinue-comment' = 10
    }
    'Modules/TaniumDeployPackage/Private/Get-InstallerVersion.ps1' = @{
        'literal-path' = 1
    }
    'Modules/TaniumDeployPackage/Public/Get-InstallerDefaults.ps1' = @{
        'literal-path' = 4
    }
    'Modules/TaniumDeployPackage/Public/Invoke-FileDownload.ps1' = @{
        'literal-path' = 3
        'silentlycontinue-comment' = 2
    }
    'Modules/TaniumDeployPackage/Public/New-TaniumDeployMetadata.ps1' = @{
        'literal-path' = 1
    }
    'Packages/FileSystem/Copy-DBVisLicFile-Package.ps1' = @{
        'literal-path' = 2
    }
    'Packages/FileSystem/Export-DriveHealthStats2-Package.ps1' = @{
        'fixed-temp-name' = 2
        'nested-confirm' = 2
        'shouldprocess-try' = 1
        'silentlycontinue-comment' = 1
    }
    'Packages/FileSystem/Get-PrimaryorLoggedInUserProfilePath-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/FileSystem/Get-TaniumClientFileModificationTime-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/FileSystem/NewSafeDiskCleanUp-Package.ps1' = @{
        'literal-path' = 2
        'silentlycontinue-comment' = 3
    }
    'Packages/General/BulkSNTix-Package.ps1' = @{
        'literal-path' = 1
        'silentlycontinue-comment' = 1
        'web-timeout' = 1
    }
    'Packages/General/CreateChromeBackupScheduledTask-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/General/Get-MSExchData-Package.ps1' = @{
        'literal-path' = 5
        'silentlycontinue-comment' = 10
    }
    'Packages/General/Implement-Reorganization-Package.ps1' = @{
        'literal-path' = 20
        'shouldprocess-try' = 17
        'silentlycontinue-comment' = 1
    }
    'Packages/General/New-TaniumClientEndUserNotification-Package.ps1' = @{
        'literal-path' = 5
    }
    'Packages/General/Read-TaniumClientCxMailbox-Package.ps1' = @{
        'literal-path' = 5
    }
    'Packages/General/Set-Mig_LocationTag-Package.ps1' = @{
        'literal-path' = 1
        'web-timeout' = 2
    }
    'Packages/Network/Create-ScriptInventory-Package.ps1' = @{
        'silentlycontinue-comment' = 3
    }
    'Packages/Office/Get-TaniumClient-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Get-TaniumClientActionHistoryStatistics-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Get-TaniumClientApiToken-Package.ps1' = @{
        'literal-path' = 2
    }
    'Packages/Office/Get-TaniumClientCustomTag-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Get-TaniumClientCxConfigurationManifestRevision-Package.ps1' = @{
        'literal-path' = 2
    }
    'Packages/Office/Get-TaniumClientDbTable-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Get-TaniumClientDirectory-Package.ps1' = @{
        'literal-path' = 1
        'silentlycontinue-comment' = 2
    }
    'Packages/Office/Get-TaniumClientSensorHistoryStatistics-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Get-TaniumClientSize-Package.ps1' = @{
        'silentlycontinue-comment' = 2
    }
    'Packages/Office/Get-TaniumClientTpython-Package.ps1' = @{
        'literal-path' = 2
    }
    'Packages/Office/New-TaniumClientCustomTag-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Remove-TaniumClientCustomTag-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Restart-TaniumClientCx-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Test-Office64bit-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Test-TaniumClientDirectoryAccess-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Office/Write-TaniumClientCxMailbox-Package.ps1' = @{
        'literal-path' = 4
    }
    'Packages/Registry/Get-TaniumClientRegistryPath-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Registry/Get-TaniumClientUninstallRegistry-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Security/Get-ClientAuthenticationCerts-Package.ps1' = @{
        'literal-path' = 3
    }
    'Packages/Security/Get-ClientAuthenticationCertsfromJSON-Package.ps1' = @{
        'literal-path' = 1
    }
    'Packages/Security/Set-ClientAuthenticationCertstoJSON-Package.ps1' = @{
        'literal-path' = 2
    }
    'Packages/System/Get-Sysinternals-Sensor.ps1' = @{
        'silentlycontinue-comment' = 1
        'web-timeout' = 1
    }
    'Packages/System/Get-TaniumClientProcessLoadedModules-Package.ps1' = @{
        'literal-path' = 3
    }
    'Packages/System/GetNETFrameworkVersionScript-Package.ps1' = @{
        'web-timeout' = 1
    }
    'Packages/System/parseCBSLOG-Package.ps1' = @{
        'literal-path' = 2
    }
    'Packages/System/RepairWMI-Package.ps1' = @{
        'literal-path' = 2
        'silentlycontinue-comment' = 12
    }
    'Packages/System/StartWPRSession-Sensor.ps1' = @{
        'shouldprocess-try' = 1
    }
    'Sensors/Get-OfficeAddIns-Sensor.ps1' = @{
        'literal-path' = 1
    }
    'Sensors/Get-OfficeCOMAddins-Sensor.ps1' = @{
        'literal-path' = 1
        'silentlycontinue-comment' = 2
    }
    'Sensors/Get-PrimaryUserManager.ps1' = @{
        'literal-path' = 1
    }
    'Sensors/GetLastLoggedInUserDetails.ps1' = @{
        'literal-path' = 1
    }
    'Sensors/GetPrimaryUserLocation.ps1' = @{
        'literal-path' = 1
    }
    'Sensors/System/MIGPendingRebootforTanium-Sensor.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/CharacterPolicy.Tests.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/GitHooks.Tests.ps1' = @{
        'literal-path' = 1
        'silentlycontinue-comment' = 6
    }
    'Tests/IdentifierPolicy.Tests.ps1' = @{
        'silentlycontinue-comment' = 3
    }
    'Tests/Install-TestDependencies.ps1' = @{
        'silentlycontinue-comment' = 2
    }
    'Tests/Install-TestDependencies.Tests.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/Repository.Tests.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/Smoke.Tests.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/TestHelpers.psm1' = @{
        'silentlycontinue-comment' = 3
    }
    'Tests/TestHelpers.Tests.ps1' = @{
        'silentlycontinue-comment' = 6
    }
    'Tests/Unit/Export-DriveHealthStats2-Package.Tests.ps1' = @{
        'fixed-temp-name' = 2
        'silentlycontinue-comment' = 14
    }
    'Tests/Unit/Get-AttachedMonitorInfo-Sensor.Tests.ps1' = @{
        'silentlycontinue-comment' = 2
    }
    'Tests/Unit/Get-InstallerVersion.Tests.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/Unit/GetGeoIP-Sensor.Tests.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tests/Unit/GetOfficeVersion-Package.Tests.ps1' = @{
        'fixed-temp-name' = 10
        'silentlycontinue-comment' = 3
    }
    'Tests/Unit/StartWPRSession-Sensor.Tests.ps1' = @{
        'silentlycontinue-comment' = 14
    }
    'Tests/Unit/TaniumFileHash-Package.Tests.ps1' = @{
        'silentlycontinue-comment' = 9
    }
    'Tools/Hooks/pre-push.ps1' = @{
        'silentlycontinue-comment' = 4
    }
    'Tools/Install-GitHooks.ps1' = @{
        'shouldprocess-try' = 3
    }
    'Tools/Test-TrackedCharacters.ps1' = @{
        'silentlycontinue-comment' = 1
    }
    'Tools/Test-TrackedIdentifiers.ps1' = @{
        'silentlycontinue-comment' = 1
    }
}
