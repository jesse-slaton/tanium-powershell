#Requires -Version 5.1
<#
.SYNOPSIS
    Shared helpers for the Pester suite. None of them executes a script under test.

.DESCRIPTION
    Scripts under Admin/, Packages/, Sensors/, Deploy-Packages/ and Modules/ change the
    machine that runs them, so a test must never dot-source or invoke a script's top-level
    code. These helpers only read script text: they find a script by name and check it with
    the PowerShell parser, which reads the text and runs none of it, or they build a script
    block from a script's top-level function definitions (Get-ScriptFunctionDefinition).
    Dot-sourcing that block defines the functions but runs no top-level statement, no
    parameter default and no script body, so no endpoint state is changed. The
    Register-CommandStub and Remove-CommandStub helpers define and remove test stubs for
    commands that do not exist on the host; they never touch a script under test. Requires
    Pester 5.
#>

Set-StrictMode -Version 3.0

$script:RepoRoot = Split-Path -Parent $PSScriptRoot

function Get-RepoRoot {
    <#
    .SYNOPSIS
        Returns the repository root folder.
    #>
    $script:RepoRoot
}

function Resolve-StubTarget {
    <#
    .SYNOPSIS
        Finds the one script with an exact file name anywhere in the repository, without running it.

    .DESCRIPTION
        Matches the file name exactly and case-sensitively. Files under a Tests folder, under
        .git, and any *.Tests.ps1 file are never candidates. There is no fallback, no suffix
        stripping and no guessing at renames.

        Returns an object with Status (Found, NotFound, Ambiguous or Error; Error means part of the
        tree could not be read, so the result cannot be trusted), Name, Path (the full path
        when Found, otherwise $null), Matches (repo-relative paths of every match) and Message
        (a sentence fit for a test failure).

    .PARAMETER Name
        Script file name with extension, such as Get-TaniumClient-Package.ps1.

    .PARAMETER Root
        Folder to search. Defaults to the repository root; tests pass a TestDrive folder.

    .EXAMPLE
        $target = Resolve-StubTarget -Name 'Get-TaniumClient-Package.ps1'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$Root = $script:RepoRoot
    )

    $rootPath = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath.TrimEnd('\', '/')

    # -Force so hidden and dot-prefixed items are seen on every platform (Unix skips them
    # otherwise); the Tests and .git segment exclusions below are then the only filter.
    # Enumeration errors are collected, never swallowed: an unreadable folder could hide a
    # second copy of the target, so it must not be reported as Found.
    $enumErrors = $null
    $files = @(Get-ChildItem -LiteralPath $rootPath -Recurse -File -Force -ErrorAction SilentlyContinue -ErrorVariable enumErrors |
            Where-Object { $_.Name -ceq $Name -and $_.Name -notlike '*.Tests.ps1' })

    $unreadable = @(foreach ($err in @($enumErrors)) {
            $errPath = if ($err.TargetObject -is [string]) { $err.TargetObject } else { [string]$err.Exception.Message }
            $errRelative = if ($errPath.StartsWith($rootPath)) { $errPath.Substring($rootPath.Length).TrimStart('\', '/') } else { $errPath }
            $errSegments = @($errRelative -split '[\\/]')
            if ($errSegments -contains 'Tests' -or $errSegments -contains '.git') { continue }
            $errPath
        })

    $found = @(foreach ($file in $files) {
            $relative = $file.FullName.Substring($rootPath.Length).TrimStart('\', '/')
            $folders = @($relative -split '[\\/]' | Select-Object -SkipLast 1)
            if ($folders -contains 'Tests' -or $folders -contains '.git') { continue }
            [pscustomobject]@{ Relative = ($relative -replace '\\', '/'); Full = $file.FullName }
        })

    $status = 'Found'
    $path = $null
    $message = "Script '$Name' found."
    if ($unreadable.Count -gt 0) {
        $status = 'Error'
        $message = "Script '$Name' could not be resolved reliably; these paths could not be read: $($unreadable -join ', ')."
    }
    elseif ($found.Count -eq 0) {
        $status = 'NotFound'
        $message = "Script '$Name' was not found in the repository (looked for an exact, case-sensitive file name outside Tests/). Rename the stub or remove it."
    }
    elseif ($found.Count -gt 1) {
        $status = 'Ambiguous'
        $message = "Script '$Name' is ambiguous; it matches: $(($found | ForEach-Object { $_.Relative }) -join ', ')."
    }
    else {
        $path = $found[0].Full
    }

    [pscustomobject]@{
        Status  = $status
        Name    = $Name
        Path    = $path
        Matches = @($found | ForEach-Object { $_.Relative })
        Message = $message
    }
}

function Get-ScriptParseResult {
    <#
    .SYNOPSIS
        Parses a script file with the PowerShell parser and reports syntax errors. Never runs the script.

    .DESCRIPTION
        Uses [System.Management.Automation.Language.Parser]::ParseFile, which reads the text
        only. A syntax error is reported in the result, never thrown.

        Returns an object with Path, ErrorCount and Errors (the parser messages with line numbers).

    .PARAMETER Path
        Path of the .ps1 file to check.

    .EXAMPLE
        (Get-ScriptParseResult -Path $target.Path).ErrorCount | Should -Be 0
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $fullPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($fullPath, [ref]$tokens, [ref]$parseErrors)

    [pscustomobject]@{
        Path       = $fullPath
        ErrorCount = @($parseErrors).Count
        Errors     = @($parseErrors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" })
    }
}

function Get-PowerShellEncodingProblem {
    <#
    .SYNOPSIS
        Returns why a PowerShell file's bytes break the repo's encoding rule, or nothing if they pass.

    .DESCRIPTION
        The rule (issue #34): no UTF-16, valid UTF-8 only, no control character other than tab,
        LF, FF and CR, and a byte order mark (EF BB BF) whenever the text is not pure ASCII,
        because Windows PowerShell 5.1 reads a BOM-less file in the system code page.

        Every check runs on the decoded string with regular expressions rather than a loop over
        the bytes: an interpreted per-byte loop over the whole repo took over 100 s on Windows
        PowerShell 5.1 (powershell-utilities issue #126). A byte above 0x7F in valid UTF-8 always decodes to a
        character above U+007F, so the non-ASCII check on the text matches the byte check exactly.

    .PARAMETER Bytes
        The file's raw bytes.

    .EXAMPLE
        Get-PowerShellEncodingProblem -Bytes ([System.IO.File]::ReadAllBytes($path))
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]]$Bytes
    )
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { return 'UTF-16LE byte order mark' }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) { return 'UTF-16BE byte order mark' }

    # Strict decoder: throws on invalid UTF-8 instead of substituting U+FFFD. New-Object, not
    # ::new(), so this also runs on Windows PowerShell 5.1.
    $strictUtf8 = New-Object System.Text.UTF8Encoding -ArgumentList $false, $true
    try { $text = $strictUtf8.GetString($Bytes) }
    catch [System.Text.DecoderFallbackException] { return 'not valid UTF-8 (UTF-16 without a byte order mark?)' }

    # A byte below 0x20 or equal to 0x7F is never part of a multi-byte UTF-8 sequence, so matching
    # the decoded text finds every such byte. NUL is the usual sign of BOM-less UTF-16. The range
    # \x7F-\x9F adds DEL and the C1 controls (U+0080 to U+009F, bytes C2 80 to C2 9F in UTF-8);
    # .NET regex reads \xNN as the UTF-16 code unit U+00NN on both Windows PowerShell 5.1 and 7.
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

function Get-Utf16ByteOrderMark {
    <#
    .SYNOPSIS
        Returns 'UTF-16LE' or 'UTF-16BE' when the bytes start with that byte order mark, otherwise nothing.

    .DESCRIPTION
        Only the first two bytes matter, so a caller may pass just those (read with a FileStream)
        instead of a whole file. A UTF-8 BOM (EF BB BF), an empty array and a single byte are not
        UTF-16.

    .PARAMETER Bytes
        The file's first bytes (at least two to get a verdict).

    .EXAMPLE
        Get-Utf16ByteOrderMark -Bytes ([byte[]](0xFF, 0xFE))
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]]$Bytes
    )
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { return 'UTF-16LE' }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) { return 'UTF-16BE' }
}

function Resolve-ScriptUnderTest {
    <#
    .SYNOPSIS
        Maps a test file name to the script it covers, searching the repository for a
        matching .ps1 or .psm1 file.

    .DESCRIPTION
        Strips '.Tests.ps1' (or a '.ps1'/'.psm1' extension) from the test file name and finds
        the one tracked script whose file name (without extension) matches. Only .ps1 and
        .psm1 files are candidates, so a sibling Foo.md never makes a match ambiguous. Files
        under a Tests folder, under .git, and any *.Tests.ps1 file are never candidates. It
        never runs the script.

        Returns an object with Status (Found, NotFound, Ambiguous or Error; Error means part
        of the tree could not be read, so the result cannot be trusted), Name (the base
        name), Path (the full path when Found, otherwise $null), Matches (repo-relative paths
        of every match) and Message (a sentence fit for a test failure).

    .PARAMETER Name
        A test file path or name (Foo.Tests.ps1), or a bare script name (Foo).

    .PARAMETER Category
        Repository-relative folder that holds the script, such as 'Sensors' or
        'Packages/System'. Use it when more than one tracked script has the same base name.

    .PARAMETER Root
        Folder to search. Defaults to the repository root; tests pass a TestDrive folder.

    .EXAMPLE
        $target = Resolve-ScriptUnderTest -Name $PSCommandPath

    .EXAMPLE
        $target = Resolve-ScriptUnderTest -Name $PSCommandPath -Category Sensors
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$Category,

        [string]$Root = $script:RepoRoot
    )

    $baseName = [System.IO.Path]::GetFileName($Name) -replace '\.Tests\.ps1$', '' -replace '\.psm?1$', ''
    $rootPath = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath.TrimEnd('\', '/')

    # -Force so hidden and dot-prefixed items are seen on every platform (Unix skips them
    # otherwise); the Tests and .git segment exclusions below are then the only filter.
    # Enumeration errors are collected, never swallowed: an unreadable folder could hide a
    # second copy of the target, so it must not be reported as Found.
    $enumErrors = $null
    $files = @(Get-ChildItem -LiteralPath $rootPath -Recurse -File -Force -ErrorAction SilentlyContinue -ErrorVariable enumErrors |
            Where-Object {
                $_.Name -notlike '*.Tests.ps1' -and
                $_.Extension -in '.ps1', '.psm1' -and
                ([System.IO.Path]::GetFileNameWithoutExtension($_.Name) -ceq $baseName)
            })

    $unreadable = @(foreach ($err in @($enumErrors)) {
            $errPath = if ($err.TargetObject -is [string]) { $err.TargetObject } else { [string]$err.Exception.Message }
            $errRelative = if ($errPath.StartsWith($rootPath)) { $errPath.Substring($rootPath.Length).TrimStart('\', '/') } else { $errPath }
            $errSegments = @($errRelative -split '[\\/]')
            if ($errSegments -contains 'Tests' -or $errSegments -contains '.git') { continue }
            $errPath
        })

    $found = @(foreach ($file in $files) {
            $relative = $file.FullName.Substring($rootPath.Length).TrimStart('\', '/')
            $folders = @($relative -split '[\\/]' | Select-Object -SkipLast 1)
            if ($folders -contains 'Tests' -or $folders -contains '.git') { continue }
            [pscustomobject]@{ Relative = ($relative -replace '\\', '/'); Full = $file.FullName }
        })

    if ($Category) {
        $folder = $Category.Trim('/', '\') -replace '\\', '/'
        $found = @($found | Where-Object { $_.Relative -like "$folder/*" })
    }

    $status = 'Found'
    $path = $null
    $message = "Script '$baseName' found."
    if ($unreadable.Count -gt 0) {
        $status = 'Error'
        $message = "Script '$baseName' could not be resolved reliably; these paths could not be read: $($unreadable -join ', ')."
    }
    elseif ($found.Count -eq 0) {
        $status = 'NotFound'
        $message = "Script '$baseName' was not found in the repository (looked for a .ps1 or .psm1 file outside Tests/). Rename the script or the test."
    }
    elseif ($found.Count -gt 1) {
        $status = 'Ambiguous'
        $message = "Script '$baseName' is ambiguous; it matches: $(($found | ForEach-Object { $_.Relative }) -join ', '). Pass -Category to choose one."
    }
    else {
        $path = $found[0].Full
    }

    [pscustomobject]@{
        Status  = $status
        Name    = $baseName
        Path    = $path
        Matches = @($found | ForEach-Object { $_.Relative })
        Message = $message
    }
}

function Get-ScriptFunctionDefinition {
    <#
    .SYNOPSIS
        Returns a script block that defines a script's top-level functions without running the
        rest of the script.

    .DESCRIPTION
        Parses the file with the PowerShell AST and keeps only the function definitions that
        are direct children of the script's BeginBlock or EndBlock statement list. A function
        nested inside a control-flow statement, such as if ($false) { function ... }, is not
        extracted, so dot-sourcing the result never defines a function the script itself would
        not define. A script with begin/process/end blocks keeps its top-level functions in the
        begin block, so those are included too. Dot-source the result in BeforeAll to test
        those functions while never executing the script's top-level code (which may change
        registry, network adapters, services, or files).

        The returned script block is built from copies of the original AST nodes, so every
        function keeps the script's file path and line numbers. Pester CodeCoverage pointed at
        the script path therefore reports hits on the real lines, and error messages and stack
        traces name the real file.

    .PARAMETER Path
        Path of the .ps1 or .psm1 file.

    .PARAMETER Name
        Only include these function names. Defaults to every top-level function.

    .EXAMPLE
        BeforeAll {
            Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
            $target = Resolve-ScriptUnderTest -Name $PSCommandPath
            . (Get-ScriptFunctionDefinition -Path $target.Path)
        }

    .NOTES
        Dot-source the result (the leading '. '), or the functions are defined in a child scope
        and vanish when it returns.
    #>
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string[]]$Name
    )

    $Path = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw "Cannot parse '$Path': $($errors[0].Message)" }

    # Only functions that are direct children of the script's BeginBlock or EndBlock
    # statement list. A function nested inside a control-flow statement (for example
    # if ($false) { function ... }) is a deeper child and must not be extracted, or
    # dot-sourcing would define a function the script itself never defines. A script with
    # begin/process/end blocks keeps its top-level functions in the begin block, so those
    # are included here too.
    $statements = @()
    if ($ast.BeginBlock) { $statements += @($ast.BeginBlock.Statements) }
    if ($ast.EndBlock) { $statements += @($ast.EndBlock.Statements) }
    $functions = @($statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
    if ($Name) { $functions = @($functions | Where-Object { $Name -contains $_.Name }) }
    if ($functions.Count -eq 0) { throw "No matching top-level functions in '$Path'." }

    # Wrap copies of the function statements in a new script block AST. Copy() keeps each
    # node's extent, so every function it defines reports the original File and line
    # numbers. The wrapper's own extent comes from parsing just the function text (under
    # the same file name), never the whole file, so the result's ToString() holds no
    # top-level code: re-parsing it (Start-Job, [scriptblock]::Create) only defines functions.
    $functionText = ($functions | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine
    $wrapperExtent = [System.Management.Automation.Language.Parser]::ParseInput($functionText, $Path, [ref]$tokens, [ref]$errors).Extent
    $statements = New-Object 'System.Collections.Generic.List[System.Management.Automation.Language.StatementAst]'
    foreach ($function in $functions) { $statements.Add($function.Copy()) }
    $traps = New-Object 'System.Collections.Generic.List[System.Management.Automation.Language.TrapStatementAst]'
    $block = New-Object System.Management.Automation.Language.StatementBlockAst -ArgumentList $wrapperExtent, $statements, $traps
    $wrapper = New-Object System.Management.Automation.Language.ScriptBlockAst -ArgumentList $wrapperExtent, $null, $block, $false
    $wrapper.GetScriptBlock()
}

# Text every stub's body contains; it tells a stub from a real command, even after
# this module is re-imported with -Force.
$script:StubMarker = 'is a test stub from Register-CommandStub'

function Register-CommandStub {
    <#
    .SYNOPSIS
        Defines a placeholder for a command that does not exist on this machine, so Pester can Mock it.

    .DESCRIPTION
        Pester's Mock needs the mocked command to exist. Windows-only commands such as
        Get-CimInstance, Get-WinEvent, or the BitLocker and ActiveDirectory cmdlets do not exist
        on macOS or Linux. For each name that Get-Command cannot find, this defines a global
        function with the given parameters. A command that really exists is never replaced, so on
        Windows the test mocks the real command.

        Pester copies the stub's parameters into the mock, so declare every parameter a test
        passes or names in a -ParameterFilter. Parameters bind by position in the order given,
        like most cmdlets bind their first parameter. Any other arguments are accepted and
        ignored.

        The stub throws when it runs, so a call that was not mocked fails loudly instead of
        returning nothing. Calling this again for a command it stubbed earlier replaces that stub
        with the new parameter list.

    .PARAMETER Name
        Command names to stub, such as Get-CimInstance.

    .PARAMETER Parameter
        Value parameters the stub declares, such as ClassName, Filter, ComputerName.

    .PARAMETER Switch
        Switch parameters the stub declares, such as Force or Recurse.

    .PARAMETER PipelineParameter
        One of the -Parameter names that takes pipeline input by value, as Identity does for
        Remove-ADUser. Without it, piped input does not bind and the mock is never called.

    .EXAMPLE
        Register-CommandStub -Name Remove-ADUser -Parameter Identity -PipelineParameter Identity

        'bob' | Remove-ADUser then reaches Mock Remove-ADUser with $Identity set to 'bob'.

    .EXAMPLE
        BeforeAll {
            Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
            Register-CommandStub -Name Get-CimInstance -Parameter ClassName, Filter, ComputerName
            $target = Resolve-ScriptUnderTest -Name $PSCommandPath
            . (Get-ScriptFunctionDefinition -Path $target.Path)
        }

        It 'reads the adapters' {
            Mock Get-CimInstance { @() } -ParameterFilter { $ClassName -eq 'Win32_NetworkAdapter' }
        }

    .NOTES
        Stubs are global and outlive the test file, so a later file could pass only because an
        earlier one stubbed a command for it. Register every stub a file needs in its own
        BeforeAll, and remove them in AfterAll with Remove-CommandStub. Stubs only ever exist on
        machines that lack the real command. Common parameter names (Verbose, ErrorAction, ...)
        are rejected because [CmdletBinding()] adds them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Name,

        [string[]]$Parameter = @(),

        [string[]]$Switch = @(),

        [string]$PipelineParameter
    )

    $identifier = '^[A-Za-z_][A-Za-z0-9_]*\z'
    # Spelled out rather than [PSCmdlet]::CommonParameters, which the 5.1 analyzer profile
    # cannot confirm. ProgressAction is PowerShell 7.4+.
    $reserved = 'Verbose', 'Debug', 'ErrorAction', 'WarningAction', 'InformationAction', 'ProgressAction',
    'ErrorVariable', 'WarningVariable', 'InformationVariable', 'OutVariable', 'OutBuffer', 'PipelineVariable',
    'StubRemainingArguments'
    foreach ($paramName in @($Parameter) + @($Switch)) {
        if ($paramName -notmatch $identifier) { throw "Invalid parameter name '$paramName'." }
        if ($reserved -contains $paramName) { throw "Parameter name '$paramName' is a common parameter; the stub already has it." }
    }
    if ($PipelineParameter -and $Parameter -notcontains $PipelineParameter) {
        throw "PipelineParameter '$PipelineParameter' must also be listed in -Parameter."
    }

    foreach ($commandName in $Name) {
        if ($commandName -notmatch '^[A-Za-z][A-Za-z0-9_-]*\z') { throw "Invalid command name '$commandName'." }

        $existing = Get-Command -Name $commandName -ErrorAction SilentlyContinue
        $isStub = $existing -and $existing.CommandType -eq 'Function' -and $existing.Definition -like "*$script:StubMarker*"
        if ($existing -and -not $isStub) {
            Write-Verbose "$commandName exists; not stubbing it."
            continue
        }

        $declarations = @(foreach ($p in $Parameter) {
                if ($p -eq $PipelineParameter) { "[Parameter(ValueFromPipeline = `$true)] `$$p" }
                else { "[Parameter()] `$$p" }
            })
        $declarations += foreach ($s in $Switch) { "[Parameter()] [switch] `$$s" }
        $declarations += '[Parameter(ValueFromRemainingArguments = $true)] $StubRemainingArguments'
        $body = "[CmdletBinding()] param($($declarations -join ', ')) throw ""'$commandName' $script:StubMarker; Mock it before calling it."""

        Set-Item -Path "Function:\global:$commandName" -Value ([scriptblock]::Create($body))
        Write-Verbose "Stubbed $commandName."
    }
}

function Remove-CommandStub {
    <#
    .SYNOPSIS
        Removes stubs made by Register-CommandStub, never a real command.

    .DESCRIPTION
        Deletes each global function whose body carries the Register-CommandStub marker. Call it
        in AfterAll so a file's stubs do not leak into the files that run after it.

    .PARAMETER Name
        Stub names to remove. Defaults to every stub in the session.

    .EXAMPLE
        AfterAll {
            Remove-CommandStub -Name Get-CimInstance
        }
    #>
    [CmdletBinding()]
    param(
        [string[]]$Name
    )

    $stubs = @(Get-ChildItem -Path Function:\ | Where-Object { $_.Definition -like "*$script:StubMarker*" })
    if ($Name) { $stubs = @($stubs | Where-Object { $Name -contains $_.Name }) }
    foreach ($stub in $stubs) {
        # Unqualified on purpose: Remove-Item ignores a 'global:' qualifier on the
        # Function: drive and removes nothing. This module defines no function with a
        # stub's name, so the lookup reaches the global stub.
        Remove-Item -LiteralPath "Function:\$($stub.Name)"
        Write-Verbose "Removed stub $($stub.Name)."
    }
}

Export-ModuleMember -Function Get-RepoRoot, Resolve-StubTarget, Get-ScriptParseResult, Get-PowerShellEncodingProblem, Get-Utf16ByteOrderMark, Resolve-ScriptUnderTest, Get-ScriptFunctionDefinition, Register-CommandStub, Remove-CommandStub
