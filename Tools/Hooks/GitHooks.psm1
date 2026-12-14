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
    [System.Text.Encoding]::UTF8.GetString($bytes).Trim()
}

function Get-StagedPowerShellFile {
    <#
    .SYNOPSIS
        Returns the repo-relative paths of staged (added, copied, modified, renamed) .ps1, .psm1
        and .psd1 files.
    #>
    [CmdletBinding()]
    param ()
    $bytes = Invoke-GitRaw -Arguments @('diff', '--cached', '--name-only', '--diff-filter=ACMRT', '-z')
    $names = [System.Text.Encoding]::UTF8.GetString($bytes) -split "`0" | Where-Object { $_ }
    @($names | Where-Object { $_ -match '\.(ps1|psm1|psd1)$' })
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
        parameter in Tests/Install-TestDependencies.ps1, so the pin lives in one place.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $path = Join-Path $RepoRoot 'Tests/Install-TestDependencies.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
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
        Returns the Invoke-Formatter settings: the repo PSScriptAnalyzerSettings.psd1 path when
        it exists (issue #44 owns it), otherwise an inline table of the four layout rules.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot)
    $file = Join-Path $RepoRoot 'PSScriptAnalyzerSettings.psd1'
    if (Test-Path -LiteralPath $file) { return $file }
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

function Get-IndexEntrySha {
    <#
    .SYNOPSIS
        Returns the blob id the index holds for a path, or $null when the path is not in the
        index. A real git failure throws; only "not in the index" is an empty answer.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    $bytes = Invoke-GitRaw -Arguments @('--literal-pathspecs', 'ls-files', '--stage', '-z', '--', $Path)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    $m = [regex]::Match($text, '^\d+ ([0-9a-f]+) \d\t')
    if ($m.Success) { $m.Groups[1].Value }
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

function Get-LintPin {
    <# .SYNOPSIS Returns the pinned version of a tool from .lint-tools.toml, or $null. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Tool)
    $file = Join-Path $RepoRoot '.lint-tools.toml'
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    $m = [regex]::Match([System.IO.File]::ReadAllText($file), '(?m)^\s*' + [regex]::Escape($Tool) + '\s*=\s*"([^"]+)"')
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

function Find-HookTool {
    <#
    .SYNOPSIS
        Finds a tool: the override variable when set, else PATH. Returns Path and Bad. A set
        override that is not a file is Bad (a blocking error, never a silent skip).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$EnvVar)
    $override = [System.Environment]::GetEnvironmentVariable($EnvVar)
    if ($override) {
        # Resolve now: the tool is started from a temporary folder, where a relative path breaks.
        $abs = Resolve-HookPath -Path $override -Leaf
        if ($abs) { return [pscustomobject]@{ Path = $abs; Bad = $null } }
        return [pscustomobject]@{ Path = $null; Bad = "$EnvVar is set to '$override', which is not a file" }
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
    try {
        foreach ($k in @($Env.Keys)) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k)
            [System.Environment]::SetEnvironmentVariable($k, $Env[$k])
        }
    }
    catch {
        # Setting one failed partway: put back everything saved so far, then report it.
        foreach ($k in @($savedEnv.Keys)) { [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k]) }
        throw
    }
    Push-Location -LiteralPath $WorkingDirectory
    try {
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
        Pop-Location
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
    param ([string]$Tool, [string]$EnvVar, [string]$Hint, [string]$RepoRoot, [string]$Root)
    $found = Find-HookTool -Name $Tool -EnvVar $EnvVar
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
        $bytes = Get-BlobBytesBySha -Sha $change.Sha
        # A UTF-16 byte order mark means text full of NUL bytes; test it before the NUL test.
        $utf16 = $bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))
        $head = [Math]::Min($bytes.Length, 8000)
        if (-not $utf16 -and $head -gt 0 -and [System.Array]::IndexOf($bytes, [byte]0, 0, $head) -ge 0) { continue }
        $items.Add([pscustomobject]@{ Path = $change.Path; Bytes = $bytes })
    }
    if ($items.Count -eq 0) { return $blocked }
    $markdown = @($items | Where-Object { $_.Path -match '\.md$' } | ForEach-Object { $_.Path })

    $tree = Join-Path ([System.IO.Path]::GetTempPath()) ('tanium-hook-' + [guid]::NewGuid().ToString('N'))
    try {
        [void](New-Item -ItemType Directory -Path $tree)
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
            $sha = Get-IndexEntrySha -Path $name
            if ($sha) { [System.IO.File]::WriteAllBytes($dest, (Get-BlobBytesBySha -Sha $sha)) }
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
                [System.IO.File]::WriteAllText($list, (($items | ForEach-Object { $_.Path }) -join "`n") + "`n", (New-Object System.Text.UTF8Encoding -ArgumentList $false))
                # With no .typos.toml in the staged state, run with the defaults and ignore any
                # configuration file a parent of the temporary folder might hold.
                $configArgs = @(if (Test-Path -LiteralPath (Join-Path $tree '.typos.toml')) { '--config'; '.typos.toml' } else { '--isolated' })
                $r = Invoke-HookTool -Exe $typos.Path -Arguments ($configArgs + @('--force-exclude', '--format', 'brief', '--file-list', $list)) -WorkingDirectory $tree
            }
            # Best-effort cleanup of the temporary list file; a leftover temp file must not fail the hook.
            finally { Remove-Item -LiteralPath $list -Force -ErrorAction SilentlyContinue }
            if ($r.Code -ne 0) { Write-HookNotice 'typos found spelling problems in staged files:'; [Console]::Error.WriteLine($r.Text); $blocked = $true }
        }

        if ($markdown.Count -gt 0) {
            $mdl = Get-LintToolPath -Tool 'markdownlint-cli2' -EnvVar 'MARKDOWNLINT_CLI2_BIN' -Hint 'npm install --global markdownlint-cli2' -RepoRoot $RepoRoot -Root $tree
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
Get-HookFormatterSettings, ConvertFrom-HookBytes, Get-StagedChange, Get-LintPin, Find-HookTool,
Invoke-HookTool, Invoke-StagedLintCheck, Get-BlobBytesBySha, Get-IndexEntrySha, Test-PathInHead, Resolve-HookPath, Get-LintToolPath, Test-LocalProseServer
