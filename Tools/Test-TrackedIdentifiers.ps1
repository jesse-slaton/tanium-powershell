#Requires -Version 5.1
<#
.SYNOPSIS
    Fails on any host, email domain, UNC path, workstation path or IPv4 address in a tracked file
    that is not on the public-vendor / reserved-name allowlist (issue #26).

.DESCRIPTION
    An allowlist-shaped scan: it does not know what an organization-specific identifier looks
    like, it knows what a public one looks like, and it fails on everything else. A new private
    host, tenant URL, share, home directory or address is therefore caught without anyone having
    to name it first.

    It lists the tracked files with git ls-files, decodes each text file with the same rules as
    Tools/Test-TrackedCharacters.ps1 (a UTF-16 byte order mark pins the decoding, so UTF-16 files
    are read, not skipped), and reports every finding as

        path:line:col category

    and never the matched text, so a CI log cannot carry a value. Categories:

      url-host       the host of a URL, or of an scp-style remote (user, at sign, host, colon,
                     path), is not on the allowlist (a public vendor or a reserved domain)
      email-domain   the domain of an email address is not a reserved domain (example.com,
                     example.org, example.net, *.invalid, *.test, *.example, *.localhost)
      unc-path       a UNC path (two backslashes, a host, a share) whose host is not a reserved
                     domain; a variable host is fine
      drive-path     a drive-letter absolute path on any drive except C (a developer or data
                     drive layout), or a C-drive profile path with a literal account name. A
                     variable, environment form or <placeholder> segment is fine. A first-level
                     folder on C: cannot be told from an ordinary one by shape; that is what the
                     private list covers
      home-path      /Users/<name> or /home/<name> with a literal account name
      ipv4           a dotted IPv4 address outside the allowlist, the loopback range, 0.0.0.0 and
                     255.255.255.255; a four-part number directly after a version keyword
                     (whitespace, colon or equals between) is not an address
      private-list   a hit against the optional private list (below)

    Exit codes: 1 when there is any finding, 0 when clean, 2 when the scan cannot run (git failure,
    unreadable or invalid allowlist, unusable private list, unresolved file encoding).

    What this cannot see: a bare organization name, a short hostname or an account name inside an
    otherwise public URL (a github.com path, an example.com path). Those are meanings, not shapes,
    and only a list that knows them can catch them: the optional private list.

    Private list. If TANIUM_PRIVATE_IDENTIFIERS_FILE (or -PrivateListPath) names a file, every
    line of every tracked file, and every tracked path, is also checked against it. One entry per
    line, a case-insensitive literal; a line starting with "re:" is a regular expression; blank
    lines and lines starting with # are ignored. The file must live OUTSIDE the work tree: a path
    inside the repository is refused (exit 2) so the list cannot be committed by accident. With no
    list the summary says "skipped: no private list" and the run is still valid.

    Allowlist: .identifier-allow.toml at the repository root (a missing file means nothing is
    allowed beyond the built-in loopback and system-path rules). It may hold three arrays:

      hosts  suffix patterns, "example.com" or "*.invalid". Each entry, with a leading "*."
             removed, must be a reserved domain or one of the public vendors listed in this
             script ($script:PublicVendorHost). A literal organization host cannot be listed:
             the file is rejected (exit 2). Fix the source instead of exempting a value.
      ips    documentation ranges (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) or a public
             resolver listed in this script ($script:PublicResolver). Same rule: no other address.
      paths  an exact tracked file path, or a glob inside Tests/Fixtures/, vendor/ or third_party/
             when that directory holds tracked files; a matching file skips the shape checks
             (`*` and `?` stay in one segment, `**` crosses segments). Any broader glob, or an
             exact path that is not tracked, is rejected (exit 2).
             A "category:" prefixed entry is rejected (exit 2), and the private list is never
             skipped, so this file cannot name or switch off any check.

    This file is ASCII on purpose, so the character check passes on its own source.

.PARAMETER Root
    The repository root (any directory inside the work tree works). Defaults to the parent of this
    script's folder.

.PARAMETER AllowFile
    The allowlist. Defaults to .identifier-allow.toml in the repository root.

.PARAMETER PrivateListPath
    The private list. Defaults to the TANIUM_PRIVATE_IDENTIFIERS_FILE environment variable.

.PARAMETER PassThru
    Emit the result object instead of printing lines, and never exit. For tests.

.EXAMPLE
    ./Tools/Test-TrackedIdentifiers.ps1
#>
[CmdletBinding()]
param (
    [string]$Root,
    [string]$AllowFile,
    [string]$PrivateListPath,
    [switch]$PassThru
)

# Dot-sourcing Test-TrackedCharacters.ps1 reuses its decoder, git file lister and glob helpers.
# Its parameters would land in this scope and replace ours with $null, so ours are saved first.
$script:SavedRoot = $Root
$script:SavedAllowFile = $AllowFile
$script:SavedPrivateListPath = $PrivateListPath
$script:SavedPassThru = $PassThru
. (Join-Path $PSScriptRoot 'Test-TrackedCharacters.ps1')
$Root = $script:SavedRoot
$AllowFile = $script:SavedAllowFile
$PrivateListPath = $script:SavedPrivateListPath
$PassThru = $script:SavedPassThru

# Reserved names (RFC 2606, RFC 6761): they cannot name a real organization.
$script:ReservedDomain = @('example.com', 'example.org', 'example.net', 'invalid', 'test', 'example', 'localhost')

# Public vendors and services the tree documents as external dependencies. Adding one is a code
# change to this file, reviewed like any other, never an edit of the allowlist alone.
$script:PublicVendorHost = @(
    'github.com', 'githubusercontent.com', 'microsoft.com', 'msdn.com', 'technet.com',
    'windowsupdate.com', 'aka.ms', 'powershellgallery.com', 'sysinternals.com', 'tanium.com',
    'adobe.com', 'unicode.org', 'ip-api.com', 'ipify.org', 'wmflabs.org', 'clients.config.office.net',
    'jesse-slaton.github.io'
)

# Documentation ranges (RFC 5737) are always valid allowlist entries; these two resolvers are the
# only public addresses a test uses.
$script:DocumentationRange = @('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24')
$script:PublicResolver = @('8.8.8.8', '8.8.4.4', '1.1.1.1', '1.0.0.1')

$script:CheckName = @('url-host', 'email-domain', 'unc-path', 'drive-path', 'home-path', 'ipv4', 'private-list')

function ConvertTo-IpNumber {
    param ([string]$Address)
    $o = $Address.Split('.')
    return ([uint32]$o[0] * 16777216) + ([uint32]$o[1] * 65536) + ([uint32]$o[2] * 256) + [uint32]$o[3]
}

function Test-IpInRange {
    # $Entry is a single address or a CIDR block; $Address is canonical dotted IPv4.
    param ([string]$Address, [string]$Entry)
    $parts = $Entry.Split('/')
    $bits = if ($parts.Count -gt 1) { [int]$parts[1] } else { 32 }
    $size = [Math]::Pow(2, 32 - $bits)
    $start = [Math]::Floor((ConvertTo-IpNumber $parts[0]) / $size) * $size
    $n = ConvertTo-IpNumber $Address
    return ($n -ge $start -and $n -lt ($start + $size))
}

function ConvertFrom-IdentifierAllowToml {
    # Reads hosts, ips and paths arrays. Anything else is an error, so a typo cannot allow a value.
    param ([string]$Text, [string]$Source)

    $clean = New-Object System.Text.StringBuilder
    $inString = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inString) {
            [void]$clean.Append($c)
            if ($c -eq '\' -and $i + 1 -lt $Text.Length) { $i++; [void]$clean.Append($Text[$i]) }
            elseif ($c -eq '"') { $inString = $false }
        }
        elseif ($c -eq '"') { $inString = $true; [void]$clean.Append($c) }
        elseif ($c -eq '#') { while ($i + 1 -lt $Text.Length -and $Text[$i + 1] -ne "`n") { $i++ } }
        else { [void]$clean.Append($c) }
    }
    $body = $clean.ToString().Trim()
    $result = @{ hosts = @(); ips = @(); paths = @() }
    if ($body -eq '') { return $result }

    $seen = @{}
    $rest = $body
    while ($rest -ne '') {
        $m = [regex]::Match($rest, '\A(?<key>[A-Za-z_]+)\s*=\s*\[(?<items>[^\]]*)\]\s*')
        if (-not $m.Success) { throw "$Source must contain only hosts = [ ... ], ips = [ ... ] and paths = [ ... ] arrays of quoted strings." }
        $key = $m.Groups['key'].Value
        if (-not $result.ContainsKey($key)) { throw "$Source has an unknown key '$key'; allowed keys are hosts, ips and paths." }
        if ($seen.ContainsKey($key)) { throw "$Source defines '$key' twice." }
        $seen[$key] = $true
        $items = New-Object 'System.Collections.Generic.List[string]'
        $itemText = $m.Groups['items'].Value.Trim()
        while ($itemText -ne '') {
            $s = [regex]::Match($itemText, '\A"(?<v>(?:[^"\\]|\\.)*)"\s*(,|\z)\s*')
            if (-not $s.Success) { throw "$Source has a '$key' entry that is not a quoted string." }
            $items.Add($s.Groups['v'].Value)
            $itemText = $itemText.Substring($s.Length).TrimStart()
        }
        $result[$key] = $items.ToArray()
        $rest = $rest.Substring($m.Length).TrimStart()
    }
    return $result
}

function Get-AllowPathScopeProblem {
    # Returns why a paths entry is too broad, or $null. Allowed: an exact tracked file path, or a
    # glob whose literal directory prefix lies inside a fixture or vendor area that holds at
    # least one tracked file. Everything else (a source tree, a top-level directory) is refused.
    param ([string]$Glob, [string[]]$TrackedFile)

    $tracked = @($TrackedFile | ForEach-Object { $_ -replace '\\', '/' })
    $what = 'is not allowed: a paths entry must be an exact tracked file path, or a glob inside a fixture or vendor directory that holds tracked files (Tests/Fixtures/, vendor/, third_party/)'
    if ($Glob -notmatch '[*?]') {
        if ($tracked -ccontains $Glob) { return $null }
        return $what + '; this entry is not a tracked file'
    }
    foreach ($area in @('Tests/Fixtures/', 'vendor/', 'third_party/')) {
        if (-not $Glob.StartsWith($area, [System.StringComparison]::Ordinal)) { continue }
        $held = @($tracked | Where-Object { $_.StartsWith($area, [System.StringComparison]::Ordinal) }).Count -gt 0
        if ($held) { return $null }
        return $what + ("; this tree has no tracked file under {0}" -f $area)
    }
    return $what + '; this glob is outside those areas'
}

function Get-IdentifierAllowance {
    # Validates the allowlist and returns the active sets. A literal organization value cannot be
    # listed: hosts must be reserved or a known public vendor, ips must be a documentation range
    # or a known public resolver, paths must be plain globs.
    param ([string]$AllowPath, [string[]]$TrackedFile = @())

    $raw = @{ hosts = @(); ips = @(); paths = @() }
    if ($AllowPath -and (Test-Path -LiteralPath $AllowPath -PathType Leaf)) {
        $raw = ConvertFrom-IdentifierAllowToml -Text ([System.IO.File]::ReadAllText($AllowPath, [System.Text.Encoding]::UTF8)) -Source $AllowPath
    }

    $reserved = New-Object 'System.Collections.Generic.List[string]'
    $vendor = New-Object 'System.Collections.Generic.List[string]'
    $n = 0
    foreach ($h in $raw.hosts) {
        $n++
        $d = $h.ToLowerInvariant()
        if ($d.StartsWith('*.')) { $d = $d.Substring(2) }
        if ($script:ReservedDomain -contains $d) { $reserved.Add($d) }
        elseif ($script:PublicVendorHost -contains $d) { $vendor.Add($d) }
        else { throw "$AllowPath hosts entry #$n is neither a reserved domain nor a public vendor known to Test-TrackedIdentifiers.ps1. Fix the value in the source; do not exempt it." }
    }

    $ips = New-Object 'System.Collections.Generic.List[string]'
    $n = 0
    foreach ($ip in $raw.ips) {
        $n++
        if (($script:DocumentationRange -contains $ip) -or ($script:PublicResolver -contains $ip)) { $ips.Add($ip) }
        else { throw "$AllowPath ips entry #$n is neither a documentation range nor a public resolver known to Test-TrackedIdentifiers.ps1. Fix the value in the source; do not exempt it." }
    }

    # A path exclusion is a plain repository-relative glob and nothing else. A "category:glob"
    # form would let a tracked edit silence one whole check, so any entry shaped like a category
    # prefix is refused; the private list is never reachable from this file.
    $skips = New-Object 'System.Collections.Generic.List[object]'
    $n = 0
    foreach ($p in $raw.paths) {
        $n++
        if ($p -match '\A[A-Za-z0-9_-]+:') {
            throw "$AllowPath paths entry #$n starts with a category prefix; an exclusion is a plain repository-relative glob only."
        }
        if ($p -match '\A\*\*?($|/)') {
            throw "$AllowPath paths entry #$n would exempt every tracked path; name a specific directory or file instead."
        }
        if ($p -notmatch '[A-Za-z0-9]') {
            throw "$AllowPath paths entry #$n has no literal path component, so it cannot name what it exempts."
        }
        $problem = Get-AllowGlobProblem -Glob $p
        if ($problem) { throw "$AllowPath paths entry #$n glob $problem" }
        # A broad glob would skip every shape check for a whole source tree. Only an exact
        # tracked file, or a glob inside a fixture or vendor directory the tree really has.
        $scope = Get-AllowPathScopeProblem -Glob $p -TrackedFile $TrackedFile
        if ($scope) { throw "$AllowPath paths entry #$n $scope" }
        $skips.Add([pscustomobject]@{ Regex = (ConvertTo-GlobRegex -Glob $p) })
    }

    return [pscustomobject]@{
        Reserved = $reserved.ToArray()
        Vendor   = $vendor.ToArray()
        Ips      = $ips.ToArray()
        Skips    = $skips.ToArray()
    }
}

function Test-HostSuffix {
    param ([string]$HostName, [string[]]$Suffix)
    foreach ($s in $Suffix) {
        if ($HostName -eq $s -or $HostName.EndsWith('.' + $s)) { return $true }
    }
    return $false
}

function Test-IpAllowed {
    param ([string]$Address, $Allowance)
    if ($Address -eq '0.0.0.0' -or $Address -eq '255.255.255.255') { return $true }
    if (Test-IpInRange -Address $Address -Entry '127.0.0.0/8') { return $true }
    foreach ($e in $Allowance.Ips) { if (Test-IpInRange -Address $Address -Entry $e) { return $true } }
    return $false
}

function Find-IdentifierFinding {
    # Returns hashtables (Line, Col, Cat) for each finding in one decoded text.
    param ([string]$Text, $Allowance, [string[]]$SkipCheck)

    $found = New-Object 'System.Collections.Generic.List[object]'
    $lineNo = 0
    foreach ($line in ($Text -split "`n")) {
        $lineNo++
        # Strip a leading byte order mark rather than replacing it with a character: it is not
        # visible text, and keeping a placeholder would shift every column on the first line.
        if ($line.Length -gt 0 -and $line[0] -eq [char]0xFEFF) { $line = $line.Substring(1) }
        $allHost = @($Allowance.Reserved) + @($Allowance.Vendor)

        if ($SkipCheck -notcontains 'url-host') {
            foreach ($m in [regex]::Matches($line, '(?i)(?<![A-Za-z0-9+.-])[a-z][a-z0-9+.-]*://(?:[^\s/@''"<>]*@)?(?<host>[A-Za-z0-9][A-Za-z0-9.-]*)')) {
                $h = $m.Groups['host'].Value.TrimEnd('.', '-').ToLowerInvariant()
                if ($h -match '\A[0-9.]+\z') { continue }
                # The LDAP root DSE is a protocol-defined name, not a host.
                if ($h -eq 'rootdse') { continue }
                if (-not (Test-HostSuffix -HostName $h -Suffix $allHost)) {
                    $found.Add(@{ Line = $lineNo; Col = $m.Groups['host'].Index + 1; Cat = 'url-host' })
                }
            }
        }

        if ($SkipCheck -notcontains 'email-domain' -or $SkipCheck -notcontains 'url-host') {
            foreach ($m in [regex]::Matches($line, '(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@(?<domain>[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,})(?<next>:?)')) {
                $d = $m.Groups['domain'].Value.ToLowerInvariant()
                if ($m.Groups['next'].Value -eq ':') {
                    # user@host:path, the scp-like remote form: a host, held to the host rule.
                    if ($SkipCheck -notcontains 'url-host' -and -not (Test-HostSuffix -HostName $d -Suffix $allHost)) {
                        $found.Add(@{ Line = $lineNo; Col = $m.Groups['domain'].Index + 1; Cat = 'url-host' })
                    }
                }
                elseif ($SkipCheck -notcontains 'email-domain' -and -not (Test-HostSuffix -HostName $d -Suffix @($Allowance.Reserved))) {
                    $found.Add(@{ Line = $lineNo; Col = $m.Groups['domain'].Index + 1; Cat = 'email-domain' })
                }
            }
        }

        if ($SkipCheck -notcontains 'unc-path') {
            foreach ($m in [regex]::Matches($line, '(?<![\\A-Za-z0-9$"''{(.?:])\\\\(?<host>[A-Za-z0-9][A-Za-z0-9._-]*)\\')) {
                $h = $m.Groups['host'].Value.ToLowerInvariant()
                if (-not (Test-HostSuffix -HostName $h -Suffix @($Allowance.Reserved))) {
                    $found.Add(@{ Line = $lineNo; Col = $m.Groups['host'].Index + 1; Cat = 'unc-path' })
                }
            }
        }

        if ($SkipCheck -notcontains 'drive-path') {
            foreach ($m in [regex]::Matches($line, '(?<![A-Za-z0-9_])(?<drive>[A-Za-z]):(?:\\+|/(?!/))(?<rest>[^\r\n]*)')) {
                $rest = $m.Groups['rest'].Value
                if ($rest -eq '' -or $rest -match '\A[$%<*{(`>\s]') { continue }
                if ($m.Groups['drive'].Value -ieq 'C') {
                    # Only a literal account under Users identifies a person on the system drive.
                    if ($rest -notmatch '(?i)\AUsers[\\/]+(?![*$%<]|Public\b|Default\b|All Users\b)[A-Za-z0-9]') { continue }
                }
                $found.Add(@{ Line = $lineNo; Col = $m.Index + 1; Cat = 'drive-path' })
            }
        }

        if ($SkipCheck -notcontains 'home-path') {
            foreach ($m in [regex]::Matches($line, '(?<![A-Za-z0-9_.-])/(?:Users|home)/(?<name>[A-Za-z0-9][A-Za-z0-9._-]*)')) {
                if ($m.Groups['name'].Value -in @('Shared', 'Public', 'Default')) { continue }
                $found.Add(@{ Line = $lineNo; Col = $m.Index + 1; Cat = 'home-path' })
            }
        }

        if ($SkipCheck -notcontains 'ipv4') {
            foreach ($m in [regex]::Matches($line, '(?<![0-9.])(?<a>(?:0|[1-9][0-9]{0,2}))\.(?<b>(?:0|[1-9][0-9]{0,2}))\.(?<c>(?:0|[1-9][0-9]{0,2}))\.(?<d>(?:0|[1-9][0-9]{0,2}))(?![0-9])(?!\.[0-9])')) {
                # A candidate right after a version keyword is a version number, not an address.
                # Tolerate a quote or a variable-assignment tail between the keyword and the
                # number, as in "$ModuleVersion = '2.1.0.2'", which is how a pinned version is
                # usually written in PowerShell.
                if ($line.Substring(0, $m.Index) -match "(?i)version[\s:=]*(['`"]|\z)") { continue }
                $octets = @($m.Groups['a'].Value, $m.Groups['b'].Value, $m.Groups['c'].Value, $m.Groups['d'].Value)
                if (@($octets | Where-Object { [int]$_ -gt 255 }).Count -gt 0) { continue }
                if (-not (Test-IpAllowed -Address ($octets -join '.') -Allowance $Allowance)) {
                    $found.Add(@{ Line = $lineNo; Col = $m.Index + 1; Cat = 'ipv4' })
                }
            }
        }
    }
    return $found.ToArray()
}

function Read-PrivateList {
    # Returns compiled matchers. The path must be outside the work tree.
    param ([string]$Path, [string]$RepoRoot)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'the private identifier list file does not exist or is not a file.' }
    $full = [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Path).ProviderPath)
    $top = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    $cmp = if ([System.IO.Path]::DirectorySeparatorChar -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ($full.Equals($top, $cmp) -or $full.StartsWith($top + [System.IO.Path]::DirectorySeparatorChar, $cmp) -or $full.StartsWith($top + '/', $cmp)) {
        throw 'the private identifier list is inside the repository work tree; keep it outside so it cannot be committed.'
    }
    $matchers = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in [System.IO.File]::ReadAllLines($full, [System.Text.Encoding]::UTF8)) {
        $e = $entry.Trim()
        if ($e -eq '' -or $e.StartsWith('#')) { continue }
        if ($e.StartsWith('re:')) {
            $pattern = $e.Substring(3)
            try { $rx = New-Object System.Text.RegularExpressions.Regex($pattern, 'IgnoreCase', [TimeSpan]::FromSeconds(2)) }
            catch { throw 'the private identifier list holds a regular expression that does not compile.' }
            $matchers.Add([pscustomobject]@{ Regex = $rx; Literal = $null })
        }
        else { $matchers.Add([pscustomobject]@{ Regex = $null; Literal = $e }) }
    }
    return $matchers.ToArray()
}

function Find-PrivateListFinding {
    param ([string]$Text, $Matcher)
    $found = New-Object 'System.Collections.Generic.List[object]'
    $lineNo = 0
    foreach ($line in ($Text -split "`n")) {
        $lineNo++
        foreach ($mt in $Matcher) {
            if ($null -ne $mt.Literal) {
                $from = 0
                while (($i = $line.IndexOf($mt.Literal, $from, [StringComparison]::OrdinalIgnoreCase)) -ge 0) {
                    $found.Add(@{ Line = $lineNo; Col = $i + 1; Cat = 'private-list' })
                    $from = $i + $mt.Literal.Length
                }
            }
            else {
                foreach ($m in $mt.Regex.Matches($line)) {
                    if ($m.Length -eq 0) { continue }
                    $found.Add(@{ Line = $lineNo; Col = $m.Index + 1; Cat = 'private-list' })
                }
            }
        }
    }
    return $found.ToArray()
}

function Invoke-IdentifierCheck {
    param ([string]$RepoRoot, [string]$AllowPath, [string]$PrivatePath)

    $files = @(Get-TrackedFile -RepoRoot $RepoRoot)
    if ($files.Count -eq 0) { throw "git ls-files returned no files in '$RepoRoot', so there is nothing to check." }
    $allowance = Get-IdentifierAllowance -AllowPath $AllowPath -TrackedFile $files
    $matcher = $null
    if ($PrivatePath) { $matcher = Read-PrivateList -Path $PrivatePath -RepoRoot $RepoRoot }

    $hits = New-Object 'System.Collections.Generic.List[object]'
    $unresolved = New-Object 'System.Collections.Generic.List[object]'
    $skipped = 0
    foreach ($relative in $files) {
        $normal = $relative -replace '\\', '/'
        # An excluded path skips the shape checks; the private list always applies to it.
        $excluded = @($allowance.Skips | Where-Object { $normal -cmatch $_.Regex }).Count -gt 0
        $skipCheck = if ($excluded) { @($script:CheckName | Where-Object { $_ -ne 'private-list' }) } else { @() }

        $pathIsPrivate = $false
        if ($null -ne $matcher) {
            foreach ($f in (Find-PrivateListFinding -Text $normal -Matcher $matcher)) {
                $pathIsPrivate = $true
                # The name itself would echo the value, so report its position in git ls-files.
                $hits.Add([pscustomobject]@{ Path = ('(tracked path #{0})' -f ([array]::IndexOf($files, $relative) + 1)); Line = 0; Column = $f.Col; Category = 'private-list' })
            }
        }

        # One display name for every diagnostic about this file: when the path itself matches the
        # private list, no branch may print it, whatever kind of finding produced the line.
        $displayPath = if ($pathIsPrivate) { '(tracked path #{0})' -f ([array]::IndexOf($files, $relative) + 1) } else { $normal }

        $full = [System.IO.Path]::Combine($RepoRoot, $relative)
        if (-not [System.IO.File]::Exists($full)) { continue }
        $decoded = ConvertFrom-FileBytes -Bytes ([System.IO.File]::ReadAllBytes($full))
        if ($decoded.Status -eq 'binary') { $skipped++; continue }
        if ($decoded.Status -eq 'unresolved') {
            # A path that matches the private list is shown by its position in git ls-files, never
            # by name: the diagnostic must not disclose the value the list protects.
            $unresolved.Add([pscustomobject]@{ Path = $displayPath; Reason = $decoded.Reason })
            continue
        }
        foreach ($f in (Find-IdentifierFinding -Text $decoded.Text -Allowance $allowance -SkipCheck $skipCheck)) {
            $hits.Add([pscustomobject]@{ Path = $displayPath; Line = $f.Line; Column = $f.Col; Category = $f.Cat })
        }
        if ($null -ne $matcher) {
            foreach ($f in (Find-PrivateListFinding -Text $decoded.Text -Matcher $matcher)) {
                $hits.Add([pscustomobject]@{ Path = $displayPath; Line = $f.Line; Column = $f.Col; Category = 'private-list' })
            }
        }
    }
    return [pscustomobject]@{
        Hits = $hits.ToArray(); Unresolved = $unresolved.ToArray(); Skipped = $skipped
        Count = $files.Count; PrivateListUsed = ($null -ne $matcher)
    }
}

# Dot-sourcing (the tests do) loads the functions and runs nothing.
if ($MyInvocation.InvocationName -eq '.') { return }

$script:Hint = @{
    'url-host'     = 'use a reserved host (example.com, *.invalid) or a variable; a public vendor goes in Test-TrackedIdentifiers.ps1 and .identifier-allow.toml'
    'email-domain' = 'use an example.com, example.org, example.net or *.invalid address'
    'unc-path'     = 'take the server from a parameter, or use a reserved host in documentation'
    'drive-path'   = 'take the path from a parameter or build it from an environment variable such as ProgramData'
    'home-path'    = 'use a placeholder such as <user> or a variable instead of a real account name'
    'ipv4'         = 'use a documentation address (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24)'
    'private-list' = 'remove or parameterize the value; the private list says which values are identifiers'
}

try {
    if (-not (Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'git is not on PATH. Tools/Test-TrackedIdentifiers.ps1 needs git ls-files to list the tracked files.'
    }
    if (-not $Root) { $Root = Split-Path -Path $PSScriptRoot -Parent }
    $top = & git -C $Root rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0) { throw "'$Root' is not inside a git work tree." }
    $top = ($top -join '').Trim()
    if (-not $AllowFile) { $AllowFile = Join-Path $top '.identifier-allow.toml' }
    if (-not $PrivateListPath) { $PrivateListPath = $env:TANIUM_PRIVATE_IDENTIFIERS_FILE }

    $result = Invoke-IdentifierCheck -RepoRoot $top -AllowPath $AllowFile -PrivatePath $PrivateListPath
}
catch {
    [Console]::Error.WriteLine("Test-TrackedIdentifiers: $($_.Exception.Message)")
    if ($PassThru) { throw }
    exit 2
}

if ($PassThru) { return $result }

# Tracked names are attacker-controlled in a pull request: a name with a newline or an escape
# character, or one starting with "::", must not forge a CI log line or a workflow command.
function Format-PathForLog {
    param ([string]$Path)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Path.ToCharArray()) {
        $code = [int]$ch
        if ($code -lt 0x20 -or $code -eq 0x7F -or $code -eq 0x85 -or $code -eq 0x2028 -or $code -eq 0x2029) { [void]$sb.Append(('U+{0:X4}' -f $code)) }
        else { [void]$sb.Append($ch) }
    }
    $s = $sb.ToString()
    if ($s.StartsWith('::')) { $s = 'U+003AU+003A' + $s.Substring(2) }
    return $s
}

foreach ($h in $result.Hits) {
    Write-Host ('{0}:{1}:{2} {3}' -f (Format-PathForLog $h.Path), $h.Line, $h.Column, $h.Category)
}
foreach ($item in $result.Unresolved) {
    Write-Host ('unresolved encoding: {0}: {1}; add a UTF-16 byte order mark or convert it to UTF-8' -f (Format-PathForLog $item.Path), $item.Reason)
}
if (-not $result.PrivateListUsed) { Write-Host 'skipped: no private list (set TANIUM_PRIVATE_IDENTIFIERS_FILE to a file outside the work tree to enable it)' }
if ($result.Hits.Count -gt 0) {
    Write-Host ''
    foreach ($cat in ($result.Hits | ForEach-Object { $_.Category } | Sort-Object -Unique)) {
        $n = @($result.Hits | Where-Object { $_.Category -eq $cat }).Count
        Write-Host ('fix ({0}, {1} finding(s)): {2}' -f $cat, $n, $script:Hint[$cat])
    }
    Write-Host ('{0} finding(s) in {1} file(s), out of {2} tracked file(s). Matched text is never printed.' -f
        $result.Hits.Count, @($result.Hits | ForEach-Object { $_.Path } | Sort-Object -Unique).Count, $result.Count)
}
if ($result.Unresolved.Count -gt 0) {
    [Console]::Error.WriteLine(('Test-TrackedIdentifiers: {0} file(s) with an unresolved encoding were not scanned.' -f $result.Unresolved.Count))
    exit 2
}
if ($result.Hits.Count -gt 0) { exit 1 }
Write-Host ('Test-TrackedIdentifiers: {0} tracked file(s) checked, no identifiers outside the allowlist.' -f $result.Count)
exit 0
