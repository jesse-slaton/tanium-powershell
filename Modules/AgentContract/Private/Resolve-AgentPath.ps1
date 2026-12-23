function Read-MachineVariable {
    <#
    .SYNOPSIS
        Returns a machine-level environment variable.

    .DESCRIPTION
        Reads the machine scope only. The process and user values are never used, because the
        caller of a script controls them. Tests replace this function.

    .PARAMETER Name
        The variable name.

    .EXAMPLE
        Read-MachineVariable -Name AGENT_ALLOWED_ROOT

    .EXAMPLE
        $root = Read-MachineVariable -Name AGENT_ALLOWED_ROOT

    .NOTES
        Private to the AgentContract module. Machine-level variables exist only on Windows; other
        systems return nothing.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)]
        [string]$Name
    )

    [System.Environment]::GetEnvironmentVariable($Name, [System.EnvironmentVariableTarget]::Machine)
}

function Get-AgentPathAttribute {
    <#
    .SYNOPSIS
        Returns the attributes of a path without following a link, or nothing when it is missing.

    .DESCRIPTION
        The module's only probe of the file system. Any failure other than a missing path, such as
        access denied, is thrown.

    .PARAMETER Path
        The absolute path.

    .EXAMPLE
        Get-AgentPathAttribute -Path 'C:\Data\list.txt'

    .EXAMPLE
        $attributes = Get-AgentPathAttribute -Path $current

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileAttributes])]
    param (
        [Parameter(Mandatory)]
        [string]$Path
    )

    try {
        [System.IO.File]::GetAttributes($Path)
    } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        Write-Debug -Message 'The path does not exist.'
    }
}

function Get-AgentPathState {
    <#
    .SYNOPSIS
        Tells whether a path is a folder, a file, missing, or goes through a link.

    .DESCRIPTION
        Walks the path from the drive down and stops at the first part that is missing or is a
        link. Every reparse point counts as a link: symbolic links, junctions and mount points, and
        also cloud placeholder files. Returns Directory, File, Missing or Link.

    .PARAMETER Path
        The absolute path, already normalized.

    .EXAMPLE
        Get-AgentPathState -Path 'C:\Data'

    .EXAMPLE
        if ((Get-AgentPathState -Path $full) -eq 'Link') { 'refuse' }

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)]
        [string]$Path
    )

    $current = [System.IO.Path]::GetPathRoot($Path)
    $attributes = Get-AgentPathAttribute -Path $current
    $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    foreach ($part in $Path.Substring($current.Length).Split($separators, [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $current = [System.IO.Path]::Combine($current, $part)
        $attributes = Get-AgentPathAttribute -Path $current
        if ($null -eq $attributes) { return 'Missing' }
        if ($attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint)) { return 'Link' }
    }
    if ($null -eq $attributes) { return 'Missing' }
    if ($attributes.HasFlag([System.IO.FileAttributes]::Directory)) { return 'Directory' }
    'File'
}

function ConvertTo-AgentFullPath {
    <#
    .SYNOPSIS
        Normalizes a local absolute path, or returns nothing when the form is not allowed.

    .DESCRIPTION
        Refuses relative and drive-relative paths, any part that ends in a space or a dot (.. too,
        but not a single dot), and on Windows also network, device and provider paths and alternate
        data streams. Windows drops such an ending in some places and keeps it in others, so the
        path that is checked could differ from the one that is written.

    .PARAMETER Path
        The path as given.

    .EXAMPLE
        ConvertTo-AgentFullPath -Path 'C:\Data\list.txt'

    .EXAMPLE
        ConvertTo-AgentFullPath -Path '..\list.txt'

        Returns nothing.

    .NOTES
        Private to the AgentContract module. Works on the text, but Windows may look up a short
        name (one with a ~) on disk to expand it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.Contains([char]0) -or -not [System.IO.Path]::IsPathFullyQualified($Path)) { return }
    if ($IsWindows -and $Path -notmatch '^[A-Za-z]:[\\/][^:]*$') { return }
    $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    if (@($Path.Split($separators) -match '[ .]\z' -ne '.').Count -gt 0) { return }
    [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($Path))
}

function Get-AgentAllowedRoot {
    <#
    .SYNOPSIS
        Returns the allowed root folder, or stops with the config kind.

    .DESCRIPTION
        Reads the machine-level AGENT_ALLOWED_ROOT variable. It must name an existing local folder
        with no link or junction in its path. There is no default and no override.

    .EXAMPLE
        Get-AgentAllowedRoot

        Returns the normalized root path.

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param ()

    $problem = $null
    $root = $null
    try {
        $value = Read-MachineVariable -Name 'AGENT_ALLOWED_ROOT'
        $root = ConvertTo-AgentFullPath -Path $value
        if ([string]::IsNullOrWhiteSpace($value)) {
            $problem = 'is not set'
        } elseif (-not $root) {
            $problem = 'is not an acceptable local absolute path'
        } else {
            switch (Get-AgentPathState -Path $root) {
                'Directory' { $problem = $null }
                'Link' { $problem = 'has a link or junction in its path' }
                default { $problem = 'does not name an existing folder' }
            }
        }
    } catch {
        $problem = 'could not be read or checked'
    }
    if ($problem) {
        Exit-AgentContract -Kind config -Message "The machine-level AGENT_ALLOWED_ROOT environment variable $problem." -Hint 'An administrator must set it to an existing local folder. The script cannot run without it.'
    }
    $root
}

function Resolve-AgentPath {
    <#
    .SYNOPSIS
        Checks one path against the allowed root and returns its normalized form.

    .DESCRIPTION
        First compares the path with the root, both ending in a separator, and only then checks
        attributes, so a path outside the root gives the same answer whether or not it exists. Upper
        and lower case must match the root on every system, because a Windows folder can be set to
        hold both 'safe' and 'SAFE'. On Windows, expanding a short name (one with a ~) can touch the disk before the comparison.
        A link or junction anywhere in the path is refused, not resolved. Stops with the refused
        kind, or with not_found when -MustExist is given and the path is missing.

    .PARAMETER Path
        The path to check.

    .PARAMETER Root
        The normalized allowed root.

    .PARAMETER Label
        What to call the path in an error, such as -Path. The path itself is not printed.

    .PARAMETER MustExist
        The path must exist.

    .EXAMPLE
        Resolve-AgentPath -Path $value -Root $root -Label '-Path' -MustExist

    .EXAMPLE
        Resolve-AgentPath -Path $item.Path -Root $root -Label 'Item 3 (Path)'

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string]$Label,

        [switch]$MustExist
    )

    $full = $null
    try {
        $full = ConvertTo-AgentFullPath -Path $Path
    } catch {
        Write-Debug -Message 'The path could not be normalized, so it is refused below.'
    }
    if (-not $full) {
        Exit-AgentContract -Kind refused -Message "$Label is not an acceptable path." -Hint "Use a local absolute path under $Root, with no part that ends in a space or a dot, such as '..'."
    }
    $separator = [string][System.IO.Path]::DirectorySeparatorChar
    if (-not ($full.TrimEnd($separator) + $separator).StartsWith($Root.TrimEnd($separator) + $separator, [System.StringComparison]::Ordinal)) {
        Exit-AgentContract -Kind refused -Message "$Label is outside the allowed root." -Hint "Use a path under $Root, with the same upper and lower case."
    }

    $state = 'Unreadable'
    try {
        $state = Get-AgentPathState -Path $full
    } catch {
        Write-Debug -Message 'The path could not be checked, so it is refused below.'
    }
    switch ($state) {
        'Unreadable' { Exit-AgentContract -Kind refused -Message "$Label could not be checked." -Hint 'Check that the account may read every folder in the path.' }
        'Link' { Exit-AgentContract -Kind refused -Message "$Label has a link or junction in its path." -Hint 'Use the real path. Links are not followed.' }
        'Missing' {
            if ($MustExist) {
                Exit-AgentContract -Kind not_found -Message "$Label does not exist." -Hint 'Check the path.'
            }
        }
        default { Write-Debug -Message 'The path exists.' }
    }
    $full
}
