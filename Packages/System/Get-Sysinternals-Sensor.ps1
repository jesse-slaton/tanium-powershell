#Requires -Version 5.1

<#
.SYNOPSIS
    Downloads the Sysinternals Suite and extracts it into C:\Bin.

.DESCRIPTION
    Defines and runs Update-Sysinternals with its default values. It downloads
    https://live.sysinternals.com/Files/SysinternalsSuite.zip to
    $env:TEMP\SysinternalsSuite.zip, stops any running ZoomIt, ZoomIt64, Desktops,
    procexp and procexp64 processes, waits for each stopped process to exit, expands the
    zip into C:\Bin overwriting existing files, then restarts the stopped programs
    (except those whose process name ends in 64) whose executable lives under C:\Bin and
    that were confirmed to have exited. It never restarts a path outside the install
    root. The downloaded zip is left in $env:TEMP.

    A process that survives Stop-Process aborts the run before extraction with an error
    and a non-zero exit. A failed download or extraction also writes an error and exits
    non-zero, and the processes confirmed gone are still restarted by the recovery scope
    before the exit. Invoke-WebRequest and Stop-Process write verbose messages.

    The script takes no parameters. The function's -NewPath, -OldPath and -BaseDir
    parameters are only reachable by editing the call at the end of the script.

.EXAMPLE
    .\Get-Sysinternals-Sensor.ps1

    Downloads the current Sysinternals Suite and extracts it into C:\Bin.

.NOTES
    Requires PowerShell 5.1 or later (#Requires -Version 5.1; Expand-Archive) and
    internet access to live.sysinternals.com. Needs write access to C:\Bin. This
    script changes files and stops processes, so it is a platform package, not a
    sensor.
    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/System/Get-Sysinternals-Sensor.ps1.
#>


function Update-Sysinternals {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        $NewPath = "https://live.sysinternals.com/Files/SysinternalsSuite.zip",
        $OldPath = "$Env:Temp\SysinternalsSuite.zip",
        $BaseDir = "C:\Bin"
    )

    $Stopped = @()
    $Failed = $false
    try {

        # Download the new zip file of tools.
        if ($PSCmdlet.ShouldProcess($NewPath, 'Download Sysinternals Suite')) {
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
                    Id   = $Process.Id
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
        if ($PSCmdlet.ShouldProcess($BaseDir, 'Extract Sysinternals Suite')) {
            Expand-Archive -LiteralPath $OldPath -DestinationPath $BaseDir -Force
        }
    }
    catch {
        Write-Error "Failed to update Sysinternals: $($_.Exception.Message)"
        $Failed = $true
    }
    finally {

        # Restore every process we stopped that is confirmed gone, except *64 binaries
        # and except any executable outside $BaseDir. Reconcile each entry here (a
        # survivor must not be restarted as a second instance), so a process stopped
        # before an early terminating error is still restored. Before each elevated
        # restart, verify the trust boundary: the ACL of $BaseDir and of the executable
        # must not grant write-class rights to a non-trusted principal (see
        # Test-TrustedRestartPath).
        $BaseDirTrust = $null
        foreach ($Process in $Stopped) {
            $Remaining = Get-Process -Id $Process.Id -ErrorAction SilentlyContinue
            if ($Remaining -and -not $Remaining.HasExited) {
                # Still running: do not start a second instance.
                continue
            }
            if ($Process.Name -notlike '*64' -and $Process.Path -like "$BaseDir\*") {
                if ($null -eq $BaseDirTrust) {
                    $BaseDirTrust = Test-TrustedRestartPath -Path $BaseDir
                }
                if (-not $BaseDirTrust.Trusted) {
                    Write-Error "Refusing to restart $($Process.Name): $BaseDir untrusted ($($BaseDirTrust.Reason))."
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
                    Path    = $Path
                    Reason  = "modifiable by untrusted principal '$Identity'"
                }
            }
        }
    }

    return [pscustomobject]@{ Trusted = $true; Path = $Path; Reason = '' }
}

Update-Sysinternals
