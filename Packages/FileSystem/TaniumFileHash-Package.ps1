#Requires -Version 5.1

<#
.SYNOPSIS
    Outputs the hash of a file, with the path and algorithm supplied as package parameters.

.DESCRIPTION
    Decodes the Path value (percent escapes, and '+' as a space), and if that
    path exists, outputs (Get-FileHash -Algorithm <HashType>).Hash, the hash as an
    uppercase hex string. Read-only.

    Tanium runs the package as TPowershell.exe (or the sysnative powershell.exe)
    -File .\TaniumFileHash-Package.ps1 and passes the parameters as external arguments,
    so the script declares a top-level param block that accepts -Path (alias FilePath) and -HashType,
    both Mandatory. HashType names a Get-FileHash algorithm: SHA1, SHA256, SHA384, SHA512
    or MD5 on both Windows PowerShell 5.1 and PowerShell 7, plus MACTripleDES and
    RIPEMD160 on Windows PowerShell 5.1 only. The check is case-insensitive.

    On success the script writes only the hash. On failure it writes exactly one of the
    three documented single-column rows below to the success stream, writes an error to
    the error stream, and exits 1:
    - Error: Unsupported hash type
    - Error: File not found
    - Error: Could not get the file hash
    Raw exception text goes only to the error stream.

    A missing or empty Mandatory parameter fails at parameter binding before any code
    runs, so it writes no row: the error goes only to the error stream and the exit code
    is 1.

    Runs in-process; it never relaunches itself in another PowerShell. When a 32-bit
    host on 64-bit Windows is asked for a file under %WINDIR%\System32, the path is
    read through %WINDIR%\Sysnative so the file system redirector does not swap in the
    SysWOW64 copy. Forward slashes and a leading \\?\ prefix are accepted in that path.

.PARAMETER Path
    The file to hash, URL-encoded. The older name FilePath is kept as an alias. The value is URL-decoded before use: '+' becomes a space
    and %XX escapes are decoded. An apostrophe works raw or as %27; a literal % must arrive
    as %25 and a literal + as %2B.

.PARAMETER HashType
    The Get-FileHash algorithm, such as SHA256 or MD5.

.EXAMPLE
    TPowershell.exe -ExecutionPolicy Bypass -File .\TaniumFileHash-Package.ps1 -Path "C%3A%5CWindows%5CSystem32%5Cnotepad.exe" -HashType SHA256

    Run by Tanium with Path and HashType set; outputs <HashValue>.

.EXAMPLE
    cmd /c "%SystemRoot%\sysnative\WindowsPowerShell\v1.0\powershell.exe" -ExecutionPolicy Bypass -File .\TaniumFileHash-Package.ps1 -Path "C%3A%5CTemp%5Cfile.txt" -HashType MD5

    Run manually under the native 64-bit Windows PowerShell on a 32-bit host; outputs <HashValue>.

.NOTES
    Windows PowerShell 5.1 or PowerShell 7. Reading the file needs whatever rights the
    file requires. The script only hashes a file, so it is read-only and declares no
    SupportsShouldProcess.

    Exit codes: 0 when the hash is written; 1 when it is not (the path does not exist
    or cannot be hashed, or the hash type is not supported). The exit is explicit
    because under -File a written error alone leaves the exit code at 0, which Tanium
    would report as success.

    The Path parameter is URL-decoded before use: '+' becomes a space and %XX escapes
    are decoded, so a literal % must arrive as %25 and a literal + as %2B. An apostrophe
    works raw or as %27.

    Imported from jesse-slaton/powershell-utilities at 00676387f42413dc85c8b373791a0364358f6820, from Scripts/FileSystem/TaniumFileHash-Package.ps1.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [Alias('FilePath')]
    [string]$Path,

    [Parameter(Mandatory)]
    [string]$HashType
)

Set-StrictMode -Version 3.0

function ConvertFrom-TaniumUrlEncoding {
    <#
    .SYNOPSIS
        Decodes a URL-encoded Tanium parameter value: '+' becomes a space, then percent escapes are decoded.

    .NOTES
        Unlike HttpUtility.UrlDecode, the non-standard %uXXXX escape is
        not decoded ('%u0041' stays literal instead of becoming 'A'). Tanium is not
        expected to emit %u escapes, so standard %XX UTF-8 escapes are all that is
        handled.
    #>
    param([string]$Value)

    [uri]::UnescapeDataString($Value.Replace('+', ' '))
}

function Resolve-NativeFilePath {
    <#
    .SYNOPSIS
        Rewrites a %WINDIR%\System32 path to %WINDIR%\Sysnative when the host is 32-bit on 64-bit Windows.

    .DESCRIPTION
        The comparison accepts '/' as a separator and ignores a leading \\?\ prefix, so
        every spelling of a System32 path is read from the native folder. A rewritten
        path uses backslashes and no \\?\ prefix; any other path is returned unchanged.

    .PARAMETER Path
        File path to resolve.

    .PARAMETER WindowsDirectory
        The Windows folder. Defaults to $env:WINDIR.

    .PARAMETER Wow64
        True when the host is a 32-bit process on 64-bit Windows. Defaults to whether
        PROCESSOR_ARCHITEW6432 is set.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$WindowsDirectory = $env:WINDIR,

        [bool]$Wow64 = [bool]$env:PROCESSOR_ARCHITEW6432
    )

    if (-not $Wow64 -or -not $WindowsDirectory) { return $Path }
    $Windows = $WindowsDirectory.Replace('/', '\').TrimEnd('\')
    $System32 = $Windows + '\System32'
    $Candidate = $Path.Replace('/', '\')
    if ($Candidate.StartsWith('\\?\')) { $Candidate = $Candidate.Substring(4) }
    if ($Candidate -eq $System32 -or $Candidate.StartsWith($System32 + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $Windows + '\Sysnative' + $Candidate.Substring($System32.Length)
    }
    $Path
}

function Get-TaniumFileHash {
    <#
    .SYNOPSIS
        Writes the hash of the file the URL-encoded path names, or a documented error row.

    .PARAMETER EncodedPath
        The URL-encoded file path, as Tanium passes it.

    .PARAMETER HashType
        Get-FileHash algorithm, such as SHA256.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$EncodedPath,

        [Parameter(Mandatory)]
        [string]$HashType
    )

    $algorithms = if ($PSVersionTable.PSEdition -eq 'Core') {
        'SHA1', 'SHA256', 'SHA384', 'SHA512', 'MD5'
    }
    else {
        'SHA1', 'SHA256', 'SHA384', 'SHA512', 'MD5', 'MACTripleDES', 'RIPEMD160'
    }

    if ($HashType -notin $algorithms) {
        'Error: Unsupported hash type'
        Write-Error "Unsupported hash type: $HashType"
        return
    }

    $FilePath = Resolve-NativeFilePath -Path (ConvertFrom-TaniumUrlEncoding -Value $EncodedPath)
    if (Test-Path -LiteralPath $FilePath -PathType Leaf) {
        try {
            (Get-FileHash -LiteralPath $FilePath -Algorithm $HashType -ErrorAction Stop).Hash
        }
        catch {
            'Error: Could not get the file hash'
            Write-Error "Could not get the file hash: $($_.Exception.Message)"
        }
    }
    else {
        'Error: File not found'
        Write-Error 'Could not get the file hash'
    }
}

Get-TaniumFileHash -EncodedPath $Path -HashType $HashType -ErrorVariable HashError
if ($HashError) { exit 1 }
