# Shared helpers for the repository git hooks (issue #37). Kept small on purpose: the hook
# scripts next to this file hold the logic, this module only wraps git, the pinned
# PSScriptAnalyzer and the staged-content spelling, Markdown and grammar checks. Targets
# PowerShell 7 (the hook runtime), not Windows PowerShell 5.1.

Set-StrictMode -Version Latest

function Get-HookBypassText {
    <# .SYNOPSIS Returns the one-line bypass instruction for a hook ('commit' or 'push'). #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][ValidateSet('commit', 'push')][string]$Hook)
    "Bypass once (your call, never an agent's): git $Hook --no-verify"
}

function Invoke-GitRaw {
    <#
    .SYNOPSIS
        Runs git and returns its stdout as raw bytes (no text decoding, no newline rewriting).

    .DESCRIPTION
        Uses a Process with a raw stdout stream because the call operator decodes native output
        as text in PowerShell 7, which would corrupt a blob read for the encoding check.
        Throws, with git's stderr, on a non-zero exit.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$WorkingDirectory = (Get-Location).ProviderPath,
        [switch]$AllowFailure
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    foreach ($a in $Arguments) { [void]$psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    $ms = New-Object System.IO.MemoryStream
    $proc.StandardOutput.BaseStream.CopyTo($ms)
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        if ($AllowFailure) { return , [byte[]]@() }
        throw "git $($Arguments -join ' ') failed (exit $($proc.ExitCode)): $($errTask.Result.Trim())"
    }
    , $ms.ToArray()
}

function Get-HookRepoRoot {
    <# .SYNOPSIS Returns the top level of the work tree that contains the current location. #>
    [CmdletBinding()]
    param ()
    $bytes = Invoke-GitRaw -Arguments @('rev-parse', '--show-toplevel')
    # Git appends one line terminator: CRLF on Windows, LF elsewhere. Strip only that terminator,
    # and on Unix only LF, so a path that ends in a carriage return survives.
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($env:OS -eq 'Windows_NT') { $text -replace '\r?\n\z', '' } else { $text -replace '\n\z', '' }
}

function Get-StagedPowerShellFile {
    <#
    .SYNOPSIS
        Returns the repo-relative paths of staged (added, copied, modified, renamed) .ps1, .psm1
        and .psd1 files that are regular files in the index.
    #>
    [CmdletBinding()]
    param ()
    # Regular files only: a submodule (160000) cannot be read as a blob and a symlink (120000)
    # holds its link target, not script text. A symlink replaced by a regular file is 100644 here.
    $changes = @(Get-StagedChange)
    @($changes | Where-Object { $_.Mode -in '100644', '100755' -and $_.Path -match '\.(ps1|psm1|psd1)$' } | ForEach-Object { $_.Path })
}

function Get-StagedBlobBytes {
    <# .SYNOPSIS Returns the staged (index) bytes of a repo-relative path. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    Invoke-GitRaw -Arguments @('cat-file', 'blob', ":$Path")
}

function Get-PinnedScriptAnalyzerVersion {
    <#
    .SYNOPSIS
        Reads the pinned PSScriptAnalyzer version from the default of the ScriptAnalyzerVersion
        parameter in Tests/Install-TestDependencies.ps1, so the pin lives in one place. The
        staged copy is read, so the pin matches the commit being checked.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $path = 'Tests/Install-TestDependencies.ps1'
    $text = Get-StagedConfigText -RepoRoot $RepoRoot -Path $path
    if ($null -eq $text) { throw "Cannot read the pinned ScriptAnalyzerVersion: $path is missing." }
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    $param = $ast.ParamBlock.Parameters |
        Where-Object { $_.Name.VariablePath.UserPath -eq 'ScriptAnalyzerVersion' }
    $default = if ($param) { $param.DefaultValue }
    if (-not $default -or -not ($default -is [System.Management.Automation.Language.StringConstantExpressionAst])) {
        throw "Cannot read the pinned ScriptAnalyzerVersion default from $path"
    }
    [version]$default.Value
}

function Import-PinnedScriptAnalyzer {
    <#
    .SYNOPSIS
        Imports exactly the pinned PSScriptAnalyzer. Fails loudly when it is missing: a hook
        never touches the network.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $version = Get-PinnedScriptAnalyzerVersion -RepoRoot $RepoRoot
    $available = Get-Module -ListAvailable -Name PSScriptAnalyzer | Where-Object Version -EQ $version
    if (-not $available) {
        throw "PSScriptAnalyzer $version is not installed. Run ./Tests/Install-TestDependencies.ps1 once (needs network), then retry."
    }
    Get-Module -Name PSScriptAnalyzer | Where-Object Version -NE $version | Remove-Module -Force
    Import-Module -Name PSScriptAnalyzer -RequiredVersion $version -Global -ErrorAction Stop
}

function Get-HookFormatterSettings {
    <#
    .SYNOPSIS
        Returns the Invoke-Formatter settings: SettingsPath (the staged PSScriptAnalyzerSettings.psd1
        from Export-StagedSettingsFile; issue #44 owns that file) when given, otherwise an inline table
        of the four layout rules.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot, [string]$SettingsPath)
    if ($SettingsPath) { return $SettingsPath }
    @{
        IncludeRules = @('PSPlaceOpenBrace', 'PSPlaceCloseBrace', 'PSUseConsistentWhitespace', 'PSUseConsistentIndentation')
        Rules = @{
            PSPlaceOpenBrace = @{ Enable = $true; OnSameLine = $true; NewLineAfter = $true; IgnoreOneLineBlock = $true }
            PSPlaceCloseBrace = @{ Enable = $true; NewLineAfter = $true; IgnoreOneLineBlock = $true; NoEmptyLineBefore = $false }
            PSUseConsistentWhitespace = @{ Enable = $true; CheckInnerBrace = $true; CheckOpenBrace = $true; CheckOpenParen = $true; CheckOperator = $true; CheckPipe = $true; CheckSeparator = $true }
            PSUseConsistentIndentation = @{ Enable = $true; IndentationSize = 4; Kind = 'space'; PipelineIndentation = 'IncreaseIndentationForFirstPipeline' }
        }
    }
}

function ConvertFrom-HookBytes {
    <# .SYNOPSIS Decodes UTF-8 bytes to text, dropping a leading byte order mark. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
    $text = (New-Object System.Text.UTF8Encoding -ArgumentList $false).GetString($Bytes)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text.Substring(1) } else { $text }
}

function Get-HookEncodingProblem {
    <#
    .SYNOPSIS
        Returns why staged PowerShell bytes break the repo's encoding rule, or nothing if they pass.

    .DESCRIPTION
        A copy of Get-PowerShellEncodingProblem in Tests/TestHelpers.psm1 (the rule from issue
        #34: no UTF-16, valid UTF-8 only, no control character other than tab, LF, FF and CR, and
        a byte order mark whenever the text is not pure ASCII). The hook keeps its own copy so it
        never loads test code from the working tree, which may differ from the commit being
        checked. Tests/GitHooks.Tests.ps1 asserts that the two agree, so change both together.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { return 'UTF-16LE byte order mark' }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) { return 'UTF-16BE byte order mark' }
    # Strict decoder: throws on invalid UTF-8 instead of substituting U+FFFD.
    $strictUtf8 = New-Object System.Text.UTF8Encoding -ArgumentList $false, $true
    try { $text = $strictUtf8.GetString($Bytes) } catch [System.Text.DecoderFallbackException] { return 'not valid UTF-8 (UTF-16 without a byte order mark?)' }
    # Bytes below 0x20, DEL and the C1 controls (U+0080 to U+009F); see the helper for details.
    if ($text -match '[\x00-\x08\x0B\x0E-\x1F\x7F-\x9F]') {
        return 'control character other than tab, LF, FF or CR (UTF-16 without a byte order mark?)'
    }
    # GetString keeps a leading BOM as U+FEFF; it is the marker, not content.
    $hasBom = $Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF
    $body = if ($hasBom) { $text.Substring(1) } else { $text }
    if (-not $hasBom -and $body -match '[^\x00-\x7F]') {
        return 'non-ASCII UTF-8 text without a byte order mark (Windows PowerShell 5.1 misreads it)'
    }
}

function Get-StagedChange {
    <#
    .SYNOPSIS
        Returns one object (Path, Mode, Sha) per staged added, copied, modified, renamed or type-changed file,
        with each path listed on its own (no rename pairing).
    #>
    [CmdletBinding()]
    param ()
    $bytes = Invoke-GitRaw -Arguments @('diff', '--cached', '--raw', '--no-abbrev', '--no-renames', '--diff-filter=ACMRT', '-z')
    $parts = [System.Text.Encoding]::UTF8.GetString($bytes) -split "`0"
    for ($i = 0; $i + 1 -lt $parts.Count; $i += 2) {
        if (-not $parts[$i]) { break }
        $meta = $parts[$i].TrimStart(':') -split ' '
        [pscustomobject]@{ Path = $parts[$i + 1]; Mode = $meta[1]; Sha = $meta[3] }
    }
}

function Get-BlobBytesBySha {
    <# .SYNOPSIS Returns the bytes of a git object by id, so a file name is never parsed as a revision. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Sha)
    Invoke-GitRaw -Arguments @('cat-file', 'blob', $Sha)
}

function Get-IndexEntry {
    <#
    .SYNOPSIS
        Returns Path, Mode and Sha for the index entry of a path, or $null when the path is not
        in the index. A real git failure throws; only "not in the index" is an empty answer.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    $bytes = Invoke-GitRaw -Arguments @('--literal-pathspecs', 'ls-files', '--stage', '-z', '--', $Path)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    $m = [regex]::Match($text, '^(\d+) ([0-9a-f]+) \d\t')
    if ($m.Success) {
        [pscustomobject]@{ Path = $Path; Mode = $m.Groups[1].Value; Sha = $m.Groups[2].Value }
    }
}

function Get-IndexEntrySha {
    <#
    .SYNOPSIS
        Returns the blob id the index holds for a path, or $null when the path is not in the
        index. A real git failure throws; only "not in the index" is an empty answer.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    $entry = Get-IndexEntry -Path $Path
    if ($entry) { $entry.Sha }
}

function Get-RegularIndexEntry {
    <#
    .SYNOPSIS
        Returns the index entry for a path, and throws when that entry is not a regular file.

    .DESCRIPTION
        A configuration path must be a regular file in the index: a symbolic link (120000) stores
        its link target and a submodule (160000) is not a blob, so reading either as configuration
        would check something other than the staged tree. Only 100644 and 100755 are regular.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    $entry = Get-IndexEntry -Path $Path
    if ($entry -and $entry.Mode -notin '100644', '100755') {
        $description = switch ($entry.Mode) {
            '120000' { 'a symbolic link' }
            '160000' { 'a submodule (git link)' }
            default { "mode $($entry.Mode)" }
        }
        throw "Cannot read configuration '$Path' from the index: the entry is $description, not a regular file. Stage a regular file instead of a symbolic link or submodule."
    }
    $entry
}

function Test-PathInHead {
    # True when HEAD tracks the path. False for a repository with no commit yet.
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    $head = [System.Text.Encoding]::UTF8.GetString((Invoke-GitRaw -Arguments @('rev-parse', '--quiet', '--verify', 'HEAD^{commit}') -AllowFailure)).Trim()
    if (-not $head) { return $false }
    $bytes = Invoke-GitRaw -Arguments @('--literal-pathspecs', 'ls-tree', '-z', 'HEAD', '--', $Path)
    $bytes.Length -gt 0
}

function Get-StagedConfigText {
    <#
    .SYNOPSIS
        Returns the staged text of a repo-relative configuration file. The hook checks the
        commit being made, so a tracked file is read from the index, never from unstaged edits.
        A file staged for deletion (in HEAD, not in the index) is $null. Only a file in neither
        HEAD nor the index (untracked) is read from the working tree under RepoRoot.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Path)
    $entry = Get-RegularIndexEntry -Path $Path
    if ($entry) { return ConvertFrom-HookBytes -Bytes (Get-BlobBytesBySha -Sha $entry.Sha) }
    # Tracked in HEAD but not in the index: the commit deletes it, so it does not exist.
    if (Test-PathInHead -Path $Path) { return $null }
    $file = Join-Path $RepoRoot $Path
    if (Test-Path -LiteralPath $file -PathType Leaf) { return ConvertFrom-HookBytes -Bytes ([System.IO.File]::ReadAllBytes($file)) }
    $null
}

function Export-StagedSettingsFile {
    <#
    .SYNOPSIS
        Writes the staged PSScriptAnalyzerSettings.psd1 (see Get-StagedConfigText) to a new
        temporary .psd1 and returns its path, or $null when there is none. The caller deletes it.
        A path, not a table: PSScriptAnalyzer 1.23 rejects some settings files passed as a table.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $text = Get-StagedConfigText -RepoRoot $RepoRoot -Path 'PSScriptAnalyzerSettings.psd1'
    if ($null -eq $text) { return $null }
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) ('tanium-hook-' + [guid]::NewGuid().ToString('N') + '.psd1')
    [System.IO.File]::WriteAllText($temp, $text, (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    $temp
}

function Get-LintPin {
    <# .SYNOPSIS Returns the pinned version of a tool from the staged .lint-tools.toml, or $null. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Tool)
    $text = Get-StagedConfigText -RepoRoot $RepoRoot -Path '.lint-tools.toml'
    if ($null -eq $text) { return $null }
    $m = [regex]::Match($text, '(?m)^\s*' + [regex]::Escape($Tool) + '\s*=\s*"([^"]+)"')
    if ($m.Success) { $m.Groups[1].Value }
}

function Resolve-HookPath {
    # Returns the absolute provider path of an existing file (or folder), relative to the current
    # location, or $null. -LiteralPath, so a name with wildcard characters is taken as written.
    [CmdletBinding()]
    param ([string]$Path, [switch]$Leaf)
    $type = if ($Leaf) { 'Leaf' } else { 'Container' }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType $type)) { return $null }
    (Resolve-Path -LiteralPath $Path).ProviderPath
}

function Test-HookPathReparsePoint {
    <#
    .SYNOPSIS
        Returns $true when Path, or any directory between Root (exclusive) and Path, is a
        reparse point (a symbolic link, junction or other reparse point).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Path)
    $rootFull = [System.IO.Path]::GetFullPath($Root)
    $trimChars = [System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar
    $trimmedRoot = $rootFull.TrimEnd($trimChars)
    if ($trimmedRoot) { $rootFull = $trimmedRoot }
    $pathFull = [System.IO.Path]::GetFullPath($Path)
    $relative = [System.IO.Path]::GetRelativePath($rootFull, $pathFull)
    if ($relative -eq '..' -or $relative.StartsWith('..' + [System.IO.Path]::DirectorySeparatorChar) -or
        $relative.StartsWith('..' + [System.IO.Path]::AltDirectorySeparatorChar) -or [System.IO.Path]::IsPathRooted($relative)) {
        throw "Test-HookPathReparsePoint: '$Path' is not under '$Root'."
    }
    $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $segments = @($relative.Split($separators, [System.StringSplitOptions]::RemoveEmptyEntries) | Where-Object { $_ -ne '.' })
    $current = $rootFull
    foreach ($segment in $segments) {
        $current = [System.IO.Path]::Combine($current, $segment)
        # A missing component cannot be a reparse point; let the caller handle its absence.
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) { return $false }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
    }
    $false
}

function Get-HookFileLinkCount {
    <#
    .SYNOPSIS
        Returns the number of hard links to a file, or $null when the platform cannot report it.

    .DESCRIPTION
        A FileInfo in PowerShell 7 has no link count, so Windows asks GetFileInformationByHandle
        for NumberOfLinks, either on a handle the caller already opened (the race-free form used
        by pre-commit -Fix) or on one opened here. macOS and Linux answer through stat(1) in the
        platform's dialect. The pre-commit -Fix in-place rewrite refuses when the count is not
        exactly 1, so an unreadable count blocks there instead of being treated as safe.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param (
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Handle')][Microsoft.Win32.SafeHandles.SafeFileHandle]$Handle
    )
    if ($env:OS -eq 'Windows_NT') {
        if (-not ('TaniumHook.FileLinkInfo' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace TaniumHook
{
    public static class FileLinkInfo
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct ByHandleFileInformation
        {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out ByHandleFileInformation information);

        public static int GetLinkCount(SafeFileHandle handle)
        {
            ByHandleFileInformation information;
            if (!GetFileInformationByHandle(handle, out information))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return checked((int)information.NumberOfLinks);
        }
    }
}
'@
        }
        if ($PSCmdlet.ParameterSetName -eq 'Handle') {
            return [TaniumHook.FileLinkInfo]::GetLinkCount($Handle)
        }
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        try { return [TaniumHook.FileLinkInfo]::GetLinkCount($stream.SafeFileHandle) }
        finally { $stream.Dispose() }
    }
    if ($PSCmdlet.ParameterSetName -eq 'Handle') {
        throw 'Get-HookFileLinkCount: counting links on an open handle is supported on Windows only.'
    }
    # A missing stat is not an error; the caller refuses an unknown link count.
    $stat = Get-Command -Name stat -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $stat) { return $null }
    # GNU stat first (Linux), then the BSD form (macOS); the wrong one exits non-zero.
    $result = Invoke-HookTool -Exe $stat.Source -Arguments @('-c', '%h', '--', $Path) -WorkingDirectory (Get-Location).ProviderPath
    if ($result.Code -ne 0) {
        $result = Invoke-HookTool -Exe $stat.Source -Arguments @('-f', '%l', '--', $Path) -WorkingDirectory (Get-Location).ProviderPath
    }
    $count = 0
    if ($result.Code -eq 0 -and [int]::TryParse($result.Text.Trim(), [ref]$count)) { return $count }
    $null
}

function Find-HookTool {
    <#
    .SYNOPSIS
        Finds a tool: the override variable when set, else the first existing LocalPath (a
        project-local install), else PATH. Returns Path and Bad. A set override that is not a
        file is Bad (a blocking error, never a silent skip).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$EnvVar, [string[]]$LocalPath = @())
    $override = [System.Environment]::GetEnvironmentVariable($EnvVar)
    if ($override) {
        # Resolve now: the tool is started from a temporary folder, where a relative path breaks.
        $abs = Resolve-HookPath -Path $override -Leaf
        if ($abs) { return [pscustomobject]@{ Path = $abs; Bad = $null } }
        return [pscustomobject]@{ Path = $null; Bad = "$EnvVar is set to '$override', which is not a file" }
    }
    # A project-local install (npm ci in Tools/Lint) uses the lockfile and its overrides, so it
    # wins over a global copy on PATH.
    foreach ($candidate in $LocalPath) {
        $abs = Resolve-HookPath -Path $candidate -Leaf
        if ($abs) { return [pscustomobject]@{ Path = $abs; Bad = $null } }
    }
    # Test seam: the hook tests set this so a tool installed on the developer machine is never reached.
    if ($env:TANIUM_HOOK_NO_PATH_LOOKUP) { return [pscustomobject]@{ Path = $null; Bad = $null } }
    # A tool that is not on PATH is reported by the caller as a skip notice, not an error.
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    [pscustomobject]@{ Path = $(if ($cmd) { $cmd.Source }); Bad = $null }
}

function Invoke-HookTool {
    <#
    .SYNOPSIS
        Runs a native tool in a directory; returns Code and the merged, UTF-8 decoded Text. -Env
        sets (or, for a $null value, removes) environment variables for the child only and
        restores them afterwards. A tool that cannot start returns Code -1.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Exe, [string[]]$Arguments = @(), [Parameter(Mandatory)][string]$WorkingDirectory, [System.Collections.IDictionary]$Env = @{})
    $savedPref = $ErrorActionPreference
    $savedEncoding = [Console]::OutputEncoding
    # A case-sensitive store: HTTP_PROXY and http_proxy are two variables on macOS and Linux, and a
    # default hashtable would merge them. On Windows the names are one variable, so the later
    # write simply repeats the same value.
    $savedEnv = New-Object 'System.Collections.Generic.Dictionary[string,string]' -ArgumentList ([System.StringComparer]::Ordinal)
    # One try covers setting the variables and entering the directory, so a failure in either
    # (a variable that cannot be set partway, or a missing directory) still restores everything
    # saved so far. Pop-Location runs only when Push-Location succeeded.
    $pushed = $false
    try {
        foreach ($k in @($Env.Keys)) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k)
            [System.Environment]::SetEnvironmentVariable($k, $Env[$k])
        }
        Push-Location -LiteralPath $WorkingDirectory
        $pushed = $true
        $ErrorActionPreference = 'Continue'
        if ($env:OS -eq 'Windows_NT') { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding -ArgumentList $false }
        try {
            $global:LASTEXITCODE = 0
            $out = & $Exe @Arguments 2>&1 | ForEach-Object { "$_" }
            [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out -join "`n").TrimEnd() }
        }
        catch { [pscustomobject]@{ Code = -1; Text = $_.Exception.Message } }
    }
    finally {
        if ($pushed) { Pop-Location }
        $ErrorActionPreference = $savedPref
        if ($env:OS -eq 'Windows_NT') { [Console]::OutputEncoding = $savedEncoding }
        foreach ($k in @($savedEnv.Keys)) { [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k]) }
    }
}

function Write-HookNotice {
    [CmdletBinding()]
    param ([string]$Message)
    [Console]::Error.WriteLine("pre-commit: $Message")
}

function Get-LintToolPath {
    # Returns Path (or $null to skip) and Blocked. A missing tool skips with a notice; an override
    # that is set but missing, or a tool that will not run, blocks. A version that differs from
    # the pin prints a notice only.
    [CmdletBinding()]
    param ([string]$Tool, [string]$EnvVar, [string]$Hint, [string]$RepoRoot, [string]$Root, [string[]]$LocalPath = @())
    $found = Find-HookTool -Name $Tool -EnvVar $EnvVar -LocalPath $LocalPath
    if ($found.Bad) { Write-HookNotice "$Tool cannot run: $($found.Bad)."; return [pscustomobject]@{ Path = $null; Blocked = $true } }
    if (-not $found.Path) {
        Write-HookNotice "$Tool not found; its check is skipped here (nothing blocks on it). Install: $Hint"
        return [pscustomobject]@{ Path = $null; Blocked = $false }
    }
    $v = Invoke-HookTool -Exe $found.Path -Arguments @('--version') -WorkingDirectory $Root
    if ($v.Code -ne 0) { Write-HookNotice "$Tool cannot run: '$($found.Path)' exited $($v.Code) for --version."; return [pscustomobject]@{ Path = $null; Blocked = $true } }
    $pinned = Get-LintPin -RepoRoot $RepoRoot -Tool $Tool
    $ver = [regex]::Match($v.Text, '\d+\.\d+\.\d+')
    if ($pinned -and $ver.Success -and $ver.Value -ne $pinned) {
        Write-HookNotice "$Tool $($ver.Value) is installed but .lint-tools.toml pins $pinned; results may differ."
    }
    [pscustomobject]@{ Path = $found.Path; Blocked = $false }
}

function Test-LocalProseServer {
    # True only for a loopback http(s) URL. $Value is the effective server (the variable, else the
    # client's own default), so an unset variable is judged too. Sets $Reason on a refusal.
    [CmdletBinding()]
    param ([string]$Value, [ref]$Reason)
    $uri = $null
    if (-not [System.Uri]::TryCreate($Value, [System.UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin 'http', 'https') {
        $Reason.Value = "PROSE_LINT_SERVER ('$Value') is not a valid http(s) URL"
        return $false
    }
    if ($uri.Host -notin 'localhost', '127.0.0.1', '[::1]', '::1') {
        $Reason.Value = "PROSE_LINT_SERVER host '$($uri.Host)' is not a local server, and staged content must not leave this machine"
        return $false
    }
    $true
}

function Invoke-StagedLintCheck {
    <#
    .SYNOPSIS
        Runs typos (all staged text files), markdownlint-cli2 and the prose-tooling grammar check
        (staged Markdown) on the STAGED content, exported to a temporary tree so reported paths
        are the real repository paths. Returns $true when a check blocks the commit.

    .DESCRIPTION
        A missing typos or markdownlint-cli2, or a missing prose-tooling checkout, prints a skip
        notice and does not block; an override variable that names a
        missing file, or a tool that will not run, blocks. Prose-tooling exit 1 blocks, and exit 2
        (the client could not reach or start its LanguageTool server) blocks with the start
        command. The client may start, and on first use pull, the LanguageTool container.
        Content goes only to a local server: the effective server must be loopback, and the
        client runs with proxy variables cleared so a proxy cannot carry it elsewhere.
        Only the root .markdownlint-cli2.jsonc and root .gitignore are exported to the temporary
        tree, so nested Markdown configs and nested ignore files are not applied here.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $items = New-Object System.Collections.Generic.List[object]
    $blocked = $false
    foreach ($change in @(Get-StagedChange)) {
        if ($change.Mode -in '120000', '160000') { continue }
        if ($change.Path -match "[`r`n]") {
            # The typos file list is newline separated, so such a name cannot be passed safely.
            $shown = $change.Path.Replace("`r", '\r').Replace("`n", '\n')
            Write-HookNotice "staged path contains a newline or carriage return and cannot be checked: '$shown'. Rename it."
            $blocked = $true
            continue
        }
        if ($env:OS -ne 'Windows_NT' -and $change.Path.Contains('\')) {
            # On Unix Git treats a backslash as a literal name character, but a filesystem path
            # built from it can map onto the slash path and overwrite its blob during export.
            Write-HookNotice "staged path contains a backslash, which is ambiguous on this platform and cannot be checked: '$($change.Path)'. Rename it."
            $blocked = $true
            continue
        }
        $bytes = Get-BlobBytesBySha -Sha $change.Sha
        # A UTF-16 byte order mark means text full of NUL bytes; test it before the NUL test.
        $utf16 = $bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))
        $head = [Math]::Min($bytes.Length, 8000)
        if (-not $utf16 -and $head -gt 0 -and [System.Array]::IndexOf($bytes, [byte]0, 0, $head) -ge 0) {
            # A known text extension with NUL bytes is an unsupported encoding (for example
            # BOM-less UTF-16), not a binary file to skip silently.
            if ($change.Path -match '\.(md|markdown|mdx|txt|toml|json|jsonc|ya?ml|xml|ps1|psm1|psd1|ps1xml|sh|py|js|ts|css|html?|gitignore|editorconfig)$') {
                Write-HookNotice "staged file '$($change.Path)' has a known text extension but looks binary (NUL bytes), an unsupported encoding. Save it as UTF-8."
                $blocked = $true
            }
            continue
        }
        $items.Add([pscustomobject]@{ Path = $change.Path; Bytes = $bytes })
    }
    if ($items.Count -eq 0) { return $blocked }
    $markdown = @($items | Where-Object { $_.Path -match '\.md$' } | ForEach-Object { $_.Path })

    $tree = Join-Path ([System.IO.Path]::GetTempPath()) ('tanium-hook-' + [guid]::NewGuid().ToString('N'))
    try {
        [void](New-Item -ItemType Directory -Path $tree)
        if ($env:OS -ne 'Windows_NT') {
            # Other local accounts must not be able to read the exported staged content. On
            # Windows the per-user temp directory ACL already restricts access.
            $unixModeType = 'System.IO.UnixFileMode' -as [type]
            if ($unixModeType) {
                $mode = [System.Enum]::Parse($unixModeType, 'UserRead, UserWrite, UserExecute')
                [System.IO.File]::SetUnixFileMode($tree, $mode)
            }
            else {
                & chmod '700' $tree
                if ($LASTEXITCODE -ne 0) { throw "chmod 700 failed on $tree" }
            }
        }
        foreach ($item in $items) {
            $dest = Join-Path $tree $item.Path
            [void](New-Item -ItemType Directory -Path (Split-Path -Path $dest -Parent) -Force)
            [System.IO.File]::WriteAllBytes($dest, $item.Bytes)
        }
        # Configs come from the index when tracked there, else from the working tree. A staged
        # file of the same name was already written above and wins.
        foreach ($name in '.typos.toml', '.markdownlint-cli2.jsonc', '.gitignore') {
            $dest = Join-Path $tree $name
            if (Test-Path -LiteralPath $dest) { continue }
            $entry = Get-RegularIndexEntry -Path $name
            if ($entry) { [System.IO.File]::WriteAllBytes($dest, (Get-BlobBytesBySha -Sha $entry.Sha)) }
            elseif (-not (Test-PathInHead -Path $name)) {
                # Never tracked: the working copy is the best available. Deleted in the index
                # (tracked in HEAD): the staged state has no such file, so leave it out.
                if (Test-Path -LiteralPath (Join-Path $RepoRoot $name)) { Copy-Item -LiteralPath (Join-Path $RepoRoot $name) -Destination $dest }
            }
        }

        $typos = Get-LintToolPath -Tool 'typos' -EnvVar 'TYPOS_BIN' -Hint 'https://github.com/crate-ci/typos' -RepoRoot $RepoRoot -Root $tree
        if ($typos.Blocked) { $blocked = $true }
        elseif ($typos.Path) {
            $list = Join-Path ([System.IO.Path]::GetTempPath()) ('tanium-hook-' + [guid]::NewGuid().ToString('N') + '.txt')
            try {
                # './' prefix: a root file named '-' would otherwise be typos' stdin sentinel.
                [System.IO.File]::WriteAllText($list, (($items | ForEach-Object { './' + $_.Path }) -join "`n") + "`n", (New-Object System.Text.UTF8Encoding -ArgumentList $false))
                # With no .typos.toml in the staged state, run with the defaults and ignore any
                # configuration file a parent of the temporary folder might hold.
                $configArgs = @(if (Test-Path -LiteralPath (Join-Path $tree '.typos.toml')) { '--config'; '.typos.toml' } else { '--isolated' })
                $r = Invoke-HookTool -Exe $typos.Path -Arguments ($configArgs + @('--force-exclude', '--format', 'brief', '--file-list', $list)) -WorkingDirectory $tree
            }
            # Best-effort cleanup of the temporary list file; a leftover temp file must not fail the hook.
            finally { Remove-Item -LiteralPath $list -Force -ErrorAction SilentlyContinue }
            if ($r.Code -ne 0) {
                Write-HookNotice 'typos found spelling problems in staged files:'
                # Report the repository path, not the './' prefix used in the file list.
                $typosText = ($r.Text -split "`n" | ForEach-Object { $_ -replace '^\./', '' }) -join "`n"
                [Console]::Error.WriteLine($typosText)
                $blocked = $true
            }
        }

        if ($markdown.Count -gt 0) {
            # The lockfile install in Tools/Lint carries the katex security override; a global
            # npm install would not, so the hint points there.
            $mdlBin = Join-Path $RepoRoot 'Tools/Lint/node_modules/.bin'
            $mdlLocal = @(if ($env:OS -eq 'Windows_NT') { Join-Path $mdlBin 'markdownlint-cli2.cmd' } else { Join-Path $mdlBin 'markdownlint-cli2' })
            $mdl = Get-LintToolPath -Tool 'markdownlint-cli2' -EnvVar 'MARKDOWNLINT_CLI2_BIN' -Hint 'npm ci --prefix Tools/Lint --ignore-scripts (needs Node.js 22 or later; installs the locked version)' -RepoRoot $RepoRoot -Root $tree -LocalPath $mdlLocal
            if ($mdl.Blocked) { $blocked = $true }
            elseif ($mdl.Path) {
                # The tree holds only staged files, so the glob lints exactly the staged Markdown
                # and no file name reaches a command line (a .cmd shim on Windows). The glob matches the
                # extension in any case, as the staged-file selection above does.
                $r = Invoke-HookTool -Exe $mdl.Path -Arguments @('**/*.[mM][dD]') -WorkingDirectory $tree
                if ($r.Code -ne 0) { Write-HookNotice 'markdownlint-cli2 found structure problems in staged Markdown:'; [Console]::Error.WriteLine($r.Text); $blocked = $true }
            }

            # An override that is set but wrong is an error; only the unset default can skip.
            $explicitDir = [bool]$env:PROSE_TOOLING_DIR
            $proseDir = if ($explicitDir) { $(if (Resolve-HookPath -Path $env:PROSE_TOOLING_DIR) { Resolve-HookPath -Path $env:PROSE_TOOLING_DIR } else { $env:PROSE_TOOLING_DIR }) }
            elseif ($env:TANIUM_HOOK_NO_PATH_LOOKUP) { Join-Path ([System.IO.Path]::GetTempPath()) 'tanium-hook-no-prose-tooling' }  # test seam: never the real checkout
            else { Join-Path $HOME 'Developer/prose-tooling' }
            $client = Join-Path $proseDir 'bin/prose_check.py'
            $python = $env:PROSE_TOOLING_PYTHON
            $explicitPython = [bool]$python
            if ($explicitPython) { $absPython = Resolve-HookPath -Path $python -Leaf; if ($absPython) { $python = $absPython } }
            if (-not $python) { $python = '.venv/Scripts/python.exe', '.venv/bin/python' | ForEach-Object { Join-Path $proseDir $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1 }
            $server = if ($env:PROSE_LINT_SERVER) { $env:PROSE_LINT_SERVER } else { 'http://localhost:8081' }
            $reason = ''
            $haveClient = Test-Path -LiteralPath $client -PathType Leaf
            if ($explicitPython -and -not (Test-Path -LiteralPath $python -PathType Leaf)) {
                Write-HookNotice "grammar check cannot run: PROSE_TOOLING_PYTHON is set to '$python', which is not a file."
                $blocked = $true
            }
            elseif ($explicitDir -and -not $haveClient) {
                Write-HookNotice "grammar check cannot run: PROSE_TOOLING_DIR is set to '$proseDir', which has no bin/prose_check.py."
                $blocked = $true
            }
            elseif ($explicitDir -and -not $python) {
                Write-HookNotice "grammar check cannot run: PROSE_TOOLING_DIR is set to '$proseDir', which has no .venv Python (set PROSE_TOOLING_PYTHON or create the venv)."
                $blocked = $true
            }
            elseif (-not ($haveClient -and $python)) {
                Write-HookNotice "prose-tooling not found at $proseDir (needs bin/prose_check.py and its .venv); grammar check skipped. Set PROSE_TOOLING_DIR to use another checkout."
            }
            elseif (-not (Test-LocalProseServer -Value $server -Reason ([ref]$reason))) {
                Write-HookNotice "grammar check refused: $reason."
                $blocked = $true
            }
            else {
                # urllib honours proxy variables, so clear them for the client only and exempt loopback.
                # Environment names are case-sensitive on macOS and Linux and not on Windows, where
                # the lowercase forms are the same variables, so the table is keyed once per name.
                $proxyEnv = @{ NO_PROXY = 'localhost,127.0.0.1,::1' }
                foreach ($k in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY') { $proxyEnv[$k] = $null }
                if ($env:OS -ne 'Windows_NT') {
                    $proxyEnv = New-Object System.Collections.Specialized.OrderedDictionary
                    foreach ($k in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy') { $proxyEnv.Add($k, $null) }
                    $proxyEnv.Add('NO_PROXY', 'localhost,127.0.0.1,::1')
                    $proxyEnv.Add('no_proxy', 'localhost,127.0.0.1,::1')
                }
                $r = Invoke-HookTool -Exe $python -Arguments (@($client, '--lang', 'en-US', '--server', $server, '--') + $markdown) -WorkingDirectory $tree -Env $proxyEnv
                switch ($r.Code) {
                    0 { if ($r.Text) { [Console]::Error.WriteLine($r.Text) } }
                    2 {
                        Write-HookNotice "prose-lint: the LanguageTool server could not be reached or started. Start it: $(Join-Path $proseDir 'bin/prose-lint-server.sh') start"
                        $blocked = $true
                    }
                    default {
                        if ($r.Text) { [Console]::Error.WriteLine($r.Text) }
                        Write-HookNotice "prose-lint blocked the commit (exit $($r.Code))."
                        $blocked = $true
                    }
                }
            }
        }
        $blocked
    }
    # Best-effort cleanup of the temporary tree; a leftover temp directory must not fail the hook.
    finally { Remove-Item -LiteralPath $tree -Recurse -Force -ErrorAction SilentlyContinue }
}

Export-ModuleMember -Function Get-HookBypassText, Invoke-GitRaw, Get-HookRepoRoot, Get-StagedPowerShellFile,
Get-StagedBlobBytes, Get-PinnedScriptAnalyzerVersion, Import-PinnedScriptAnalyzer,
Get-HookFormatterSettings, Get-StagedConfigText, Export-StagedSettingsFile, ConvertFrom-HookBytes, Get-HookEncodingProblem, Get-StagedChange, Get-LintPin, Find-HookTool,
Invoke-HookTool, Invoke-StagedLintCheck, Get-BlobBytesBySha, Get-IndexEntry, Get-IndexEntrySha, Get-RegularIndexEntry, Test-PathInHead, Resolve-HookPath,
Test-HookPathReparsePoint, Get-HookFileLinkCount, Get-LintToolPath, Test-LocalProseServer
