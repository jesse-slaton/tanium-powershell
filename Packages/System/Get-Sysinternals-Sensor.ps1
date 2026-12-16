#Requires -Version 5.1

<#
.SYNOPSIS
    Downloads the Sysinternals Suite and extracts it into the install folder (default C:\Bin).

.DESCRIPTION
    Defines and runs Update-Sysinternals. It downloads
    https://live.sysinternals.com/Files/SysinternalsSuite.zip to SysinternalsSuite.zip in a new
    per-run folder under the staging folder, stops any running ZoomIt, ZoomIt64, Desktops,
    procexp and procexp64 processes, waits for each stopped process to exit, expands the zip
    into InstallPath overwriting existing files, then restarts the stopped programs (except
    those whose process name ends in 64) whose executable lives under InstallPath and that were
    confirmed to have exited. It never restarts a path outside the install root.

    The staging folder may be shared (the machine TEMP, C:\Windows\Temp, when running as SYSTEM),
    so the zip never goes to a predictable path there. Each run creates a folder named
    Sysinternals-<GUID> under it with New-Item without -Force, so a path that already exists is
    refused, never reused. Before anything is written, the folder's ACL is replaced: inheritance
    is disabled and only SYSTEM, BUILTIN\Administrators and the current user (by SID) get
    FullControl; the run fails if the ACL, the owner or an empty folder cannot be confirmed. The
    zip is downloaded, and extracted, from that folder, which is removed when the run ends,
    whether it succeeded or failed; a failed removal is only a warning. A zip path the caller
    names with -OldPath is resolved against the PowerShell location and is left in place.

    The install must persist, so InstallPath keeps its default of C:\Bin and is never taken from
    SUPPORT_PATH or TEMP. The staging folder for the zip (R-24) is the first of: the -StagingPath
    parameter; the machine environment variable SUPPORT_PATH (read with
    [Environment]::GetEnvironmentVariable(name, 'Machine'), because the Tanium client service
    keeps the environment it started with); the user's TEMP folder, or the machine TEMP folder
    when the script runs as SYSTEM. A missing staging folder is created. Earlier versions
    always used $env:TEMP, which for the Tanium client is the SYSTEM profile temp folder.

    A process that survives Stop-Process aborts the run before extraction with an error
    and a non-zero exit. A failed download or extraction also writes an error and exits
    non-zero, and the processes confirmed gone are still restarted by the recovery scope
    before the exit. Invoke-WebRequest and Stop-Process write verbose messages.

    Both parameters are optional. The script supports -WhatIf and -Confirm, which reach every
    download, process stop, extraction and restart through Update-Sysinternals. The function's
    -NewPath and -OldPath parameters are only reachable by editing the call at the end of the
    script; -BaseDir is the function's old name for -InstallPath and still works. A relative
    InstallPath, or one on a PowerShell drive, is resolved to the file system path first, so the
    restart check compares it with the absolute paths of the running programs.

.PARAMETER InstallPath
    The folder the suite is extracted into, and the only root a stopped program is restarted
    from. Default: C:\Bin.

.PARAMETER StagingPath
    The folder under which the per-run download folder is created. Default: SUPPORT_PATH, else
    TEMP.

.EXAMPLE
    .\Get-Sysinternals-Sensor.ps1

    Downloads the current Sysinternals Suite and extracts it into C:\Bin.

.EXAMPLE
    .\Get-Sysinternals-Sensor.ps1 -InstallPath C:\Tools -StagingPath C:\Staging

    Stages the zip in C:\Staging and extracts the suite into C:\Tools.

.NOTES
    Requires PowerShell 5.1 or later (#Requires -Version 5.1; Expand-Archive) and
    internet access to live.sysinternals.com. Needs write access to the install folder. This
    script changes files and stops processes, so it is a platform package, not a
    sensor. The folder lookup is inlined (Get-EnvironmentValue, Test-RunningAsSystem and
    Resolve-SupportFolder) so the package stays self-contained.
    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/System/Get-Sysinternals-Sensor.ps1.
    Declared differences from the pinned source: the -InstallPath and -StagingPath parameters, the
    support folder lookup for the zip, the restricted per-run download folder, the resolution
    of a relative -OldPath against the PowerShell location, and a literal, case-insensitive install-root prefix
    check in place of the wildcard -like test, so [ or ] in InstallPath cannot change which
    executables qualify.
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$InstallPath = 'C:\Bin',
    [string]$StagingPath
)

function Get-EnvironmentValue {
    # A separate function so tests can mock the environment.
    param([string]$Name, [string]$Target)
    [Environment]::GetEnvironmentVariable($Name, $Target)
}

function Test-RunningAsSystem {
    # A separate function so tests can mock the identity.
    [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
}

function Resolve-SupportFolder {
    # Parameter, else the machine variable, else the user's TEMP (the machine TEMP as SYSTEM).
    param(
        [string]$Path,
        [Parameter(Mandatory)][ValidateSet('SUPPORT_PATH', 'SUPPORT_LOGS_PATH')][string]$VariableName
    )

    if (-not [string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $machineValue = Get-EnvironmentValue -Name $VariableName -Target 'Machine'
    if (-not [string]::IsNullOrWhiteSpace($machineValue)) { return $machineValue }
    $target = if (Test-RunningAsSystem) { 'Machine' } else { 'Process' }
    $temp = Get-EnvironmentValue -Name 'TEMP' -Target $target
    if ([string]::IsNullOrWhiteSpace($temp)) {
        throw "No output folder: no parameter, no machine $VariableName and no $target TEMP value."
    }
    $temp
}

function New-StagingDirectoryName {
    # A separate function so tests can force a name collision.
    [guid]::NewGuid().ToString('N')
}

function Set-StagingDirectoryAcl {
    # Replace the folder's ACL before anything is written to it: inheritance disabled, and
    # FullControl only for SYSTEM, BUILTIN\Administrators and the current user, by SID so the
    # check is locale-independent. Then read it back and throw unless the DACL is protected,
    # grants only those principals, and one of them owns the folder.
    param([Parameter(Mandatory = $true)][string]$Path)

    $TrustedSids = @(
        (New-Object System.Security.Principal.SecurityIdentifier -ArgumentList ([System.Security.Principal.WellKnownSidType]::LocalSystemSid), $null)
        (New-Object System.Security.Principal.SecurityIdentifier -ArgumentList ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid), $null)
        [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    )
    $SidType = [System.Security.Principal.SecurityIdentifier]

    $Acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $Acl.SetAccessRuleProtection($true, $false)
    foreach ($Rule in @($Acl.GetAccessRules($true, $false, $SidType))) {
        $Acl.RemoveAccessRuleSpecific($Rule)
    }
    foreach ($Sid in $TrustedSids) {
        $Acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule -ArgumentList $Sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $Acl -ErrorAction Stop

    $TrustedValues = @($TrustedSids | ForEach-Object { $_.Value })
    $Applied = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if (-not $Applied.AreAccessRulesProtected) {
        throw "The staging folder $Path still inherits permissions."
    }
    foreach ($Rule in @($Applied.GetAccessRules($true, $true, $SidType))) {
        if ($Rule.IdentityReference.Value -notin $TrustedValues) {
            throw "The staging folder $Path grants access to $($Rule.IdentityReference.Value)."
        }
    }
    $Owner = $Applied.GetOwner($SidType).Value
    if ($Owner -notin $TrustedValues) {
        throw "The staging folder $Path is owned by $Owner."
    }
}

function Update-Sysinternals {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        $NewPath = "https://live.sysinternals.com/Files/SysinternalsSuite.zip",
        $OldPath,
        [Alias('BaseDir')]
        $InstallPath = "C:\Bin",
        $StagingPath
    )

    $Stopped = @()
    $Failed = $false
    $RunDirectory = $null
    $RunDirectoryCreated = $false
    try {

        # Running programs report absolute executable paths, so a relative install path, or one
        # on a PowerShell drive, would never match the restart prefix below. Resolve it once
        # against the PowerShell location; a drive or UNC path is already absolute.
        if ($InstallPath -notmatch '^(?:[A-Za-z]:[\\/]|\\\\)') {
            $InstallPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($InstallPath)
        }

        # The zip goes to a new per-run folder under the staging folder unless the caller named a
        # zip file. The staging folder may be shared, so the per-run folder has an unpredictable
        # name. Both paths are resolved against the PowerShell location: the .NET file APIs below
        # resolve a relative path against the process working directory instead.
        if ([string]::IsNullOrWhiteSpace($OldPath)) {
            $StagingFolder = Resolve-SupportFolder -Path $StagingPath -VariableName 'SUPPORT_PATH'
            $StagingRoot = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($StagingFolder)
            $RunDirectory = [System.IO.Path]::Combine($StagingRoot, 'Sysinternals-' + (New-StagingDirectoryName))
            $OldPath = [System.IO.Path]::Combine($RunDirectory, 'SysinternalsSuite.zip')
        }
        else {
            $OldPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OldPath)
        }

        # Download the new zip file of tools.
        if ($PSCmdlet.ShouldProcess($NewPath, 'Download Sysinternals Suite')) {
            if ($null -ne $RunDirectory) {
                $null = [System.IO.Directory]::CreateDirectory($StagingRoot)
                # No -Force: New-Item fails when the path exists, so a pre-created folder is
                # refused, never reused (and never removed below). New-Item has no -LiteralPath in
                # Windows PowerShell 5.1; its -Path is literal.
                $null = New-Item -ItemType Directory -Path $RunDirectory -ErrorAction Stop
                $RunDirectoryCreated = $true
                Set-StagingDirectoryAcl -Path $RunDirectory
                if (@(Get-ChildItem -LiteralPath $RunDirectory -Force -ErrorAction Stop).Count -gt 0) {
                    throw "The new staging folder $RunDirectory is not empty."
                }
            }
            else {
                $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($OldPath))
            }
            Invoke-WebRequest -UseBasicParsing -Uri $NewPath -OutFile $OldPath -Method Get -Verbose
        }

        # Some Sysinternals apps are often locked, so stop them before replacing files.
        # Match exact process names: a wildcard such as desktops* would also match unrelated
        # processes (the review found the Windows 11 DesktopStickerEditor being force-killed).
        # SilentlyContinue because none of these processes may be running, which Get-Process
        # reports as a "cannot find a process" error.
        $Running = Get-Process -Name ZoomIt, ZoomIt64, Desktops, procexp, procexp64 -ErrorAction SilentlyContinue

        # Stop each process and record it for restart only AFTER Stop-Process has been
        # issued, so an early terminating error still leaves the entry for the finally
        # block to restore.
        foreach ($Process in $Running) {
            if ($PSCmdlet.ShouldProcess($Process.Name, 'Stop process')) {
                # SilentlyContinue because the process may have exited between listing and stopping it.
                Stop-Process -Id $Process.Id -Force -Verbose -ErrorAction SilentlyContinue
                $Stopped += [pscustomobject]@{
                    Name = $Process.Name
                    Path = $Process.Path
                    Id = $Process.Id
                }
            }
        }

        # Wait for each stopped process to actually exit before replacing its files. A
        # survivor still holds its executable, so abort before expanding rather than
        # expand over a locked file.
        $Survivors = @()
        foreach ($Process in $Stopped) {
            # SilentlyContinue because Wait-Process reports an error if the process is already gone.
            Wait-Process -Id $Process.Id -Timeout 10 -ErrorAction SilentlyContinue
            # SilentlyContinue because the process is gone after a successful wait.
            $Remaining = Get-Process -Id $Process.Id -ErrorAction SilentlyContinue
            if ($Remaining -and -not $Remaining.HasExited) {
                $Survivors += $Process
            }
        }
        if ($Survivors.Count -gt 0) {
            $survivorNames = ($Survivors | ForEach-Object { "$($_.Name) (PID $($_.Id))" }) -join ', '
            throw "Process(es) still running after Stop-Process: $survivorNames"
        }

        # Expand the downloaded zip into the install root, overwriting existing files.
        if ($PSCmdlet.ShouldProcess($InstallPath, 'Extract Sysinternals Suite')) {
            Expand-Archive -LiteralPath $OldPath -DestinationPath $InstallPath -Force
        }
    }
    catch {
        Write-Error "Failed to update Sysinternals: $($_.Exception.Message)"
        $Failed = $true
    }
    finally {

        # Remove the per-run folder (only one this run created) whether the run succeeded or
        # failed. A failed removal is a warning: it must not hide the real error or change the
        # exit code, and the folder left behind is restricted to trusted principals. The folder
        # exists only because the gated download created it, so removing it is not prompted.
        if ($RunDirectoryCreated) {
            try {
                Remove-Item -LiteralPath $RunDirectory -Recurse -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            }
            catch {
                Write-Warning -Message "Could not remove the staging folder ${RunDirectory}: $($_.Exception.Message)" -WarningAction Continue
            }
        }

        # Restore every process we stopped that is confirmed gone, except *64 binaries
        # and except any executable outside $InstallPath. Reconcile each entry here (a
        # survivor must not be restarted as a second instance), so a process stopped
        # before an early terminating error is still restored. Before each elevated
        # restart, verify the trust boundary: the ACL of $InstallPath and of the executable
        # must not grant write-class rights to a non-trusted principal (see
        # Test-TrustedRestartPath).
        $InstallTrust = $null
        # A literal, case-insensitive directory prefix: [ and ] in the path are not wildcards,
        # and a sibling such as C:\Bin2 does not match C:\Bin.
        $InstallPrefix = $InstallPath.TrimEnd('\', '/') + '\'
        foreach ($Process in $Stopped) {
            $Remaining = Get-Process -Id $Process.Id -ErrorAction SilentlyContinue
            if ($Remaining -and -not $Remaining.HasExited) {
                # Still running: do not start a second instance.
                continue
            }
            if ($Process.Name -notlike '*64' -and $Process.Path -and $Process.Path.StartsWith($InstallPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                if ($null -eq $InstallTrust) {
                    $InstallTrust = Test-TrustedRestartPath -Path $InstallPath
                }
                if (-not $InstallTrust.Trusted) {
                    Write-Error "Refusing to restart $($Process.Name): $InstallPath untrusted ($($InstallTrust.Reason))."
                    $Failed = $true
                    continue
                }
                $ExeTrust = Test-TrustedRestartPath -Path $Process.Path
                if (-not $ExeTrust.Trusted) {
                    Write-Error "Refusing to restart $($Process.Name): $($Process.Path) untrusted ($($ExeTrust.Reason))."
                    $Failed = $true
                    continue
                }
                $restart = $false
                try {
                    $restart = $PSCmdlet.ShouldProcess($Process.Path, 'Restart')
                }
                catch {
                    # A non-interactive -Confirm throws; treat that as not confirmed.
                    Write-Warning "Restart of $($Process.Name) was not confirmed: $($_.Exception.Message)"
                    $Failed = $true
                }
                if ($restart) {
                    try {
                        Start-Process -FilePath $Process.Path
                    }
                    catch {
                        # A failed restart must not skip the remaining restarts or the exit code.
                        Write-Warning "Failed to restart $($Process.Name): $($_.Exception.Message)"
                        $Failed = $true
                    }
                }
            }
        }
    }
    if ($Failed) {
        exit 1
    }
}

# Verify the trust boundary of a path before restarting an executable from it.
#
# Trust rule: the path is trusted only when no Allow access rule grants a write-class
# right (Write, Modify, FullControl, CreateFiles, AppendData, ChangePermissions, or
# TakeOwnership) to a principal other than the three trusted identities (Administrators,
# SYSTEM, or TrustedInstaller, compared by SID so the check is locale-independent). Such
# rights would let a non-trusted principal replace the executable, so an elevated restart
# must not run it. This only reads the ACL; it never changes it.
function Test-TrustedRestartPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $TrustedSids = @(
        'S-1-5-32-544'                                                    # BUILTIN\Administrators
        'S-1-5-18'                                                        # NT AUTHORITY\SYSTEM
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'  # NT SERVICE\TrustedInstaller
    )
    $UntrustedRights = @(
        [System.Security.AccessControl.FileSystemRights]::Write
        [System.Security.AccessControl.FileSystemRights]::Modify
        [System.Security.AccessControl.FileSystemRights]::FullControl
        [System.Security.AccessControl.FileSystemRights]::CreateFiles
        [System.Security.AccessControl.FileSystemRights]::AppendData
        [System.Security.AccessControl.FileSystemRights]::ChangePermissions
        [System.Security.AccessControl.FileSystemRights]::TakeOwnership
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Trusted = $false; Path = $Path; Reason = 'path not found' }
    }

    try {
        $Acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{ Trusted = $false; Path = $Path; Reason = "cannot read ACL: $($_.Exception.Message)" }
    }
    if ($null -eq $Acl) {
        return [pscustomobject]@{ Trusted = $false; Path = $Path; Reason = 'ACL is null' }
    }

    foreach ($Rule in $Acl.Access) {
        if ($Rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
            continue
        }
        $Identity = $Rule.IdentityReference.Value
        # Compare by SID so the check does not depend on the localized account name.
        try {
            $Sid = $Rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        catch {
            # An identity that cannot be resolved to a SID is not a trusted principal.
            $Sid = $null
        }
        if ($Sid -in $TrustedSids) {
            continue
        }
        $Rights = [System.Security.AccessControl.FileSystemRights]$Rule.FileSystemRights
        foreach ($Right in $UntrustedRights) {
            if (($Rights -band $Right) -eq $Right) {
                return [pscustomobject]@{
                    Trusted = $false
                    Path = $Path
                    Reason = "modifiable by untrusted principal '$Identity'"
                }
            }
        }
    }

    return [pscustomobject]@{ Trusted = $true; Path = $Path; Reason = '' }
}

Update-Sysinternals -InstallPath $InstallPath -StagingPath $StagingPath