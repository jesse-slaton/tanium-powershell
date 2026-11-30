#Requires -Version 5.1
<#
.SYNOPSIS
    Rejects emoji and search-hostile characters in tracked files (issue #64).

.DESCRIPTION
    Lists the tracked files with git ls-files, decodes each text file, skips binary files, and
    reports every disallowed character as

        path:line:col U+XXXX <name>

    followed by one fix hint per kind of hit. Exits 1 when there is any hit, 0 when clean, and 2
    when the check itself cannot run (git failure, unreadable configuration) or a file's encoding
    cannot be resolved.

    Encoding policy: a UTF-16 byte order mark pins the decoding; a UTF-8 byte order mark is kept
    as U+FEFF (the mid-file BOM rule needs it); with no byte order mark the file is strict UTF-8,
    and bytes that are not valid UTF-8 are binary and skipped. Valid UTF-8 that holds a control
    character other than tab, LF, FF or CR, or any of U+007F..U+009F, is probably UTF-16 without
    a byte order mark: it is not scanned, it is reported as unresolved, and the run exits 2 after
    reporting every hit and every unresolved file (the fix is a UTF-16 BOM or UTF-8).

    Rejected in every tracked file, with no allowlist for the character kinds:
      - emoji: any code point with the Unicode Emoji_Presentation or Extended_Pictographic
        property (the vendored table below), U+FE0F, the skin-tone modifiers, regional-indicator
        flags, emoji tag characters, and the check and cross marks U+2713..U+2718 (they are
        search-hostile in the same way and are the usual stand-in for a status mark);
      - zero-width characters U+200B..U+200D and U+2060;
      - a byte order mark (U+FEFF) anywhere but the start of a file;
      - the no-break space U+00A0;
      - the bidirectional controls U+202A..U+202E and U+2066..U+2069.

    Rejected in code, configuration and generated output, but allowed in Markdown prose (text
    outside a fenced code block of a .md or .markdown file): the typographic quotes U+2018,
    U+2019, U+201C, U+201D and the dashes U+2013 and U+2014.

    The only escape hatch is a path exclusion: .emoji-allow.toml at the repository root holds an
    `exclude` list of path globs, for vendored or third-party files and test fixtures only. A
    glob matches the repository-relative path with forward slashes; `*` and `?` stay inside one
    path segment, `**` crosses segments.

    Unicode data. The emoji table is generated from emoji-data.txt, Unicode 18.0.0 (file dated
    2026-01-30):
        https://www.unicode.org/Public/18.0.0/ucd/emoji/emoji-data.txt
    It holds every range listed there for Emoji_Presentation or Extended_Pictographic, merged
    where adjacent. To update it, fetch the new emoji-data.txt, merge those two properties the
    same way, replace the table, and change this note.

    This file is ASCII on purpose, so the check passes on its own source: every character it
    names is written as a code point number.

.PARAMETER Root
    The repository root (any directory inside the work tree works). Defaults to the parent of
    this script's folder.

.PARAMETER AllowFile
    The exclusion file. Defaults to .emoji-allow.toml in the repository root; a missing file
    means no exclusions.

.PARAMETER PassThru
    Emit the hit objects instead of printing lines, and never exit. For tests.

.EXAMPLE
    ./Tools/Test-TrackedCharacters.ps1
#>
[CmdletBinding()]
param (
    [string]$Root,
    [string]$AllowFile,
    [switch]$PassThru
)

# Unicode 18.0.0 emoji-data.txt, Emoji_Presentation and Extended_Pictographic, merged. Hex code
# points, `A..B` for a range.
$script:EmojiRangeText = @'
        00A9 00AE 203C 2049 2122 2139 2194..2199 21A9..21AA 231A..231B 2328 23CF 23E9..23F3
        23F8..23FA 24C2 25AA..25AB 25B6 25C0 25FB..25FE 2600..2604 260E 2611 2614..2615 2618
        261D 2620 2622..2623 2626 262A 262E..262F 2638..263A 2640 2642 2648..2653 265F..2660
        2663 2665..2666 2668 267B 267E..267F 2692..2697 2699 269B..269C 26A0..26A1 26A7
        26AA..26AB 26B0..26B1 26BD..26BE 26C4..26C5 26C8 26CE..26CF 26D1 26D3..26D4 26E9..26EA
        26F0..26F5 26F7..26FA 26FD 2702 2705 2708..270D 270F 2712 2714 2716 271D 2721 2728
        2733..2734 2744 2747 274C 274E 2753..2755 2757 2763..2764 2795..2797 27A1 27B0 27BF
        2934..2935 2B05..2B07 2B1B..2B1C 2B50 2B55 3030 303D 3297 3299 1F004 1F02C..1F02F
        1F094..1F09F 1F0AF..1F0B0 1F0C0 1F0CF..1F0D0 1F0F6..1F0FF 1F170..1F171 1F17E..1F17F
        1F18E 1F191..1F19A 1F1AF..1F1FF 1F201..1F20F 1F21A 1F22F 1F232..1F23A 1F23C..1F23F
        1F249..1F25F 1F266..1F321 1F324..1F393 1F396..1F397 1F399..1F39B 1F39E..1F3F0
        1F3F3..1F3F5 1F3F7..1F4FD 1F4FF..1F53D 1F549..1F54E 1F550..1F567 1F56F..1F570
        1F573..1F57A 1F587 1F58A..1F58D 1F590 1F595..1F596 1F5A4..1F5A5 1F5A8 1F5B1..1F5B2
        1F5BC 1F5C2..1F5C4 1F5D1..1F5D3 1F5DC..1F5DE 1F5E1 1F5E3 1F5E8 1F5EF 1F5F3 1F5FA..1F64F
        1F680..1F6C5 1F6CB..1F6D2 1F6D5..1F6E5 1F6E9 1F6EB..1F6F0 1F6F3..1F6FF 1F7DC..1F7F0
        1F80C..1F80F 1F848..1F84F 1F85A..1F85F 1F888..1F88F 1F8AE..1F8AF 1F8BC..1F8BF
        1F8C2..1F8CF 1F8D9..1F8FF 1F90C..1F93A 1F93C..1F945 1F947..1F9FF 1FA58..1FA5F
        1FA6E..1FAFF 1FC00..1FFFD
'@

$script:EmojiRanges = $null

function Get-EmojiRange {
    # Parses the table once into an array of [int lo, int hi] pairs, sorted ascending.
    if ($null -eq $script:EmojiRanges) {
        $list = New-Object 'System.Collections.Generic.List[int[]]'
        foreach ($token in ($script:EmojiRangeText -split '\s+' | Where-Object { $_ })) {
            $parts = $token -split '\.\.'
            $lo = [Convert]::ToInt32($parts[0], 16)
            $hi = if ($parts.Count -gt 1) { [Convert]::ToInt32($parts[1], 16) } else { $lo }
            $list.Add([int[]]@($lo, $hi))
        }
        $script:EmojiRanges = $list.ToArray()
    }
    return , $script:EmojiRanges
}

function Test-EmojiCodePoint {
    param ([int]$CodePoint)
    $ranges = Get-EmojiRange
    $low = 0
    $high = $ranges.Count - 1
    while ($low -le $high) {
        $mid = [int][Math]::Floor(($low + $high) / 2)
        if ($CodePoint -lt $ranges[$mid][0]) { $high = $mid - 1 }
        elseif ($CodePoint -gt $ranges[$mid][1]) { $low = $mid + 1 }
        else { return $true }
    }
    return $false
}

# Fix hints, one per kind. The kind is the first element of what Get-CharacterProblem returns.
$script:Hints = @{
    'emoji'            = 'use plain ASCII words (such as OK or FAIL) instead of an emoji or status symbol'
    'variation'        = 'delete U+FE0F (emoji variation selector) and the emoji it follows'
    'skin-tone'        = 'delete the skin-tone modifier and the emoji it follows'
    'flag'             = 'delete the regional-indicator pair (flag emoji)'
    'tag'              = 'delete the emoji tag characters'
    'zero-width'       = 'delete the zero-width character (it is invisible and breaks searches)'
    'bom'              = 'delete the byte order mark; it is allowed only at the start of a file'
    'nbsp'             = 'replace the no-break space (U+00A0) with a plain space'
    'bidi'             = 'delete the bidirectional control character (it can disguise code)'
    'quote'            = 'replace the typographic quote with a plain ASCII quote (single quote or double quote)'
    'dash'             = 'replace the en or em dash with a plain hyphen, a comma or parentheses'
}

function Get-CharacterProblem {
    # Returns @(kind, name) for a disallowed code point, or $null. -AllowTypographic is the
    # Markdown-prose switch: quotes and dashes pass.
    param ([int]$CodePoint, [bool]$AllowTypographic, [bool]$AtFileStart)

    if ($CodePoint -eq 0xFEFF) {
        if ($AtFileStart) { return $null }
        return @('bom', 'ZERO WIDTH NO-BREAK SPACE (byte order mark not at the start of the file)')
    }
    if ($CodePoint -eq 0x200B) { return @('zero-width', 'ZERO WIDTH SPACE') }
    if ($CodePoint -eq 0x200C) { return @('zero-width', 'ZERO WIDTH NON-JOINER') }
    if ($CodePoint -eq 0x200D) { return @('zero-width', 'ZERO WIDTH JOINER') }
    if ($CodePoint -eq 0x2060) { return @('zero-width', 'WORD JOINER') }
    if ($CodePoint -eq 0x00A0) { return @('nbsp', 'NO-BREAK SPACE') }
    if (($CodePoint -ge 0x202A -and $CodePoint -le 0x202E) -or ($CodePoint -ge 0x2066 -and $CodePoint -le 0x2069)) {
        return @('bidi', 'BIDIRECTIONAL CONTROL')
    }
    if ($CodePoint -eq 0xFE0F) { return @('variation', 'VARIATION SELECTOR-16 (emoji presentation)') }
    if ($CodePoint -ge 0x1F3FB -and $CodePoint -le 0x1F3FF) { return @('skin-tone', 'EMOJI MODIFIER FITZPATRICK (skin tone)') }
    if ($CodePoint -ge 0x1F1E6 -and $CodePoint -le 0x1F1FF) { return @('flag', 'REGIONAL INDICATOR SYMBOL (flag)') }
    if ($CodePoint -eq 0xE0001 -or ($CodePoint -ge 0xE0020 -and $CodePoint -le 0xE007F)) {
        return @('tag', 'EMOJI TAG CHARACTER')
    }
    if ($CodePoint -ge 0x2713 -and $CodePoint -le 0x2718) { return @('emoji', 'CHECK OR CROSS MARK (status symbol)') }
    if ($CodePoint -ge 0x80 -and (Test-EmojiCodePoint -CodePoint $CodePoint)) {
        return @('emoji', 'EMOJI (Emoji_Presentation or Extended_Pictographic)')
    }
    if (-not $AllowTypographic) {
        switch ($CodePoint) {
            0x2018 { return @('quote', 'LEFT SINGLE QUOTATION MARK') }
            0x2019 { return @('quote', 'RIGHT SINGLE QUOTATION MARK') }
            0x201C { return @('quote', 'LEFT DOUBLE QUOTATION MARK') }
            0x201D { return @('quote', 'RIGHT DOUBLE QUOTATION MARK') }
            0x2013 { return @('dash', 'EN DASH') }
            0x2014 { return @('dash', 'EM DASH') }
        }
    }
    return $null
}

function ConvertFrom-FileBytes {
    # Decodes file bytes under an explicit policy and returns @{ Status; Text; Reason }, where
    # Status is 'text' (scan Text), 'binary' (skip) or 'unresolved' (the encoding cannot be
    # decided; Reason says why). The policy:
    #   - a UTF-16 byte order mark (FF FE or FE FF) pins the decoding;
    #   - otherwise the bytes are decoded as strict UTF-8, and a UTF-8 byte order mark is kept
    #     as U+FEFF at index 0 so the BOM rule can see it;
    #   - bytes that are not valid UTF-8 are binary;
    #   - valid UTF-8 that holds a control character other than tab, LF, FF or CR, or any of
    #     U+007F..U+009F, is unresolved: that is the signature of UTF-16 without a byte order
    #     mark (Tests/TestHelpers.psm1 uses the same test), and guessing the byte order would
    #     miss characters.
    param ([byte[]]$Bytes)

    $n = $Bytes.Length
    if ($n -eq 0) { return @{ Status = 'text'; Text = ''; Reason = $null } }

    $even = $n - ($n % 2)
    # A byte order mark pins the decoding, but a truncated or malformed file behind it must be
    # reported rather than silently decoded with replacement characters.
    if ($n -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        if ($n % 2 -ne 0) { return @{ Status = 'unresolved'; Text = $null; Reason = 'starting with a UTF-16LE byte order mark but holding an odd number of bytes' } }
        try {
            $strictLe = New-Object System.Text.UnicodeEncoding($false, $false, $true)
            return @{ Status = 'text'; Text = $strictLe.GetString($Bytes, 0, $even); Reason = $null }
        }
        catch { return @{ Status = 'unresolved'; Text = $null; Reason = 'starting with a UTF-16LE byte order mark but not decoding as UTF-16LE' } }
    }
    if ($n -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        if ($n % 2 -ne 0) { return @{ Status = 'unresolved'; Text = $null; Reason = 'starting with a UTF-16BE byte order mark but holding an odd number of bytes' } }
        try {
            $strictBe = New-Object System.Text.UnicodeEncoding($true, $false, $true)
            return @{ Status = 'text'; Text = $strictBe.GetString($Bytes, 0, $even); Reason = $null }
        }
        catch { return @{ Status = 'unresolved'; Text = $null; Reason = 'starting with a UTF-16BE byte order mark but not decoding as UTF-16BE' } }
    }

    # Strict UTF-8: invalid bytes throw. GetString keeps an EF BB BF prefix as U+FEFF.
    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    try { $text = $strict.GetString($Bytes) }
    catch {
        # Not UTF-8. Before calling it binary, ask whether the bytes are a coherent BOM-less
        # UTF-16 text: an even length whose little- and big-endian decodings both avoid unpaired
        # surrogates, U+FFFD and control characters other than tab, LF, FF and CR. A file like
        # that is a UTF-16 document whose byte order cannot be decided, so it must not be written
        # off as binary; a real binary (a PNG, an archive) carries NUL-pair controls or lone
        # surrogates and still skips.
        if ($n -ge 2 -and $n % 2 -eq 0) {
            # Strict decoders, so an unpaired surrogate throws and a literal U+FFFD in the file is
            # just a character. The loose decoders would turn both into U+FFFD and the two cases
            # could not be told apart.
            $strictLe = New-Object System.Text.UnicodeEncoding($false, $false, $true)
            $strictBe = New-Object System.Text.UnicodeEncoding($true, $false, $true)
            $badControl = '[\x00-\x08\x0B\x0E-\x1F\x7F-\x9F]'
            $coherent = $false
            try { if (-not [regex]::IsMatch($strictLe.GetString($Bytes, 0, $even), $badControl)) { $coherent = $true } } catch { }
            try { if (-not [regex]::IsMatch($strictBe.GetString($Bytes, 0, $even), $badControl)) { $coherent = $true } } catch { }
            if ($coherent) {
                return @{ Status = 'unresolved'; Text = $null; Reason = 'not valid UTF-8, but at least one byte order decodes as UTF-16 text (BOM-less UTF-16?)' }
            }
        }
        return @{ Status = 'binary'; Text = $null; Reason = 'not valid UTF-8' }
    }

    if ([regex]::IsMatch($text, '[\x00-\x08\x0B\x0E-\x1F\x7F-\x9F]')) {
        return @{ Status = 'unresolved'; Text = $null; Reason = 'valid UTF-8 but holds a control character other than tab, LF, FF or CR (UTF-16 without a byte order mark?)' }
    }
    return @{ Status = 'text'; Text = $text; Reason = $null }
}

function Get-TrackedFile {
    # Runs git ls-files -z through System.Diagnostics.Process and splits the raw stdout bytes on
    # NUL. PowerShell's own capture of native output splits it into lines, which would cut a
    # tracked name that contains a newline into two paths.
    param ([string]$RepoRoot)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $psi.Arguments = '-C "' + ($RepoRoot -replace '(\\+)$', '$1$1') + '" ls-files -z'
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    $buffer = New-Object System.IO.MemoryStream
    $proc.StandardOutput.BaseStream.CopyTo($buffer)
    $proc.WaitForExit()
    $errText = $errTask.Result
    if ($proc.ExitCode -ne 0) { throw "git ls-files failed with exit code $($proc.ExitCode) in '$RepoRoot': $($errText.Trim())" }
    # Paths are bytes on the wire, not guaranteed UTF-8. A replacement-fallback decode would
    # rename the file to a path that does not exist and quietly skip it, so a stream that is not
    # valid UTF-8 is a hard error instead.
    $strictPath = New-Object System.Text.UTF8Encoding($false, $true)
    try { $text = $strictPath.GetString($buffer.ToArray()) }
    catch { throw "git ls-files returned a path that is not valid UTF-8; rename that tracked path or convert it to UTF-8 so the check can read it." }
    return @($text -split "`0" | Where-Object { $_ })
}

function Get-AllowGlobProblem {
    # Returns why the glob matcher cannot honour a glob, or $null when it can. A glob that is
    # accepted but never matches would silently leave a path unexempted (or, worse, a stray `**`
    # would exempt everything), so every unsupported form is an error.
    param ([string]$Glob)
    if ($Glob.Trim() -eq '') { return 'is empty' }
    if ($Glob.Contains('\')) { return 'contains a backslash; use forward slashes and no escapes' }
    if ($Glob.StartsWith('/') -or $Glob -match '^[A-Za-z]:') { return 'is an absolute path; use a path relative to the repository root' }
    if ($Glob -match '(^|/)\.\.(/|$)') { return 'contains a ".." segment' }
    if ($Glob -match '[\[\]{}]') { return 'uses a bracket or brace pattern, which the matcher does not support' }
    if ($Glob.StartsWith('!')) { return 'starts with "!"; negation is not supported' }
    if ($Glob -match '\*{3,}') { return 'has three or more consecutive "*"' }
    return $null
}

function ConvertFrom-AllowToml {
    # Reads the exclude list from .emoji-allow.toml. Deliberately tiny: it understands only a
    # top-level `exclude = [ "glob", ... ]` array of basic strings, with # comments, which is all
    # the file holds. Anything else in the file is an error, so a typo cannot silently allow a path.
    param ([string]$Text, [string]$Source)

    # Drop comments, honoring quoted strings.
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
    if ($body -eq '') { return @() }

    $m = [regex]::Match($body, '\A\s*exclude\s*=\s*\[(?<items>[^\]]*)\]\s*\z')
    if (-not $m.Success) {
        throw "$Source must contain only exclude = [ `"glob`", ... ] (found: $body)"
    }
    $items = $m.Groups['items'].Value.Trim()
    if ($items -eq '') { return @() }
    $globs = New-Object 'System.Collections.Generic.List[string]'
    $rest = $items
    while ($rest -ne '') {
        $s = [regex]::Match($rest, '\A\s*"(?<g>(?:[^"\\]|\\.)*)"\s*(,|\z)')
        if (-not $s.Success) { throw "$Source has an exclude entry that is not a quoted string: $rest" }
        $glob = $s.Groups['g'].Value
        $problem = Get-AllowGlobProblem -Glob $glob
        if ($problem) { throw "$Source exclude entry #$($globs.Count + 1) `"$glob`" $problem" }
        $globs.Add($glob)
        $rest = $rest.Substring($s.Length).TrimStart()
    }
    return $globs.ToArray()
}

function ConvertTo-GlobRegex {
    param ([string]$Glob)
    $g = ($Glob -replace '\\', '/').TrimStart('/')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('\A')
    for ($i = 0; $i -lt $g.Length; $i++) {
        $c = $g[$i]
        if ($c -eq '*') {
            if ($i + 1 -lt $g.Length -and $g[$i + 1] -eq '*') {
                $i++
                # `**/` matches zero or more whole directories; a bare `**` matches anything.
                if ($i + 1 -lt $g.Length -and $g[$i + 1] -eq '/') { $i++; [void]$sb.Append('(?:.*/)?') }
                else { [void]$sb.Append('.*') }
            }
            else { [void]$sb.Append('[^/]*') }
        }
        elseif ($c -eq '?') { [void]$sb.Append('[^/]') }
        else { [void]$sb.Append([regex]::Escape([string]$c)) }
    }
    [void]$sb.Append('\z')
    return $sb.ToString()
}

function Find-DisallowedCharacter {
    # Scans one decoded text and returns hit objects (Path, Line, Column, CodePoint, Name, Kind).
    param ([string]$Text, [string]$Path, [bool]$IsMarkdown)

    $hits = New-Object 'System.Collections.Generic.List[object]'
    if (-not [regex]::IsMatch($Text, '[^\x00-\x7F]')) { return $hits.ToArray() }

    # Markdown: lines inside a fenced code block count as code, so typographic characters there
    # are rejected like anywhere else in code.
    # The fence rules follow CommonMark: an opening fence is up to three spaces, then three or
    # more backticks or tildes (a backtick fence takes no backtick in its info string); it is
    # closed only by a fence of the same character, at least as long as the opener, followed by
    # nothing but whitespace. Any other marker line inside a fence is content.
    $inFence = $null
    if ($IsMarkdown) {
        $inFence = New-Object 'System.Collections.Generic.List[bool]'
        $fenceChar = $null
        $fenceLen = 0
        $fenceLines = @($Text -split "`n")
        # The decoder keeps a leading byte order mark as U+FEFF; it is not part of the first line.
        if ($fenceLines[0].Length -gt 0 -and $fenceLines[0][0] -eq [char]0xFEFF) { $fenceLines[0] = $fenceLines[0].Substring(1) }
        foreach ($line in $fenceLines) {
            if ($null -ne $fenceChar) {
                $isClose = $line -match '^ {0,3}(?<run>`{3,}|~{3,})[ \t\r]*$' -and
                    $Matches['run'][0] -eq $fenceChar -and $Matches['run'].Length -ge $fenceLen
                if ($isClose) { $fenceChar = $null; $fenceLen = 0 }
                $inFence.Add($true)
            }
            elseif ($line -match '^ {0,3}(?<run>`{3,}|~{3,})(?<info>.*)$' -and
                -not ($Matches['run'][0] -eq '`' -and $Matches['info'].Contains('`'))) {
                $fenceChar = $Matches['run'][0]
                $fenceLen = $Matches['run'].Length
                $inFence.Add($true)
            }
            else { $inFence.Add($false) }
        }
    }

    # One forward pass: $col counts the code points before $scanned on the current line, so a
    # hit's column is $col + 1 and no hit rescans its line. A low surrogate that completes a pair
    # does not count again.
    $lineNo = 1
    $col = 0
    $scanned = 0
    foreach ($m in [regex]::Matches($Text, '[\uD800-\uDBFF][\uDC00-\uDFFF]|[^\x00-\x7F]')) {
        $idx = $m.Index
        for ($p = $scanned; $p -lt $idx; $p++) {
            $ch = $Text[$p]
            if ($ch -eq "`n") { $lineNo++; $col = 0 }
            elseif (-not ([char]::IsLowSurrogate($ch) -and $p -gt 0 -and [char]::IsHighSurrogate($Text[$p - 1]))) { $col++ }
        }
        $scanned = $idx
        $cp = if ($m.Length -eq 2) { [char]::ConvertToUtf32($m.Value, 0) } else { [int][char]$m.Value }
        $allow = $IsMarkdown -and -not $inFence[$lineNo - 1]
        $problem = Get-CharacterProblem -CodePoint $cp -AllowTypographic $allow -AtFileStart ($idx -eq 0)
        if ($null -eq $problem) { continue }

        $hits.Add([pscustomobject]@{
                Path      = $Path
                Line      = $lineNo
                Column    = $col + 1
                CodePoint = ('U+{0:X4}' -f $cp)
                Name      = $problem[1]
                Kind      = $problem[0]
            })
    }
    return $hits.ToArray()
}

function Invoke-CharacterCheck {
    param ([string]$RepoRoot, [string]$AllowPath)

    $files = @(Get-TrackedFile -RepoRoot $RepoRoot)
    if ($files.Count -eq 0) { throw "git ls-files returned no files in '$RepoRoot', so there is nothing to check." }

    $excludes = @()
    if (Test-Path -LiteralPath $AllowPath -PathType Leaf) {
        $allowText = [System.IO.File]::ReadAllText($AllowPath, [System.Text.Encoding]::UTF8)
        $excludes = @(ConvertFrom-AllowToml -Text $allowText -Source $AllowPath | ForEach-Object { ConvertTo-GlobRegex -Glob $_ })
    }

    $hits = New-Object 'System.Collections.Generic.List[object]'
    $skipped = New-Object 'System.Collections.Generic.List[string]'
    $unresolved = New-Object 'System.Collections.Generic.List[object]'
    foreach ($relative in $files) {
        $normal = $relative -replace '\\', '/'
        $isExcluded = $false
        foreach ($rx in $excludes) { if ($normal -cmatch $rx) { $isExcluded = $true; break } }
        if ($isExcluded) { continue }

        # .NET path handling, not Join-Path or Test-Path: a tracked name that begins with ':'
        # is parsed as a provider path by those cmdlets, and the file would be skipped silently.
        $full = [System.IO.Path]::Combine($RepoRoot, $relative)
        # A tracked path with no file (deleted in the work tree, or a submodule) has nothing to scan.
        if (-not [System.IO.File]::Exists($full)) { continue }

        $decoded = ConvertFrom-FileBytes -Bytes ([System.IO.File]::ReadAllBytes($full))
        if ($decoded.Status -eq 'binary') { $skipped.Add($normal); continue }
        if ($decoded.Status -eq 'unresolved') {
            $unresolved.Add([pscustomobject]@{ Path = $normal; Reason = $decoded.Reason })
            continue
        }
        $isMarkdown = $normal -match '(?i)\.(md|markdown)$'
        foreach ($h in (Find-DisallowedCharacter -Text $decoded.Text -Path $normal -IsMarkdown $isMarkdown)) { $hits.Add($h) }
    }
    return [pscustomobject]@{ Hits = $hits.ToArray(); Skipped = $skipped.ToArray(); Unresolved = $unresolved.ToArray(); Count = $files.Count }
}

# Dot-sourcing (the tests do) loads the functions and runs nothing.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if (-not (Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'git is not on PATH. Tools/Test-TrackedCharacters.ps1 needs git ls-files to list the tracked files.'
    }
    if (-not $Root) { $Root = Split-Path -Path $PSScriptRoot -Parent }
    $top = & git -C $Root rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0) { throw "'$Root' is not inside a git work tree." }
    $top = ($top -join '').Trim()
    if (-not $AllowFile) { $AllowFile = Join-Path $top '.emoji-allow.toml' }

    $result = Invoke-CharacterCheck -RepoRoot $top -AllowPath $AllowFile
}
catch {
    [Console]::Error.WriteLine("Test-TrackedCharacters: $($_.Exception.Message)")
    if ($PassThru) { throw }
    exit 2
}

if ($PassThru) { return $result }

# Tracked names are attacker-controlled in a pull request, so a name holding a newline or an
# escape character must not be able to forge a line in the CI log.
function Format-PathForOutput {
    param ([string]$Path)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Path.ToCharArray()) {
        $code = [int]$ch
        if ($code -lt 0x20 -or $code -eq 0x7F -or $code -eq 0x85 -or $code -eq 0x2028 -or $code -eq 0x2029) {
            [void]$sb.Append(('U+{0:X4}' -f $code))
        }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function Format-PathForOutputLineStart {
    # GitHub Actions reads a line that begins with "::" as a workflow command, so a tracked name
    # starting with "::" could inject an annotation or a command. Escape just those two colons.
    param ([string]$Formatted)
    if ($Formatted.StartsWith('::')) { return 'U+003AU+003A' + $Formatted.Substring(2) }
    return $Formatted
}

foreach ($path in $result.Skipped) { Write-Host ('skipped (binary or not text): {0}' -f (Format-PathForOutputLineStart (Format-PathForOutput $path))) }
foreach ($h in $result.Hits) {
    Write-Host ('{0}:{1}:{2} {3} {4}' -f (Format-PathForOutputLineStart (Format-PathForOutput $h.Path)), $h.Line, $h.Column, $h.CodePoint, $h.Name)
}
foreach ($item in $result.Unresolved) {
    Write-Host ('unresolved encoding: {0}: {1}; add a UTF-16 byte order mark or convert it to UTF-8' -f (Format-PathForOutputLineStart (Format-PathForOutput $item.Path)), $item.Reason)
}
if ($result.Hits.Count -gt 0) {
    Write-Host ''
    foreach ($kind in ($result.Hits | ForEach-Object { $_.Kind } | Sort-Object -Unique)) {
        Write-Host ('fix ({0}): {1}' -f $kind, $script:Hints[$kind])
    }
    Write-Host ('{0} disallowed character(s) in {1} file(s), out of {2} tracked file(s). Vendored or fixture paths go in .emoji-allow.toml.' -f
        $result.Hits.Count, @($result.Hits | ForEach-Object { $_.Path } | Sort-Object -Unique).Count, $result.Count)
}
if ($result.Unresolved.Count -gt 0) {
    [Console]::Error.WriteLine(('Test-TrackedCharacters: {0} file(s) with an unresolved encoding were not scanned.' -f $result.Unresolved.Count))
    exit 2
}
if ($result.Hits.Count -gt 0) { exit 1 }
Write-Host ('Test-TrackedCharacters: {0} tracked file(s) checked, no disallowed characters.' -f $result.Count)
exit 0
